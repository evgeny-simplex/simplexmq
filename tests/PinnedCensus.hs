{-# LANGUAGE DataKinds #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MagicHash #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TupleSections #-}
{-# LANGUAGE UnboxedTuples #-}

module PinnedCensus
  ( PinnedArray,
    Site,
    site,
    bsArrays,
    keyArrays,
    serverArrays,
    agentSites,
    pinnedCensus,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.STM
import Control.Monad
import Data.Aeson ((.=))
import qualified Data.Aeson as J
import Data.Bits (complement, shiftR, (.&.))
import qualified Data.ByteArray as BA
import Data.ByteString.Internal (ByteString (..))
import Data.List (foldl')
import qualified Data.Map.Strict as M
import Data.Maybe (catMaybes)
import qualified Data.Set as S
import Data.Word (Word64)
import Foreign.Marshal.Alloc (free, mallocBytes)
import Foreign.Ptr (Ptr, ptrToWordPtr)
import Foreign.Storable (peekElemOff)
import GHC.Conc.Sync (listThreads)
import GHC.Exts (Int (..), MutableByteArray#, RealWorld, Word (..), addr2Int#, getSizeofMutableByteArray#, int2Word#, mutableByteArrayContents#)
import GHC.ForeignPtr (ForeignPtr (..), ForeignPtrContents (..))
import GHC.IO (IO (..))
import Simplex.Messaging.Agent.Client (AgentClient (..), SMPConnectedClient (..), SessionVar (..))
import Simplex.Messaging.Agent.Store (RcvQueueSub (..))
import Simplex.Messaging.Agent.TSessionSubs (SessSubs (..), TSessionSubs (..))
import qualified Data.List.NonEmpty as L
import Simplex.Messaging.Client (ProtocolClient (..), Request (..), ServerTransmission (..), pClientSentCommands)
import qualified Simplex.Messaging.Crypto as C
import Simplex.Messaging.Protocol (BrokerMsg (..), Cmd (..), Command (..), CorrId (..), EncRcvMsgBody (..), MsgId (..), ProtocolServer (..), RcvMessage (..))
import Simplex.Messaging.Transport (EntityId (..), THandleAuth (..), THandleParams (..), TransportPeer (..))
import System.CPUTime (getCPUTime)
import System.Mem (performBlockingMajorGC)

data PinnedArray = PinnedArray {arrayAddr :: Word64, arrayBytes :: Int, valueBytes :: Int}

data Site = Site {siteName :: String, siteEntries :: Int, siteArrays :: [PinnedArray]}

foreign import ccall unsafe "pinned_census_last_gc_major" c_lastGcMajor :: IO Int

foreign import ccall unsafe "pinned_census" c_pinnedCensus :: Ptr Word64 -> Ptr Word64 -> Int -> IO Int

foreign import ccall unsafe "pinned_block_sample" c_blockSample :: Word64 -> Ptr Word64 -> Int -> IO Int

blockSample :: Ptr Word64 -> Word64 -> IO [(Word64, String)]
blockSample buf start = do
  n <- c_blockSample start buf 256
  forM [0 .. n - 1] $ \i -> do
    bytes <- peekElemOff buf (3 * i)
    w0 <- peekElemOff buf (3 * i + 1)
    w1 <- peekElemOff buf (3 * i + 2)
    pure (bytes, concatMap hexByte (take (fromIntegral (min 16 bytes)) (wordBytes w0 <> wordBytes w1)))
  where
    wordBytes w = [fromIntegral (w `shiftR` (8 * k)) .&. 255 :: Word64 | k <- [0 .. 7]]
    hexByte b = [hexDigit (b `shiftR` 4), hexDigit (b .&. 15)]
    hexDigit d = "0123456789abcdef" !! fromIntegral d

otherBlocksJSON :: M.Map Word64 BlockInfo -> IO J.Value
otherBlocksJSON other = do
  buf <- mallocBytes (8 * 3 * 256)
  let starts = M.keys other
      every = max 1 (length starts `div` 30)
  sizes <- foldM (\m start -> foldl' (\m' (bytes, _) -> M.insertWith (+) bytes (1 :: Int) m') m <$> blockSample buf start) M.empty starts
  shown <- mapM (fmap (map (\(b, h) -> (b, length h `seq` h))) . blockSample buf) [s | (i, s) <- zip [0 :: Int ..] starts, i `mod` every == 0]
  free buf
  pure $
    J.object
      [ "array_sizes" .= [J.object ["bytes" .= b, "count" .= c] | (b, c) <- M.toList sizes],
        "samples" .= [[J.object ["bytes" .= b, "head" .= h] | (b, h) <- s] | s <- take 30 shown]
      ]

site :: String -> [a] -> (a -> IO [PinnedArray]) -> IO Site
site name xs f = Site name (length xs) . concat <$> mapM f xs

bsArrays :: ByteString -> IO [PinnedArray]
bsArrays (BS (ForeignPtr _ contents) len) = case contents of
  PlainPtr mba -> pure <$> arrayOf mba len
  MallocPtr mba _ -> pure <$> arrayOf mba len
  _ -> pure []

arrayOf :: MutableByteArray# RealWorld -> Int -> IO PinnedArray
arrayOf mba len = IO $ \s -> case getSizeofMutableByteArray# mba s of
  (# s', n #) ->
    let addr = W# (int2Word# (addr2Int# (mutableByteArrayContents# mba)))
     in (# s', PinnedArray (fromIntegral addr) (I# n) len #)

keyArrays :: BA.ByteArrayAccess k => k -> IO [PinnedArray]
keyArrays k = BA.withByteArray k $ \p -> pure [PinnedArray (fromIntegral (ptrToWordPtr p)) (BA.length k) (BA.length k)]

serverArrays :: ProtocolServer p -> IO [PinnedArray]
serverArrays ProtocolServer {keyHash = C.KeyHash kh} = bsArrays kh

privKeyArrays :: C.APrivateAuthKey -> IO [PinnedArray]
privKeyArrays (C.APrivateAuthKey _ pk) = case pk of
  C.PrivateKeyEd25519 k -> keyArrays k
  C.PrivateKeyEd448 k -> keyArrays k
  C.PrivateKeyX25519 k -> keyArrays k
  C.PrivateKeyX448 k -> keyArrays k

authArrays :: THandleAuth 'TClient -> IO [PinnedArray]
authArrays THAuthClient {peerServerPubKey = C.PublicKeyX25519 pk, sessSecret} =
  (<>) <$> keyArrays pk <*> maybe (pure []) (\(C.DhSecretX25519 s) -> keyArrays s) sessSecret

agentSites :: AgentClient -> IO [Site]
agentSites c = do
  sessions <- M.elems <$> readTVarIO (sessionSubs (currentSubs c))
  subs <- fmap concat . forM sessions $ \s -> (<>) <$> (M.elems <$> readTVarIO (activeSubs s)) <*> (M.elems <$> readTVarIO (pendingSubs s))
  conns <- S.toList <$> readTVarIO (subscrConns c)
  locks <- M.keys <$> readTVarIO (connLocks c)
  cmdWorkers <- M.keys <$> readTVarIO (asyncCmdWorkers c)
  deliveryWorkers <- M.keys <$> readTVarIO (smpDeliveryWorkers c)
  invs <- M.keys <$> readTVarIO (invLocks c)
  getMsgs <- M.keys <$> readTVarIO (getMsgLocks c)
  removed <- fmap concat . mapM (\(k, m) -> map (k,) . M.keys <$> readTVarIO m) . M.toList =<< readTVarIO (removedSubs c)
  clients <- M.toList <$> readTVarIO (smpClients c)
  params <- fmap catMaybes . forM clients $ \(_, v) -> (>>= either (const Nothing) (Just . thParams . connectedClient)) <$> atomically (tryReadTMVar (sessionVar v))
  stats <- M.keys <$> readTVarIO (smpServersStats c)
  subWorkers <- M.keys <$> readTVarIO (smpSubWorkers c)
  sentReqs <- fmap concat . forM clients $ \(_, v) ->
    atomically (tryReadTMVar (sessionVar v)) >>= \case
      Just (Right SMPConnectedClient {connectedClient = smp}) -> M.elems <$> readTVarIO (pClientSentCommands smp)
      _ -> pure []
  msgQBatches <- atomically $ do
    xs <- flushTBQueue (msgQ c)
    mapM_ (writeTBQueue (msgQ c)) xs
    pure xs
  sequence
    [ site "A1 currentSubs" subs $ \RcvQueueSub {connId, server, rcvId = EntityId rId, rcvPrivateKey} ->
        concat <$> sequence [bsArrays connId, serverArrays server, bsArrays rId, privKeyArrays rcvPrivateKey],
      site "A2 subscrConns" conns bsArrays,
      site "B1 connLocks" locks (const $ pure []),
      site "B2 asyncCmdWorkers" cmdWorkers $ \(cId, srv_) -> (<>) <$> bsArrays cId <*> maybe (pure []) serverArrays srv_,
      site "B3 smpDeliveryWorkers" deliveryWorkers $ \(srv, EntityId sId) -> (<>) <$> serverArrays srv <*> bsArrays sId,
      site "C1 invLocks" invs (const $ pure []),
      site "C2 getMsgLocks" getMsgs $ \(srv, EntityId rId) -> (<>) <$> serverArrays srv <*> bsArrays rId,
      site "C3 removedSubs" removed $ \((_, srv), EntityId rId) -> (<>) <$> serverArrays srv <*> bsArrays rId,
      site "D1 smpClients" clients $ \((_, srv, sessKey), _) -> (<>) <$> serverArrays srv <*> maybe (pure []) bsArrays sessKey,
      site "D1 smpClient params" params $ \THandleParams {sessionId, thAuth} -> (<>) <$> bsArrays sessionId <*> maybe (pure []) authArrays thAuth,
      site "D1 smpServersStats" stats (serverArrays . snd),
      site "D1 smpSubWorkers" subWorkers $ \(_, srv, sessKey) -> (<>) <$> serverArrays srv <*> maybe (pure []) bsArrays sessKey,
      site "E1 sentCommands" sentReqs $ \Request {corrId = CorrId cId, entityId = EntityId eId, command} ->
        concat <$> sequence [bsArrays cId, bsArrays eId, cmdArrays command],
      site "E2 msgQ" (concatMap (\(_, _, ts) -> L.toList ts) msgQBatches) $ \(EntityId eId, t) -> (<>) <$> bsArrays eId <*> stArrays t
    ]
  where
    cmdArrays :: Cmd -> IO [PinnedArray]
    cmdArrays (Cmd _ cmd) = case cmd of
      SEND _ body -> bsArrays body
      ACK msgId -> bsArrays (unMsgId msgId)
      _ -> pure []
    stArrays :: ServerTransmission e BrokerMsg -> IO [PinnedArray]
    stArrays = \case
      STEvent (Right m) -> msgArrays m
      STResponse cmd (Right m) -> (<>) <$> cmdArrays cmd <*> msgArrays m
      STResponse cmd _ -> cmdArrays cmd
      _ -> pure []
    msgArrays :: BrokerMsg -> IO [PinnedArray]
    msgArrays = \case
      MSG RcvMessage {msgId, msgBody = EncRcvMsgBody b} -> (<>) <$> bsArrays (unMsgId msgId) <*> bsArrays b
      _ -> pure []

statNames :: [J.Key]
statNames =
  [ "small_blocks",
    "small_filled",
    "small_arrays",
    "small_array_bytes",
    "small_unparsed",
    "pinned_large",
    "pinned_large_blocks",
    "large_arr_words",
    "large_arr_words_blocks",
    "large_stack",
    "large_stack_blocks",
    "large_other",
    "large_other_blocks",
    "gcs",
    "major_gcs",
    "gc_gen",
    "live_bytes",
    "large_objects_bytes",
    "mem_in_use_bytes",
    "block_fragmentation_bytes",
    "max_mem_in_use_bytes",
    "max_live_bytes",
    "generations",
    "nonmoving",
    "recorded_blocks"
  ]

data BlockInfo = BlockInfo {blockFilled :: Word64, blockArrays :: Word64}

blockOf :: Word64 -> Word64
blockOf a = a .&. complement 4095

majorGC :: IO ()
majorGC = go (50 :: Int)
  where
    go n = do
      performBlockingMajorGC
      major <- c_lastGcMajor
      when (major == 0 && n > 0) $ threadDelay 20000 >> go (n - 1)

censusBlocks :: IO ([Word64], M.Map Word64 BlockInfo)
censusBlocks = do
  let maxBlocks = 300000
  statsP <- mallocBytes (8 * 32)
  blocksP <- mallocBytes (8 * 3 * maxBlocks)
  n <- c_pinnedCensus statsP blocksP maxBlocks
  stats <- mapM (peekElemOff statsP) [0 .. n - 1]
  let recorded = fromIntegral (stats !! 24)
  blocks <- forM [0 .. recorded - 1] $ \i -> do
    start <- peekElemOff blocksP (3 * i)
    filled <- peekElemOff blocksP (3 * i + 1)
    arrays <- peekElemOff blocksP (3 * i + 2)
    pure (start, BlockInfo filled arrays)
  free statsP
  free blocksP
  pure (stats, M.fromList blocks)

censusAfterMajorGC :: Int -> IO ([Word64], M.Map Word64 BlockInfo)
censusAfterMajorGC retries = do
  majorGC
  r@(stats, _) <- censusBlocks
  if stats !! 15 + 1 /= stats !! 22 && retries > 0 then censusAfterMajorGC (retries - 1) else pure r

pinnedCensus :: String -> [Site] -> IO J.Value
pinnedCensus label sites = do
  (stats, blocks) <- censusAfterMajorGC 5
  threads <- length <$> listThreads
  cpu <- getCPUTime
  let siteBlocks = M.fromListWith S.union [(blockOf (arrayAddr a), S.singleton (siteName s)) | s <- sites, a <- siteArrays s]
      inCensus = M.intersectionWith (,) blocks siteBlocks
      unattributed = M.difference blocks siteBlocks
      sumFilled = sum . map blockFilled . M.elems
      sumArrays = sum . map blockArrays . filter ((/= maxBound) . blockArrays) . M.elems
  others <- otherBlocksJSON unattributed
  pure $
    J.object
      [ "state" .= label,
        "rts" .= J.object (zipWith (.=) statNames stats),
        "threads" .= threads,
        "cpu_seconds" .= (fromIntegral cpu / 1e12 :: Double),
        "arrays_per_block" .= histogram [1, 2, 4, 8, 16, 32, 64] (map blockArrays (M.elems blocks)),
        "filled_per_block" .= histogram [512, 1024, 2048, 3072, 4096] (map blockFilled (M.elems blocks)),
        "sites" .= map (siteJSON blocks siteBlocks) sites,
        "union" .= J.object ["blocks" .= M.size inCensus, "filled" .= sumFilled (M.map fst inCensus), "arrays" .= sumArrays (M.map fst inCensus)],
        "unattributed" .= J.object ["blocks" .= M.size unattributed, "filled" .= sumFilled unattributed, "arrays" .= sumArrays unattributed],
        "unattributed_contents" .= others
      ]

siteJSON :: M.Map Word64 BlockInfo -> M.Map Word64 (S.Set String) -> Site -> J.Value
siteJSON blocks siteBlocks Site {siteName, siteEntries, siteArrays} =
  J.object
    [ "site" .= siteName,
      "entries" .= siteEntries,
      "arrays" .= M.size distinct,
      "array_bytes" .= sum (map arrayBytes (M.elems distinct)),
      "value_bytes" .= sum (map valueBytes (M.elems distinct)),
      "oversized" .= length (filter (\a -> arrayBytes a > valueBytes a) (M.elems distinct)),
      "large" .= length (filter ((>= 3200) . arrayBytes) (M.elems distinct)),
      "blocks" .= S.size own,
      "blocks_in_census" .= M.size found,
      "blocks_filled" .= sum (map blockFilled (M.elems found)),
      "exclusive_blocks" .= M.size exclusive,
      "exclusive_filled" .= sum (map blockFilled (M.elems exclusive))
    ]
  where
    distinct = M.fromList [(arrayAddr a, a) | a <- siteArrays]
    own = S.fromList (map (blockOf . arrayAddr) siteArrays)
    found = M.restrictKeys blocks own
    exclusive = M.restrictKeys found (M.keysSet (M.filter (== S.singleton siteName) siteBlocks))

histogram :: [Word64] -> [Word64] -> [J.Value]
histogram bounds xs = [J.object ["upto" .= b, "count" .= n] | (b, n) <- zip (bounds <> [maxBound]) counts]
  where
    counts = foldl' (\acc x -> zipWith (+) acc [if bucket x == i then 1 else 0 | i <- [0 .. length bounds]]) (replicate (length bounds + 1) (0 :: Int)) xs
    bucket x = length (takeWhile (< x) bounds)
