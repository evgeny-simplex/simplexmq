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
import Data.Maybe (fromMaybe)
import Data.Time.Clock (diffUTCTime, getCurrentTime)
import PinnedCensus (agentSites, pinnedCensus)
import SMPAgentClient (agentCfg, initAgentServers)
import SMPClient (cfgMS, testPort, withSmpServerConfigOn)
import qualified Simplex.Messaging.Agent as A
import Simplex.Messaging.Agent.Client (AgentClient (..))
import Simplex.Messaging.Agent.Env.SQLite (AgentConfig (..), InitialAgentServers (..))
import Simplex.Messaging.Agent.Protocol (AEvent (..), AEvt (..), ConnectionMode (..), ConnectionRequestUri, CreatedConnLink (..), MsgMeta (..), SAEntity (..), SConnectionMode (..))
import Simplex.Messaging.Client (data NRMInteractive, ProtocolClientConfig (..), defaultNetworkConfig, defaultSMPClientConfig)
import Simplex.Messaging.Crypto.Ratchet (InitialKeys (..), data PQEncOn, data PQSupportOn)
import Simplex.Messaging.Encoding.String (strDecode, strEncode)
import Simplex.Messaging.Protocol (SubscriptionMode (..), noMsgFlags)
import Simplex.Messaging.Server.Env.STM (AStoreType (..))
import Simplex.Messaging.Server.MsgStore.Types (SMSType (..), SQSType (..))
import Simplex.Messaging.Transport (TLS, Transport (..))
import System.Directory (createDirectoryIfMissing)
import System.Environment (getEnvironment, getExecutablePath, lookupEnv)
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
    ups :: TVar Int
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
newCounters = Counters <$> newTVarIO 0 <*> newTVarIO 0 <*> newTVarIO 0 <*> newTVarIO 0 <*> newTVarIO 0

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
processEvents name c Counters {cons, msgs, rcvds, sents, ups} =
  forever $
    atomically (readTBQueue (subQ c)) >>= \case
      (_, connId, AEvt SAEConn ev) -> case ev of
        CONF confId _ _ _ -> void . forkIO $ runExceptT (A.allowConnection c connId confId (B.pack name)) >>= either (hPutStrLn stderr . ("allow: " <>) . show) pure
        CON _ -> incr cons
        MSG meta _ _ -> ackAsync c connId meta (Just "rcpt") >> incr msgs
        RCVD meta _ -> ackAsync c connId meta Nothing >> incr rcvds
        SENT {} -> incr sents
        ERR e -> hPutStrLn stderr (name <> " ERR " <> show e)
        _ -> pure ()
      (_, _, AEvt SAENone (UP _ conns)) -> atomically $ modifyTVar' ups (+ length conns)
      _ -> pure ()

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
  server <- spawnRole "server"
  peer <- spawnRole "peer"
  cs@Counters {cons, msgs, rcvds, sents, ups} <- newCounters
  started <- getCurrentTime
  let dbA = testPath "agent-a.db"
      startAgent = do
        c <- getSMPAgentClient' 1 scenarioCfg scenarioServers dbA
        t <- forkIO $ processEvents "measured" c cs
        pure (c, t)
      census state c = do
        sites <- agentSites c
        v <- pinnedCensus state sites
        now <- getCurrentTime
        LB.appendFile out $ J.encode (J.object ["variant" .= label, "n" .= n, "seconds" .= (realToFrac (diffUTCTime now started) :: Double), "census" .= v]) <> "\n"
        putStrLn $ "census " <> state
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
        atomically $ modifyTVar' cids (toShort connId :)
        peerSend peer ("join " <> strEncode cReq)
  waitCount "measured CON" cons n
  _ <- peerCmd peer ("wait-con " <> B.pack (show n))
  threadDelay 2000000
  census "S1 connections made" c0
  killThread t0
  A.disposeAgentClient c0
  performMajorGC
  (c1, _) <- startAgent
  u0 <- readTVarIO ups
  runExceptT (A.subscribeAllConnections c1 False Nothing) >>= either (hPutStrLn stderr . ("subscribe: " <>) . show) pure
  waitCount "UP" ups (u0 + n)
  threadDelay 2000000
  census "S2 restarted and subscribed" c1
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
  readTVarIO rcvds >>= \r -> putStrLn ("receipts received: " <> show r)
  peerSend peer "quit"
  hClose (peerIn server)
  A.disposeAgentClient c1
