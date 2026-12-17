{-# LANGUAGE CPP #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE ExplicitNamespaces #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE ImplicitParams #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}

module PinnedCensusScenario (pinnedCensusRole) where

import AgentTests.FunctionalAPITests (getSMPAgentClient')
import Control.Concurrent (MVar, forkIO, killThread, newMVar, threadDelay, withMVar)
import Control.Concurrent.Async (forConcurrently_)
import Control.Concurrent.STM
import Control.Exception (evaluate)
import Control.Monad
import Control.Monad.Except (runExceptT)
import Data.Aeson ((.=))
import qualified Data.Aeson as J
import qualified Data.ByteString.Char8 as B
import qualified Data.ByteString.Lazy.Char8 as LB
import Data.ByteString.Short (ShortByteString, fromShort, toShort)
import Data.Either (lefts)
import Data.IORef (modifyIORef, newIORef, readIORef, writeIORef)
import qualified Data.List.NonEmpty as L
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe, mapMaybe)
import qualified Data.Text as T
import Data.Time.Clock (UTCTime, diffUTCTime, getCurrentTime)
import Database.SQLite.Simple (SQLData (..))
import PinnedCensus (agentSites, pinnedCensus)
import SMPAgentClient (agentCfg, initAgentServers, testSMPServer)
import SMPClient (cfgMS, testPort, withSmpServerConfigOn)
#if defined(dbServerPostgres)
import SMPClient (postgressBracket, testServerDBConnectInfo)
#endif
import qualified Simplex.Messaging.Agent as A
import Simplex.Messaging.Agent.Client (AgentClient (..), AgentOpState (..), DeliveryDiag (..), agentClientStore, deliveryDiag)
import Simplex.Messaging.Agent.Env.SQLite (AgentConfig (..), InitialAgentServers (..))
import Simplex.Messaging.Agent.Protocol (AEvent (..), AEvt (..), ConnectionMode (..), ConnectionRequestUri, CreatedConnLink (..), MsgMeta (..), SAEntity (..), SConnectionMode (..))
import Simplex.Messaging.Agent.Store.Common (withTransaction)
import qualified Simplex.Messaging.Agent.Store.DB as DB
import Simplex.Messaging.Client (NetworkRequestMode (..), data NRMInteractive, ProtocolClientConfig (..), closeProtocolClient, createSMPQueue, defaultNetworkConfig, defaultSMPClientConfig, getProtocolClient, subscribeSMPQueue, subscribeSMPQueues)
import qualified Simplex.Messaging.Crypto as C
import Simplex.Messaging.Crypto.Ratchet (InitialKeys (..), data PQEncOn, data PQSupportOn)
import Simplex.Messaging.Encoding.String (strDecode, strEncode)
import Simplex.Messaging.Protocol (QueueIdsKeys (..), QueueReqData (..), SubscriptionMode (..), noMsgFlags)
import Simplex.Messaging.Server.Env.STM (AStoreType (..))
import Simplex.Messaging.Server.MsgStore.Types (SMSType (..), SQSType (..))
import Simplex.Messaging.Transport (TLS, Transport (..))
import System.Directory (createDirectoryIfMissing)
import System.Environment (getEnvironment, getExecutablePath, lookupEnv)
import System.FilePath (takeDirectory, (</>))
import System.IO
import System.Mem (performMajorGC)
import System.Process (CreateProcess (..), StdStream (..), createProcess, proc)
import System.Timeout (timeout)
import UnliftIO.Async (pooledForConcurrentlyN_, pooledMapConcurrentlyN)
import Util (HasTestEnv, TestEnv (..), testDir, testPath)

data Counters = Counters
  { cons :: TVar Int,
    msgs :: TVar Int,
    rcvds :: TVar Int,
    sents :: TVar Int,
    ups :: TVar Int,
    sentsAtSuspended :: TVar (Maybe Int),
    forkAcks :: TVar Bool
  }

data Peer = Peer {peerIn :: Handle, peerOut :: Handle, peerLock :: MVar ()}

pinnedCensusRole :: String -> IO ()
pinnedCensusRole = \case
  "server" -> withRoleEnv 901 runServer
  "peer" -> withRoleEnv 902 runPeer
  "srv-measured" -> withRoleEnv 904 runServerMeasured
  "srv-client" -> withRoleEnv 904 runServerClient
  _ -> withRoleEnv 903 runMeasured

serverStore :: IO String
serverStore = fromMaybe "memory" <$> lookupEnv "PINNED_STORE"

runServerMeasured :: HasTestEnv => IO ()
runServerMeasured = do
  n <- maybe (100000 :: Int) read <$> lookupEnv "PINNED_N"
  out <- fromMaybe "server-census.jsonl" <$> lookupEnv "PINNED_OUT"
  label <- fromMaybe "baseline" <$> lookupEnv "PINNED_LABEL"
  store <- serverStore
  started <- getCurrentTime
  withStoreDb store $ withSmpServerConfigOn (transport @TLS) (serverCfg store) testPort $ \_ -> do
    let census state = forM_ [state, state <> " again"] $ \state' -> do
          v <- pinnedCensus state' (pure [])
          now <- getCurrentTime
          LB.appendFile out $ J.encode (J.object ["variant" .= label, "n" .= n, "store" .= store, "seconds" .= (realToFrac (diffUTCTime now started) :: Double), "census" .= v]) <> "\n"
          putStrLn $ "census " <> state'
    threadDelay 1000000
    census "T0 started"
    c <- spawnRole "srv-client"
    let step' cmd state = do
          t0 <- getCurrentTime
          r <- peerCmd c cmd
          t1 <- getCurrentTime
          putStrLn $ B.unpack cmd <> ": " <> r <> " in " <> show (diffUTCTime t1 t0)
          threadDelay 2000000
          census state
    step' ("create " <> B.pack (show n)) "T1 queues created without subscriptions"
    step' "sub-each" "T2 first half subscribed, one SUB per block"
    step' "sub-batch" "T3 second half subscribed, SUBs batched"
    step' ("create-sub " <> B.pack (show n)) "T4 queues created with subscriptions"
    step' "close" "T5 subscribed connections closed"
    peerSend c "quit"
  where
    serverCfg store = cfgMS $ if store == "postgres" then ASType SQSPostgres SMSPostgres else ASType SQSMemory SMSMemory
#if defined(dbServerPostgres)
    withStoreDb store = if store == "postgres" then postgressBracket testServerDBConnectInfo else id
#else
    withStoreDb _ = id
#endif

runServerClient :: HasTestEnv => IO ()
runServerClient = do
  g <- C.newRandom
  ts <- getCurrentTime
  let connect i = getProtocolClient g NRMBackground (i, testSMPServer, Nothing) defaultSMPClientConfig [] Nothing ts (\_ -> pure ()) >>= either (error . show) pure
      newQueues smp subMode k = pooledMapConcurrentlyN 32 (\_ -> newQueue smp subMode) [1 .. k :: Int]
      newQueue smp subMode = do
        (rPub, rKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
        (dhPub, _ :: C.PrivateKeyX25519) <- atomically $ C.generateKeyPair g
        runExceptT (createSMPQueue smp NRMBackground Nothing (rPub, rKey) dhPub Nothing subMode (QRMessaging Nothing) Nothing) >>= \case
          Right QIK {rcvId} -> pure (rcvId, rKey)
          Left e -> error $ "create: " <> show e
  creator <- connect 1
  queues <- newIORef []
  subscribers <- newIORef []
  putStrLn "ready"
  let loop = do
        line <- B.getLine
        case B.words line of
          ["create", k] -> do
            qs <- newQueues creator SMOnlyCreate (readInt k)
            writeIORef queues qs
            putStrLn $ "ok " <> show (length qs)
          ["sub-each"] -> do
            smp <- connect 2
            modifyIORef subscribers (smp :)
            qs <- firstHalf <$> readIORef queues
            pooledForConcurrentlyN_ 32 qs $ \(rId, rKey) -> runExceptT (subscribeSMPQueue smp rKey rId) >>= either (error . ("sub: " <>) . show) (const $ pure ())
            putStrLn $ "ok " <> show (length qs)
          ["sub-batch"] -> do
            smp <- connect 3
            modifyIORef subscribers (smp :)
            qs <- secondHalf <$> readIORef queues
            forM_ (chunksOf 1350 qs) $ \b -> forM_ (L.nonEmpty b) $ \b' -> subscribeSMPQueues smp b' >>= mapM_ (either (error . ("subs: " <>) . show) (const $ pure ()))
            putStrLn $ "ok " <> show (length qs)
          ["create-sub", k] -> do
            smp <- connect 4
            modifyIORef subscribers (smp :)
            qs <- newQueues smp SMSubscribe (readInt k)
            putStrLn $ "ok " <> show (length qs)
          ["close"] -> do
            readIORef subscribers >>= mapM_ closeProtocolClient
            putStrLn "ok"
          _ -> hPutStrLn stderr ("srv-client: " <> B.unpack line)
        unless (line == "quit") loop
  loop
  where
    readInt = maybe 0 fst . B.readInt
    firstHalf qs = take (length qs `div` 2) qs
    secondHalf qs = drop (length qs `div` 2) qs
    chunksOf k xs = case splitAt k xs of
      ([], _) -> []
      (c, rest) -> c : chunksOf k rest

withRoleEnv :: Int -> (HasTestEnv => IO ()) -> IO ()
withRoleEnv testNo action = do
  portBase <- maybe 15000 read <$> lookupEnv "PINNED_PORT_BASE"
  let ?testEnv = TestEnv {testNo, portBase}
  createDirectoryIfMissing True testDir
  hSetBuffering stdout LineBuffering
  action

scenarioCfg :: HasTestEnv => AgentConfig
scenarioCfg = agentCfg {tbqSize = 1024, smpCfg = defaultSMPClientConfig {defaultTransport = (testPort, transport @TLS)}}

scenarioServers :: HasTestEnv => InitialAgentServers
scenarioServers = initAgentServers {netCfg = defaultNetworkConfig}

newCounters :: IO Counters
newCounters = Counters <$> newTVarIO 0 <*> newTVarIO 0 <*> newTVarIO 0 <*> newTVarIO 0 <*> newTVarIO 0 <*> newTVarIO Nothing <*> newTVarIO False

incr :: TVar Int -> IO ()
incr v = atomically $ modifyTVar' v (+ 1)

waitCount :: String -> TVar Int -> Int -> IO ()
waitCount what v n =
  timeout 900000000 (atomically $ readTVar v >>= \x -> unless (x >= n) retry) >>= \case
    Just () -> pure ()
    Nothing -> readTVarIO v >>= \x -> hPutStrLn stderr ("timeout: " <> what <> " " <> show x <> " of " <> show n)

ackAsync :: AgentClient -> B.ByteString -> MsgMeta -> Maybe B.ByteString -> IO ()
ackAsync c connId MsgMeta {recipient = (msgId, _)} rcpt =
  runExceptT (A.ackMessageAsync c "" connId msgId rcpt) >>= either (hPutStrLn stderr . ("ack: " <>) . show) pure

processEvents :: String -> AgentClient -> Counters -> IO ()
processEvents name c Counters {cons, msgs, rcvds, sents, ups, sentsAtSuspended, forkAcks} =
  forever $
    atomically (readTBQueue (subQ c)) >>= \case
      (_, connId, AEvt SAEConn ev) -> case ev of
        CONF confId _ _ _ -> void . forkIO $ runExceptT (A.allowConnection c connId confId (B.pack name)) >>= either (hPutStrLn stderr . ("allow: " <>) . show) pure
        CON _ -> incr cons
        MSG meta _ _ -> ack connId meta (Just "rcpt") >> incr msgs
        RCVD meta _ -> ack connId meta Nothing >> incr rcvds
        SENT {} -> incr sents
        ERR e -> hPutStrLn stderr (name <> " ERR " <> show e)
        _ -> pure ()
      (_, _, AEvt SAENone (UP _ conns)) -> atomically $ modifyTVar' ups (+ length conns)
      (_, _, AEvt SAENone SUSPENDED) -> atomically $ readTVar sents >>= writeTVar sentsAtSuspended . Just
      _ -> pure ()
  where
    ack connId meta rcpt =
      readTVarIO forkAcks >>= \case
        True -> void . forkIO $ ackAsync c connId meta rcpt
        False -> ackAsync c connId meta rcpt

memberConnIds :: AgentClient -> IO ([B.ByteString], Int)
memberConnIds c = do
  rows <- withTransaction (agentClientStore c) $ \db ->
    DB.query_ db "SELECT c.*, r.*, s.* FROM connections c JOIN rcv_queues r ON r.conn_id = c.conn_id JOIN snd_queues s ON s.conn_id = c.conn_id" :: IO [[SQLData]]
  rowBytes <- evaluate $ if null rows then 0 else sum (map (sum . map footprint) rows) `div` length rows
  cids <- evaluate $ mapMaybe rowConnId rows
  pure (cids, rowBytes)
  where
    rowConnId = \case
      SQLBlob cid : _ -> Just cid
      _ -> Nothing
    footprint = \case
      SQLBlob b -> arrayFootprint (B.length b)
      SQLText t -> arrayFootprint (T.length t)
      _ -> 0
    arrayFootprint len = 16 + ((len + 15) `div` 16) * 16

sendBatch :: AgentClient -> [B.ByteString] -> B.ByteString -> IO ()
sendBatch c cids body =
  runExceptT (A.sendMessages c (zipWith req [0 :: Int ..] cids)) >>= \case
    Left e -> hPutStrLn stderr ("sendMessages: " <> show e)
    Right rs -> forM_ (lefts rs) $ hPutStrLn stderr . ("sendMessages: " <>) . show
  where
    req i cid = (cid, PQEncOn, noMsgFlags, if i == 0 then A.VRValue (Just 1) body else A.VRRef 1)

runServer :: HasTestEnv => IO ()
runServer =
  withSmpServerConfigOn (transport @TLS) (cfgMS (ASType SQSMemory SMSMemory)) testPort $ \_ -> do
    putStrLn "ready"
    void $ evaluate . length =<< getContents

runPeer :: HasTestEnv => IO ()
runPeer = do
  b <- getSMPAgentClient' 2 scenarioCfg scenarioServers (testPath "agent-b.db")
  cs <- newCounters
  conns <- newTVarIO ([] :: [ShortByteString])
  _ <- forkIO $ processEvents "peer" b cs
  jobs <- newTQueueIO
  replicateM_ 8 . forkIO . forever $ join (atomically $ readTQueue jobs)
  putStrLn "ready"
  let loop = do
        eof <- isEOF
        unless eof $ do
          line <- B.getLine
          case B.words line of
            ["join", uri] -> atomically $ writeTQueue jobs (joinLink b conns uri)
            ["wait-con", k] -> waitCount "peer CON" (cons cs) (readInt k) >> putStrLn "ok"
            ["wait-msg", k] -> waitCount "peer MSG" (msgs cs) (readInt k) >> putStrLn "ok"
            ["wait-rcvd", k] -> waitCount "peer RCVD" (rcvds cs) (readInt k) >> putStrLn "ok"
            ["send"] -> sendAll b (sents cs) conns "peer message" >>= \k -> putStrLn ("ok " <> show k)
            _ -> hPutStrLn stderr ("peer: " <> B.unpack line)
          unless (line == "quit") loop
  loop
  A.disposeAgentClient b
  where
    readInt = maybe 0 fst . B.readInt

joinLink :: AgentClient -> TVar [ShortByteString] -> B.ByteString -> IO ()
joinLink b conns uri = case strDecode @(ConnectionRequestUri 'CMInvitation) uri of
  Left e -> hPutStrLn stderr ("peer: link " <> e)
  Right cReq ->
    runExceptT
      ( do
          (connId, _) <- A.prepareConnectionToJoin b 1 True cReq PQSupportOn
          _ <- A.joinConnection b NRMInteractive 1 connId True cReq "peer" PQSupportOn SMSubscribe
          pure connId
      )
      >>= \case
        Left e -> hPutStrLn stderr ("peer: join " <> show e)
        Right connId -> atomically $ modifyTVar' conns (toShort connId :)

sendAll :: AgentClient -> TVar Int -> TVar [ShortByteString] -> B.ByteString -> IO Int
sendAll c sentsV conns body = do
  cids <- readTVarIO conns
  s0 <- readTVarIO sentsV
  forM_ cids $ \cid ->
    runExceptT (A.sendMessage c (fromShort cid) PQEncOn noMsgFlags body) >>= either (hPutStrLn stderr . ("send: " <>) . show) (const $ pure ())
  waitCount "SENT" sentsV (s0 + length cids)
  pure (length cids)

spawnRole :: String -> IO Peer
spawnRole role = do
  exe <- getExecutablePath
  env <- filter ((/= "PINNED_ROLE") . fst) <$> getEnvironment
  (Just hIn, Just hOut, _, _) <- createProcess (proc exe []) {env = Just (("PINNED_ROLE", role) : env), std_in = CreatePipe, std_out = CreatePipe}
  hSetBuffering hIn LineBuffering
  ready <- hGetLine hOut
  unless (ready == "ready") $ error (role <> ": " <> ready)
  Peer hIn hOut <$> newMVar ()

peerSend :: Peer -> B.ByteString -> IO ()
peerSend Peer {peerIn, peerLock} line = withMVar peerLock $ \_ -> B.hPutStrLn peerIn line

peerCmd :: Peer -> B.ByteString -> IO String
peerCmd p@Peer {peerOut} line = peerSend p line >> hGetLine peerOut

runMeasured :: HasTestEnv => IO ()
runMeasured = do
  n <- maybe 1000 read <$> lookupEnv "PINNED_N"
  out <- fromMaybe "pinned-census.jsonl" <$> lookupEnv "PINNED_OUT"
  label <- fromMaybe "baseline" <$> lookupEnv "PINNED_LABEL"
  order <- fromMaybe "receive-first" <$> lookupEnv "PINNED_ORDER"
  groupSize <- maybe 250 read <$> lookupEnv "PINNED_GROUP"
  server <- spawnRole "server"
  peer <- spawnRole "peer"
  cs@Counters {cons, msgs, rcvds, sents, ups, sentsAtSuspended, forkAcks} <- newCounters
  started <- getCurrentTime
  let dbA = testPath "agent-a.db"
      startAgent = do
        c <- getSMPAgentClient' 1 scenarioCfg scenarioServers dbA
        t <- forkIO $ processEvents "measured" c cs
        pure (c, t)
      census state c = forM_ [state, state <> " again"] $ \state' -> do
        v <- pinnedCensus state' (agentSites c)
        now <- getCurrentTime
        LB.appendFile out $ J.encode (J.object ["variant" .= label, "n" .= n, "seconds" .= (realToFrac (diffUTCTime now started) :: Double), "census" .= v]) <> "\n"
        putStrLn $ "census " <> state'
      restart c t = do
        killThread t
        A.disposeAgentClient c
        performMajorGC
        ct@(c', _) <- startAgent
        u0 <- readTVarIO ups
        runExceptT (A.subscribeAllConnections c' False Nothing) >>= either (hPutStrLn stderr . ("subscribe: " <>) . show) pure
        waitCount "UP" ups (u0 + n)
        threadDelay 2000000
        pure ct
      sendFirst c expected = do
        (keys, rowBytes) <- memberConnIds c
        putStrLn $ "member rows: " <> show (length keys) <> ", pinned bytes per row " <> show rowBytes <> ", groups of " <> show groupSize
        forM_ (chunks keys) $ \group -> do
          s0 <- readTVarIO sents
          sendBatch c group "measured message"
          waitCount "measured SENT" sents (s0 + length group)
        _ <- peerCmd peer ("wait-msg " <> B.pack (show expected))
        waitCount "measured RCVD" rcvds expected
        threadDelay 2000000
      chunks xs = case splitAt groupSize xs of
        ([], _) -> []
        (g, rest) -> g : chunks rest
      suspendDuringSends state c expected = do
        atomically $ writeTVar forkAcks True >> writeTVar sentsAtSuspended Nothing
        keys <- take groupSize . fst <$> memberConnIds c
        s0 <- readTVarIO sents
        t0 <- getCurrentTime
        sampler <- forkIO $ sampleOps (takeDirectory out </> "ops.jsonl") state c cs t0 s0
        sendBatch c keys "measured message"
        t1 <- getCurrentTime
        A.suspendAgent c suspendDelay
        atSuspended <- timeout (suspendDelay + 120000000) . atomically $ readTVar sentsAtSuspended >>= maybe retry pure
        t2 <- getCurrentTime
        threadDelay 10000000
        beforeForeground <- readTVarIO sents
        A.foregroundAgent c
        let k = length keys
        waitCount "measured SENT after foreground" sents (s0 + k)
        t3 <- getCurrentTime
        killThread sampler
        let secs a b = realToFrac (diffUTCTime b a) :: Double
            result =
              J.object
                [ "variant" .= label,
                  "n" .= n,
                  "group" .= k,
                  "state" .= state,
                  "enqueue_seconds" .= secs t0 t1,
                  "suspended_after_seconds" .= (secs t1 t2 <$ atSuspended),
                  "sent_before_suspended" .= (subtract s0 <$> atSuspended),
                  "sent_after_suspended_before_foreground" .= ((beforeForeground -) <$> atSuspended),
                  "sent_after_foreground" .= (s0 + k - beforeForeground),
                  "all_sent_seconds" .= secs t1 t3
                ]
        LB.appendFile (takeDirectory out </> "suspend.jsonl") $ J.encode result <> "\n"
        LB.putStrLn $ "suspend " <> J.encode result
        _ <- peerCmd peer ("wait-msg " <> B.pack (show expected))
        waitCount "measured RCVD" rcvds expected
        atomically $ writeTVar forkAcks False
        threadDelay 2000000
        census state c
      receive expected = do
        m0 <- readTVarIO msgs
        r <- peerCmd peer "send"
        putStrLn $ "peer sent: " <> r
        waitCount "measured MSG" msgs (m0 + n)
        _ <- peerCmd peer ("wait-rcvd " <> B.pack (show expected))
        threadDelay 2000000
      sendEach c cids expected = do
        k <- sendAll c sents cids "measured message"
        putStrLn $ "measured sent: " <> show k
        _ <- peerCmd peer ("wait-msg " <> B.pack (show expected))
        threadDelay 2000000
  (c0, t0) <- startAgent
  census "S0 started" c0
  cids <- newTVarIO []
  forConcurrently_ [1 .. 8 :: Int] $ \w -> forM_ [w, w + 8 .. n] $ \_ ->
    runExceptT (A.createConnection c0 NRMInteractive 1 True True SCMInvitation Nothing Nothing (IKLinkPQ PQSupportOn) False SMSubscribe) >>= \case
      Left e -> hPutStrLn stderr ("create: " <> show e)
      Right (connId, CCLink cReq _) -> do
        cid <- evaluate $ toShort connId
        atomically $ modifyTVar' cids (cid :)
        peerSend peer ("join " <> strEncode cReq)
  waitCount "measured CON" cons n
  _ <- peerCmd peer ("wait-con " <> B.pack (show n))
  threadDelay 2000000
  census "S1 connections made" c0
  killThread t0
  A.disposeAgentClient c0
  performMajorGC
  (c1, t1) <- startAgent
  u0 <- readTVarIO ups
  runExceptT (A.subscribeAllConnections c1 False Nothing) >>= either (hPutStrLn stderr . ("subscribe: " <>) . show) pure
  waitCount "UP" ups (u0 + n)
  threadDelay 2000000
  census "S2 restarted and subscribed" c1
  cLast <-
    if order == "send-first"
      then do
        sendFirst c1 n
        census "S3 sent first" c1
        receive n
        census "S4 received after the send" c1
        suspendDuringSends "S5 suspended during sends" c1 (n + groupSize)
        (c2, _) <- restart c1 t1
        census "S6 restarted and subscribed" c2
        suspendDuringSends "S7 suspended during the first sends after a restart" c2 (n + 2 * groupSize)
        pure c2
      else do
        receive n
        census "S3 received with receipts" c1
        sendEach c1 cids n
        census "S4 sent" c1
        receive (2 * n)
        sendEach c1 cids (2 * n)
        census "S5 received and sent again" c1
        u1 <- readTVarIO ups
        A.reconnectAllServers c1
        waitCount "UP after reconnect" ups (u1 + n)
        threadDelay 2000000
        census "S6 reconnected" c1
        pure c1
  readTVarIO rcvds >>= \r -> putStrLn ("receipts received: " <> show r)
  peerSend peer "quit"
  hClose (peerIn server)
  A.disposeAgentClient cLast

suspendDelay :: Int
suspendDelay = 600000000

sampleOps :: FilePath -> String -> AgentClient -> Counters -> UTCTime -> Int -> IO ()
sampleOps path state c Counters {msgs, sents} t0 s0 = forever $ do
  now <- getCurrentTime
  v <- atomically $ do
    st <- readTVar (agentState c)
    ops <- forM opSels $ \(name, sel) -> (\AgentOpState {opSuspended, opsInProgress} -> name .= (opSuspended, opsInProgress)) <$> readTVar (sel c)
    diag <- forM diagSels $ \(name, sel) -> (name .=) <$> readTVar (sel deliveryDiag)
    errs <- readTVar (diagErrors deliveryDiag)
    sent <- readTVar sents
    rcvd <- readTVar msgs
    mq <- lengthTBQueue (msgQ c)
    sq <- lengthTBQueue (subQ c)
    cmdWorkers <- M.size <$> readTVar (asyncCmdWorkers c)
    deliveryWorkers <- M.size <$> readTVar (smpDeliveryWorkers c)
    pure . J.object $
      [ "state" .= state,
        "seconds" .= (realToFrac (diffUTCTime now t0) :: Double),
        "agent_state" .= show st,
        "ops" .= J.object ops,
        "sent" .= (sent - s0),
        "msgs" .= rcvd,
        "msg_q" .= mq,
        "sub_q" .= sq,
        "cmd_workers" .= cmdWorkers,
        "delivery_workers" .= deliveryWorkers,
        "errors" .= errs
      ]
        <> diag
  LB.appendFile path $ J.encode v <> "\n"
  threadDelay 1000000
  where
    opSels :: [(J.Key, AgentClient -> TVar AgentOpState)]
    opSels = [("rcv_network", rcvNetworkOp), ("snd_files", sndFilesOp), ("msg_delivery", msgDeliveryOp), ("snd_network", sndNetworkOp), ("database", databaseOp)]
    diagSels :: [(J.Key, DeliveryDiag -> TVar Int)]
    diagSels = [("delivery_items", diagDeliveryItems), ("sending", diagSending), ("retrying", diagRetrying), ("retry_blocked", diagRetryBlocked), ("cmd_items", diagCmdItems)]
