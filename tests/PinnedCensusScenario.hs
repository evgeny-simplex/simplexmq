{-# LANGUAGE DataKinds #-}
{-# LANGUAGE ExplicitNamespaces #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE ImplicitParams #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TupleSections #-}
{-# LANGUAGE TypeApplications #-}

module PinnedCensusScenario (pinnedCensusRole) where

import AgentTests.FunctionalAPITests (getSMPAgentClient')
import Control.Concurrent (MVar, forkIO, killThread, newMVar, threadDelay, withMVar)
import Control.Concurrent.Async (forConcurrently_, mapConcurrently)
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
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe, mapMaybe)
import qualified Data.Text as T
import Data.Time.Clock (UTCTime, diffUTCTime, getCurrentTime)
import Database.SQLite.Simple (SQLData (..))
import GHC.Conc.Sync (labelThread, listThreads, myThreadId, threadStatus)
import GroupSendProbe (agentProbe, dbProbe, heapCensusIPE, rtsProbe, threadCensus)
import PinnedCensus (agentSites, pinnedCensus)
import SMPAgentClient (agentCfg, initAgentServers)
import SMPClient (cfgMS, testPort, withSmpServerConfigOn)
import qualified Simplex.Messaging.Agent as A
import Simplex.Messaging.Agent.Client (AgentClient (..), agentClientStore)
import Simplex.Messaging.Agent.Env.SQLite (AgentConfig (..), InitialAgentServers (..))
import Simplex.Messaging.Agent.Protocol (AEvent (..), AEvt (..), ConnectionMode (..), ConnectionRequestUri, CreatedConnLink (..), MsgMeta (..), SAEntity (..), SConnectionMode (..))
import Simplex.Messaging.Agent.Store.Common (withTransaction)
import qualified Simplex.Messaging.Agent.Store.DB as DB
import Simplex.Messaging.Client (data NRMInteractive, ProtocolClientConfig (..), defaultNetworkConfig, defaultSMPClientConfig)
import Simplex.Messaging.Crypto.Ratchet (InitialKeys (..), data PQEncOn, data PQSupportOn)
import Simplex.Messaging.Encoding.String (strDecode, strEncode)
import Simplex.Messaging.Protocol (SubscriptionMode (..), noMsgFlags)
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
import Util (HasTestEnv, TestEnv (..), testDir, testPath)

data Counters = Counters
  { cons :: TVar Int,
    msgs :: TVar Int,
    rcvds :: TVar Int,
    sents :: TVar Int,
    ups :: TVar Int,
    downs :: TVar Int,
    sentsAtSuspended :: TVar (Maybe Int),
    forkAcks :: TVar Bool
  }

data Peer = Peer {peerIn :: Handle, peerOut :: Handle, peerLock :: MVar ()}

pinnedCensusRole :: String -> IO ()
pinnedCensusRole = \case
  "server" -> withRoleEnv 901 runServer
  "peer" -> withRoleEnv 902 runPeer
  _ -> withRoleEnv 903 runMeasured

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
newCounters = Counters <$> newTVarIO 0 <*> newTVarIO 0 <*> newTVarIO 0 <*> newTVarIO 0 <*> newTVarIO 0 <*> newTVarIO 0 <*> newTVarIO Nothing <*> newTVarIO False

incr :: TVar Int -> IO ()
incr v = atomically $ modifyTVar' v (+ 1)

waitCount :: String -> TVar Int -> Int -> IO ()
waitCount what v n = do
  secs <- maybe 900 read . mfilter (not . null) <$> lookupEnv "PINNED_WAIT"
  timeout (secs * 1000000) (atomically $ readTVar v >>= \x -> unless (x >= n) retry) >>= \case
    Just () -> pure ()
    Nothing -> readTVarIO v >>= \x -> hPutStrLn stderr ("timeout: " <> what <> " " <> show x <> " of " <> show n)

ackAsync :: AgentClient -> B.ByteString -> MsgMeta -> Maybe B.ByteString -> IO ()
ackAsync c connId MsgMeta {recipient = (msgId, _)} rcpt =
  runExceptT (A.ackMessageAsync c "" connId msgId rcpt) >>= either (hPutStrLn stderr . ("ack: " <>) . show) pure

withReceipts :: IO Bool
withReceipts = (/= Just "0") <$> lookupEnv "PINNED_RCPT"

processEvents :: String -> AgentClient -> Counters -> IO ()
processEvents name c Counters {cons, msgs, rcvds, sents, ups, downs, sentsAtSuspended, forkAcks} = do
  myThreadId >>= (`labelThread` ("scenario events " <> name))
  rcpt <- withReceipts
  forever $
    atomically (readTBQueue (subQ c)) >>= \case
      (_, connId, AEvt SAEConn ev) -> case ev of
        CONF confId _ _ _ -> void . forkIO $ runExceptT (A.allowConnectionAsync c "" connId confId (B.pack name)) >>= either (hPutStrLn stderr . ("allow: " <>) . show) pure
        CON _ -> incr cons
        MSG meta _ _ -> ack connId meta (if rcpt then Just "rcpt" else Nothing) >> incr msgs
        RCVD meta _ -> ack connId meta Nothing >> incr rcvds
        SENT {} -> incr sents
        ERR e -> hPutStrLn stderr (name <> " ERR " <> show e)
        _ -> pure ()
      (_, _, AEvt SAENone (UP _ conns)) -> atomically $ modifyTVar' ups (+ length conns)
      (_, _, AEvt SAENone (DOWN _ conns)) -> do
        atomically $ modifyTVar' downs (+ length conns)
        now <- getCurrentTime
        putStrLn $ name <> " DOWN at " <> show now <> ": " <> show (length conns) <> " connections"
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
  idleSeconds <- maybe 600 read <$> lookupEnv "PINNED_IDLE"
  sampleSeconds <- maybe 10 read <$> lookupEnv "PINNED_SAMPLE"
  heapFile <- lookupEnv "PINNED_HEAP"
  stopAfter <- fromMaybe "S5" <$> lookupEnv "PINNED_STOP"
  tbq <- maybe 1024 read . mfilter (not . null) <$> lookupEnv "PINNED_TBQ"
  pending <- maybe 2 read . mfilter (not . null) <$> lookupEnv "PINNED_PENDING"
  sendDelay <- maybe 10 read . mfilter (not . null) <$> lookupEnv "PINNED_SEND_DELAY"
  offlineSend <- (/= Just "0") <$> lookupEnv "PINNED_OFFLINE_SEND"
  rcpt <- withReceipts
  server <- spawnRole "server"
  peer <- spawnRole "peer"
  cs@Counters {cons, msgs, rcvds, sents, ups, sentsAtSuspended, forkAcks} <- newCounters
  started <- getCurrentTime
  putStrLn $ "started at " <> show started
  phaseV <- newTVarIO "S0"
  agentV <- newTVarIO Nothing
  let probeDir = takeDirectory out
      pe = ProbeEnv {probeDir, probeStarted = started, probePhase = phaseV, probeAgent = agentV, probeCounters = cs}
      phase p = atomically (writeTVar phaseV p) >> putStrLn ("phase " <> p)
  _ <- forkIO $ runSampler pe sampleSeconds
  let dbA = testPath "agent-a.db"
      startAgent = do
        c <- getSMPAgentClient' 1 scenarioCfg {tbqSize = tbq} scenarioServers dbA
        atomically $ writeTVar agentV (Just c)
        t <- forkIO $ processEvents "measured" c cs
        pure (c, t)
      census state c = do
        fullCensus pe state c heapFile
        census' state c
      census' state c = forM_ [state, state <> " again"] $ \state' -> do
        sites <- agentSites c
        v <- pinnedCensus state' sites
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
        _ <- forkIO $ midCensuses pe c [30, 120, 300, 600]
        forM_ (zip [1 :: Int ..] $ chunks keys) $ \(i, group) -> do
          s0 <- readTVarIO sents
          phase $ "S3 call " <> show i
          t0 <- getCurrentTime
          sendBatch c group "measured message"
          t1 <- getCurrentTime
          putStrLn $ "sendMessages " <> show i <> ": " <> show (length group) <> " connections, " <> show (diffUTCTime t1 t0)
          phase $ "S3 wait SENT " <> show i
          waitCount "measured SENT" sents (s0 + length group)
          t2 <- getCurrentTime
          putStrLn $ "SENT " <> show i <> ": " <> show (diffUTCTime t2 t1)
        phase "S3 wait peer MSG"
        _ <- peerCmd peer ("wait-msg " <> B.pack (show expected))
        phase "S3 wait RCVD"
        when rcpt $ waitCount "measured RCVD" rcvds expected
        tEnd <- getCurrentTime
        putStrLn $ "S3 all done: " <> show (diffUTCTime tEnd started)
        threadDelay 2000000
      chunks xs = case splitAt groupSize xs of
        ([], _) -> []
        (g, rest) -> g : chunks rest
      suspendDuringSends state c expected = do
        atomically $ writeTVar forkAcks True >> writeTVar sentsAtSuspended Nothing
        keys <- take groupSize . fst <$> memberConnIds c
        s0 <- readTVarIO sents
        t0 <- getCurrentTime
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
        when rcpt $ waitCount "measured RCVD" rcvds expected
        atomically $ writeTVar forkAcks False
        threadDelay 2000000
        census state c
      receive expected = do
        m0 <- readTVarIO msgs
        r <- peerCmd peer "send"
        putStrLn $ "peer sent: " <> r
        waitCount "measured MSG" msgs (m0 + n)
        when rcpt . void $ peerCmd peer ("wait-rcvd " <> B.pack (show expected))
        threadDelay 2000000
      sendEach c cids expected = do
        k <- sendAll c sents cids "measured message"
        putStrLn $ "measured sent: " <> show k
        _ <- peerCmd peer ("wait-msg " <> B.pack (show expected))
        threadDelay 2000000
      offline c t = do
        phase "S3 offline"
        killThread t
        A.disposeAgentClient c
        performMajorGC
        forM_ [1 .. pending :: Int] $ \i -> peerCmd peer "send" >>= \r -> putStrLn ("peer sent " <> show i <> ": " <> r)
        phase "S4 resubscribe and send"
        [m0, s0, u0] <- mapM readTVarIO [msgs, sents, ups]
        (c', _) <- startAgent
        tStart <- getCurrentTime
        _ <- forkIO $ runExceptT (A.subscribeAllConnections c' False Nothing) >>= either (hPutStrLn stderr . ("subscribe: " <>) . show) pure
        threadDelay $ sendDelay * 1000000
        keys <- if offlineSend then fst <$> memberConnIds c' else pure []
        tCall <- getCurrentTime
        unless (null keys) $ sendBatch c' keys "measured message"
        tReturn <- getCurrentTime
        putStrLn $ "sendMessages during resubscription: " <> show (length keys) <> " connections, " <> show (diffUTCTime tReturn tCall)
        let secs a b = realToFrac (diffUTCTime b a) :: Double
            after t' w = w >> secs t' <$> getCurrentTime
        [sentAt, upAt, msgAt, peerAt] <-
          mapConcurrently
            id
            [ after tCall $ waitCount "measured SENT" sents (s0 + length keys),
              after tStart $ waitCount "UP" ups (u0 + n),
              after tStart $ waitCount "measured MSG" msgs (m0 + pending * n),
              after tCall . void $ peerCmd peer ("wait-msg " <> B.pack (show $ length keys))
            ]
        [m1, s1, u1] <- mapM readTVarIO [msgs, sents, ups]
        let result =
              J.object
                [ "variant" .= label,
                  "n" .= n,
                  "pending" .= pending,
                  "send_delay" .= sendDelay,
                  "call_seconds" .= secs tCall tReturn,
                  "all_sent_after_call" .= sentAt,
                  "all_up_after_start" .= upAt,
                  "all_received_after_start" .= msgAt,
                  "peer_received_after_call" .= peerAt,
                  "received" .= (m1 - m0),
                  "sent" .= (s1 - s0),
                  "up" .= (u1 - u0)
                ]
        LB.appendFile (takeDirectory out </> "offline.jsonl") $ J.encode result <> "\n"
        LB.putStrLn $ "offline " <> J.encode result
        threadDelay 2000000
        census "S4 resubscribed during a send" c'
        pure c'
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
    if order == "offline"
      then offline c1 t1
      else if order == "send-first"
      then do
        sendFirst c1 n
        census "S3 sent first" c1
        phase "S3 idle"
        threadDelay $ idleSeconds * 1000000
        census "S3 idle" c1
        phase "S4 receive"
        receive n
        census "S4 received after the send" c1
        phase "S5 suspend during sends"
        suspendDuringSends "S5 suspended during sends" c1 (n + groupSize)
        if stopAfter == "S5"
          then pure c1
          else do
            phase "S6 restart"
            (c2, _) <- restart c1 t1
            census "S6 restarted and subscribed" c2
            phase "S7 suspend during sends"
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

data ProbeEnv = ProbeEnv
  { probeDir :: FilePath,
    probeStarted :: UTCTime,
    probePhase :: TVar String,
    probeAgent :: TVar (Maybe AgentClient),
    probeCounters :: Counters
  }

probeSeconds :: ProbeEnv -> IO Double
probeSeconds ProbeEnv {probeStarted} = realToFrac . (`diffUTCTime` probeStarted) <$> getCurrentTime

runSampler :: ProbeEnv -> Int -> IO ()
runSampler pe@ProbeEnv {probeDir, probePhase, probeAgent, probeCounters = Counters {cons, msgs, rcvds, sents, ups, downs}} secs = do
  myThreadId >>= (`labelThread` "probe sampler")
  forever $ do
    threadDelay $ secs * 1000000
    t <- probeSeconds pe
    p <- readTVarIO probePhase
    [cons', msgs', rcvds', sents', ups', downs'] <- mapM readTVarIO [cons, msgs, rcvds, sents, ups, downs]
    tids <- listThreads
    statuses <- M.fromListWith (+) . map ((,1 :: Int) . show) <$> mapM threadStatus tids
    rts <- rtsProbe
    agent <- readTVarIO probeAgent >>= mapM agentProbe
    LB.appendFile (probeDir </> "probe.jsonl") . (<> "\n") . J.encode $
      J.object
        [ "t" .= t,
          "phase" .= p,
          "counters" .= J.object ["cons" .= cons', "msgs" .= msgs', "rcvds" .= rcvds', "sents" .= sents', "ups" .= ups', "downs" .= downs'],
          "threads" .= length tids,
          "statuses" .= statuses,
          "rts" .= rts,
          "agent" .= agent
        ]

fullCensus :: ProbeEnv -> String -> AgentClient -> Maybe FilePath -> IO ()
fullCensus pe@ProbeEnv {probeDir} state c heapFile = do
  t0 <- probeSeconds pe
  threads <- threadCensus
  agent <- agentProbe c
  db <- dbProbe c
  t1 <- probeSeconds pe
  LB.appendFile (probeDir </> "states.jsonl") . (<> "\n") . J.encode $
    J.object ["state" .= state, "t" .= t0, "census_seconds" .= (t1 - t0), "threads" .= threads, "agent" .= agent, "db" .= db]
  forM_ heapFile $ \f -> do
    heap <- heapCensusIPE f
    t2 <- probeSeconds pe
    LB.appendFile (probeDir </> "heap.jsonl") . (<> "\n") . J.encode $ J.object ["state" .= state, "t" .= t2, "heap" .= heap]
  putStrLn $ "full census " <> state <> " in " <> show (t1 - t0) <> " s"

midCensuses :: ProbeEnv -> AgentClient -> [Int] -> IO ()
midCensuses pe@ProbeEnv {probeDir} c offsets = do
  myThreadId >>= (`labelThread` "probe mid census")
  start <- probeSeconds pe
  forM_ offsets $ \s -> do
    now <- probeSeconds pe
    threadDelay . max 0 $ round ((start + fromIntegral s - now) * 1000000)
    t <- probeSeconds pe
    threads <- threadCensus
    agent <- agentProbe c
    LB.appendFile (probeDir </> "states.jsonl") . (<> "\n") . J.encode $
      J.object ["state" .= ("S3 +" <> show s <> " s"), "t" .= t, "threads" .= threads, "agent" .= agent]
    putStrLn $ "mid census S3 +" <> show s <> " s"
