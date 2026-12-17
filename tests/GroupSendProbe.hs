{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TupleSections #-}

module GroupSendProbe
  ( threadCensus,
    heapCensusIPE,
    agentProbe,
    dbProbe,
    rtsProbe,
  )
where

import Control.Concurrent.STM
import qualified Control.Exception as E
import Control.Monad
import Data.Aeson ((.=))
import qualified Data.Aeson as J
import qualified Data.Aeson.Key as JK
import qualified Data.ByteString.Char8 as B
import Data.IORef (readIORef)
import Data.List (sortOn)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Ord (Down (..))
import qualified Data.Text as T
import Data.Word (Word64)
import Database.SQLite.Simple (Only (..))
import Foreign.C.String (CString, peekCString)
import Foreign.Marshal.Alloc (allocaBytes)
import GHC.Conc.Sync (ThreadStatus (..), listThreads, myThreadId, threadLabel, threadStatus)
import GHC.Profiling (requestHeapCensus)
import GHC.Stack.CloneStack (StackEntry (..), cloneThreadStack, decode)
import GHC.Stats (GCDetails (..), RTSStats (..), getRTSStats)
import Numeric (readHex)
import Simplex.Messaging.Agent.Client (AgentClient (..), AgentOpState (..), SMPConnectedClient (..), SessionVar (..), agentClientStore)
import Simplex.Messaging.Agent.Stats (getAgentSMPServerStats, probeAckTimeouts, probeLateAcks)
import Simplex.Messaging.Agent.Store.Common (withTransaction)
import qualified Simplex.Messaging.Agent.Store.DB as DB
import Data.Time.Clock (diffUTCTime, getCurrentTime)
import Simplex.Messaging.Client (ProtocolClient (..), TBQueueInfo (..), getProtocolClientQueuesInfo, pClientLastReceived, pClientSentCommandsCount, pClientTimeoutErrorCount)
import Simplex.Messaging.Encoding.String (strEncode)
import Simplex.Messaging.Transport (THandleParams (..))
import System.Mem (performBlockingMajorGC)
import System.Timeout (timeout)

foreign import ccall unsafe "gsend_ipe_describe" c_ipeDescribe :: Word64 -> CString -> Int -> IO Int

threadCensus :: IO J.Value
threadCensus = do
  self <- myThreadId
  tids <- filter (/= self) <$> listThreads
  rows <- forM tids $ \t -> do
    st <- threadStatus t
    lbl <- threadLabel t
    frames <- case st of
      ThreadFinished -> pure []
      ThreadDied -> pure []
      _ -> either (\(_ :: E.SomeException) -> []) id <$> E.try (cloneThreadStack t >>= decode)
    let inner = map entry . take 14 $ reverse frames
    pure ((show st, fromMaybe "" lbl, inner), length frames)
  let groups = M.fromListWith (\(n, d) (n', d') -> (n + n', max d d')) [(k, (1 :: Int, d)) | (k, d) <- rows]
      statuses = M.fromListWith (+) [(st, 1 :: Int) | ((st, _, _), _) <- rows]
  pure $
    J.object
      [ "threads" .= length tids,
        "statuses" .= statuses,
        "groups" .= [J.object ["count" .= n, "status" .= st, "label" .= lbl, "depth" .= d, "frames" .= fs] | ((st, lbl, fs), (n, d)) <- take 80 $ sortOn (Down . fst . snd) (M.toList groups)]
      ]
  where
    entry StackEntry {functionName, moduleName, srcLoc} = moduleName <> "." <> functionName <> " " <> srcLoc

heapCensusIPE :: FilePath -> IO J.Value
heapCensusIPE hpFile = do
  requestHeapCensus
  performBlockingMajorGC
  s <- B.readFile hpFile
  let sample = takeWhile (not . B.isPrefixOf "END_SAMPLE") . drop 1 $ lastSample (B.lines s)
      parsed = mapMaybe parseLine sample
  described <- forM parsed $ \(addr, n) -> (,n) <$> describe addr
  let byDesc = M.fromListWith (+) [(d, n) | (d, n) <- described]
      byType = M.fromListWith (+) [(closureDesc d, n) | (d, n) <- described]
  pure $
    J.object
      [ "total_bytes" .= sum (map snd parsed),
        "entries" .= length parsed,
        "by_closure_type" .= byType,
        "top" .= [J.object ["bytes" .= n, "desc" .= d] | (d, n) <- take 120 $ sortOn (Down . snd) (M.toList byDesc)]
      ]
  where
    lastSample ls = case [i | (i, l) <- zip [0 :: Int ..] ls, B.isPrefixOf "BEGIN_SAMPLE" l] of
      [] -> []
      is -> drop (last is) ls
    parseLine l = case B.split '\t' l of
      [a, n] -> (,) <$> readAddr a <*> (fst <$> B.readInt n)
      _ -> Nothing
    readAddr a = case readHex . B.unpack <$> B.stripPrefix "0x" a of
      Just [(x, "")] -> Just x
      _ -> Nothing
    describe :: Word64 -> IO String
    describe addr = allocaBytes 1024 $ \buf -> c_ipeDescribe addr buf 1024 >> peekCString buf
    closureDesc d = case T.splitOn "|" (T.pack d) of
      (_ : _ : _ : t : _) -> T.unpack t
      _ -> "?"

rtsProbe :: IO J.Value
rtsProbe = do
  RTSStats {gcs, major_gcs, max_mem_in_use_bytes, allocated_bytes, copied_bytes, mutator_cpu_ns, gc_cpu_ns, nonmoving_gc_cpu_ns, gc = GCDetails {gcdetails_live_bytes, gcdetails_large_objects_bytes, gcdetails_mem_in_use_bytes}} <- getRTSStats
  pure $
    J.object
      [ "gcs" .= gcs,
        "major_gcs" .= major_gcs,
        "allocated" .= allocated_bytes,
        "copied" .= copied_bytes,
        "mutator_cpu_ns" .= mutator_cpu_ns,
        "gc_cpu_ns" .= gc_cpu_ns,
        "nonmoving_gc_cpu_ns" .= nonmoving_gc_cpu_ns,
        "live" .= gcdetails_live_bytes,
        "large" .= gcdetails_large_objects_bytes,
        "mem" .= gcdetails_mem_in_use_bytes,
        "max_mem" .= max_mem_in_use_bytes
      ]

agentProbe :: AgentClient -> IO J.Value
agentProbe c = do
  (msgQLen, subQLen) <- atomically $ (,) <$> lengthTBQueue (msgQ c) <*> lengthTBQueue (subQ c)
  clients <- M.toList <$> readTVarIO (smpClients c)
  clientsInfo <- forM clients $ \((_, srv, _), v) ->
    atomically (tryReadTMVar (sessionVar v)) >>= \case
      Just (Right SMPConnectedClient {connectedClient = smp}) -> do
        (TBQueueInfo {qLength = sndLen}, TBQueueInfo {qLength = rcvLen}) <- getProtocolClientQueuesInfo smp
        sent <- pClientSentCommandsCount smp
        idle <- diffUTCTime <$> getCurrentTime <*> pClientLastReceived smp
        timeouts <- pClientTimeoutErrorCount smp
        pure $ J.object ["server" .= B.unpack (strEncode srv), "sndQ" .= sndLen, "rcvQ" .= rcvLen, "sentCommands" .= sent, "idle" .= (realToFrac idle :: Double), "timeouts" .= timeouts, "session" .= B.unpack (strEncode $ sessionId $ thParams smp)]
      Just (Left _) -> pure $ J.object ["server" .= B.unpack (strEncode srv), "error" .= True]
      Nothing -> pure $ J.object ["server" .= B.unpack (strEncode srv), "connecting" .= True]
  locks <- readTVarIO (connLocks c)
  holders <- atomically $ mapM tryReadTMVar (M.elems locks)
  let held = M.fromListWith (+) [(h, 1 :: Int) | Just h <- holders]
  delivery <- M.size <$> readTVarIO (smpDeliveryWorkers c)
  cmd <- M.size <$> readTVarIO (asyncCmdWorkers c)
  ops <- forM [("msgDelivery", msgDeliveryOp), ("sndNetwork", sndNetworkOp), ("rcvNetwork", rcvNetworkOp), ("database", databaseOp)] $ \(n, sel) -> do
    AgentOpState {opSuspended, opsInProgress} <- readTVarIO (sel c)
    pure $ JK.fromText n .= J.object ["suspended" .= opSuspended, "inProgress" .= opsInProgress]
  st <- readTVarIO (agentState c)
  stats <- mapM getAgentSMPServerStats . M.elems =<< readTVarIO (smpServersStats c)
  ackTimeouts <- readIORef probeAckTimeouts
  lateAcks <- readIORef probeLateAcks
  pure $
    J.object
      [ "ackTimeouts" .= ackTimeouts,
        "lateAcks" .= lateAcks,
        "msgQ" .= msgQLen,
        "subQ" .= subQLen,
        "clients" .= clientsInfo,
        "locks" .= M.size locks,
        "locksHeld" .= held,
        "deliveryWorkers" .= delivery,
        "cmdWorkers" .= cmd,
        "ops" .= J.object ops,
        "state" .= show st,
        "stats" .= stats
      ]

dbProbe :: AgentClient -> IO J.Value
dbProbe c =
  timeout 30000000 counts >>= \case
    Just v -> pure v
    Nothing -> pure $ J.object ["timeout" .= True]
  where
    counts = withTransaction (agentClientStore c) $ \db -> do
      [Only deliveries] <- DB.query_ db "SELECT count(*) FROM snd_message_deliveries" :: IO [Only Int]
      [Only commands] <- DB.query_ db "SELECT count(*) FROM commands" :: IO [Only Int]
      [Only sndMsgs] <- DB.query_ db "SELECT count(*) FROM snd_messages" :: IO [Only Int]
      [Only rcvMsgs] <- DB.query_ db "SELECT count(*) FROM rcv_messages" :: IO [Only Int]
      pure $ J.object ["deliveries" .= deliveries, "commands" .= commands, "snd_messages" .= sndMsgs, "rcv_messages" .= rcvMsgs]
