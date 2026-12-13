{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}
{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE StrictData #-}
{-# LANGUAGE TupleSections #-}
{-# LANGUAGE TypeApplications #-}

module Main (main) where

import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.Async (forConcurrently, forConcurrently_, replicateConcurrently_)
import Control.Concurrent.STM
import qualified Control.Exception as E
import Control.Logger.Simple (LogConfig (..), LogLevel (..), setLogLevel, withGlobalLogging)
import Control.Monad
import Control.Monad.Trans.Except (runExceptT)
import Crypto.Random (ChaChaDRG)
import Data.Array.IO (IOUArray, newArray, readArray, writeArray)
import qualified "base64-bytestring" Data.ByteString.Base64 as B64
import qualified Data.ByteString.Char8 as B
import Data.IORef
import Data.List (foldl')
import qualified Data.List.NonEmpty as L
import qualified Data.Map.Strict as M
import Data.Time.Clock (getCurrentTime)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import qualified Simplex.Messaging.Crypto as C
import Simplex.Messaging.Client
import Simplex.Messaging.Encoding.String (strDecode, strEncode)
import Simplex.Messaging.Protocol
  ( Cmd (..),
    Command (..),
    QueueIdsKeys (..),
    QueueReqData (..),
    SMPServer,
    SParty (..),
    SubscriptionMode (..),
    pattern NoEntity,
  )
import System.Directory (doesFileExist)
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.IO
import System.Random (randomRIO)

type Hist = IOUArray Int Int

nBuckets :: Int
nBuckets = 2081

bucketOf :: Int -> Int
bucketOf us
  | us < 1000 = max 0 us `div` 10
  | us < 100_000 = 100 + (us - 1000) `div` 100
  | us < 10_000_000 = 1090 + (us - 100_000) `div` 10_000
  | otherwise = 2080

bucketUpper :: Int -> Int
bucketUpper b
  | b < 100 = (b + 1) * 10
  | b < 1090 = 1000 + (b - 99) * 100
  | b < 2080 = 100_000 + (b - 1089) * 10_000
  | otherwise = 10_000_000

data Win = Win Int Int Int Int

emptyWin :: Win
emptyWin = Win 0 0 0 0

addWin :: Win -> Win -> Win
addWin (Win n1 m1 a1 b1) (Win n2 m2 a2 b2) = Win (n1 + n2) (max m1 m2) (a1 + a2) (b1 + b2)

data LatSet = LatSet
  { lsName :: String,
    lsHists :: IORef [Hist],
    lsWins :: IORef [IORef Win]
  }

data Lat = Lat Hist (IORef Win)

newLatSet :: IORef [LatSet] -> String -> IO LatSet
newLatSet reg name = do
  ls <- LatSet name <$> newIORef [] <*> newIORef []
  atomicModifyIORef' reg $ \xs -> (xs <> [ls], ())
  pure ls

newLat :: LatSet -> IO Lat
newLat LatSet {lsHists, lsWins} = do
  h <- newArray (0, nBuckets) 0
  w <- newIORef emptyWin
  atomicModifyIORef' lsHists $ \xs -> (h : xs, ())
  atomicModifyIORef' lsWins $ \xs -> (w : xs, ())
  pure $ Lat h w

recordLat :: Lat -> Int -> IO ()
recordLat (Lat h w) us = do
  let b = bucketOf us
  v <- readArray h b
  writeArray h b (v + 1)
  m <- readArray h nBuckets
  when (us > m) $ writeArray h nBuckets us
  atomicModifyIORef' w $ \x -> (addWin x (Win 1 us (fromEnum (us >= 100_000)) (fromEnum (us >= 500_000))), ())

drainWins :: LatSet -> IO Win
drainWins LatSet {lsWins} = readIORef lsWins >>= foldM (\acc w -> addWin acc <$> atomicModifyIORef' w (\x -> (emptyWin, x))) emptyWin

percentiles :: LatSet -> IO String
percentiles LatSet {lsHists} = do
  hs <- readIORef lsHists
  counts <- forM [0 .. nBuckets - 1] $ \b -> sum <$> mapM (`readArray` b) hs
  mx <- foldM (\m h -> max m <$> readArray h nBuckets) 0 hs
  let total = sum counts
      cum = scanl1 (+) counts
      pct :: Double -> Int
      pct p =
        let target = ceiling (p * fromIntegral total)
         in case [b | (b, c) <- zip [0 ..] cum, c >= target] of
              (b : _) -> bucketUpper b
              [] -> 0
  pure $
    if total == 0
      then "n=0"
      else "n=" <> show total <> " p50_us=" <> show (pct 0.5) <> " p90_us=" <> show (pct 0.9) <> " p99_us=" <> show (pct 0.99) <> " p999_us=" <> show (pct 0.999) <> " max_us=" <> show mx

data Env = Env
  { phase :: IORef String,
    counters :: [(String, IORef Int)],
    lats :: IORef [LatSet],
    lastErr :: IORef String
  }

newEnv :: [String] -> IO Env
newEnv names = Env <$> newIORef "setup" <*> mapM (\n -> (n,) <$> newIORef 0) names <*> newIORef [] <*> newIORef ""

counter :: Env -> String -> IORef Int
counter Env {counters} n = maybe (error $ "no counter " <> n) id $ lookup n counters

incr :: IORef Int -> IO ()
incr r = atomicModifyIORef' r $ \n -> (n + 1, ())

addTo :: IORef Int -> Int -> IO ()
addTo r k = atomicModifyIORef' r $ \n -> (n + k, ())

nowNs :: IO Word64
nowNs = getMonotonicTimeNSec

usSince :: Word64 -> IO Int
usSince t0 = (\t -> fromIntegral ((t - t0) `div` 1000)) <$> nowNs

epochMs :: IO Integer
epochMs = round . (* 1000) <$> getPOSIXTime

say :: String -> IO ()
say s = do
  t <- epochMs
  putStrLn $ show t <> " " <> s

setPhase :: Env -> String -> IO ()
setPhase env p = writeIORef (phase env) p >> say ("PHASE " <> p)

reporter :: FilePath -> Env -> [String] -> IO ()
reporter out env latNames = withFile (out <> ".timeseries.csv") WriteMode $ \h -> do
  hSetBuffering h LineBuffering
  hPutStrLn h $ foldl' (\a x -> a <> "," <> x) "epoch_ms,phase" (map fst (counters env) <> concatMap (\n -> map ((n <> "_") <>) ["n", "max_us", "ge100ms", "ge500ms"]) latNames)
  forever $ do
    threadDelay 1_000_000
    t <- epochMs
    ph <- readIORef (phase env)
    cs <- mapM (readIORef . snd) (counters env)
    sets <- readIORef (lats env)
    ws <- forM latNames $ \n -> do
      let matching = filter ((== n) . lsName) sets
      foldM (\acc ls -> addWin acc <$> drainWins ls) emptyWin matching
    hPutStrLn h $ foldl' (\a x -> a <> "," <> x) (show t <> "," <> ph) (map show cs <> concatMap (\(Win n m a b) -> map show [n, m, a, b]) ws)

printLats :: Env -> String -> IO ()
printLats env prefix = do
  sets <- readIORef (lats env)
  forM_ sets $ \ls -> percentiles ls >>= \p -> say ("LAT " <> prefix <> lsName ls <> " " <> p)

type Sample = (String, Integer, Int)

newSampler :: IO (IORef [Sample], String -> Int -> IO ())
newSampler = do
  samples <- newIORef []
  let sample ph us = do
        t <- epochMs
        atomicModifyIORef' samples $ \xs -> ((ph, t, us) : xs, ())
  pure (samples, sample)

pinger :: Env -> Lat -> FilePath -> Double -> [SMPClient] -> IO ()
pinger env l f rate = go . cycle
  where
    period = round (1_000_000 / rate) :: Int
    go [] = pure ()
    go cs@(c : rest) =
      doesFileExist f >>= \case
        True -> do
          void $ forkIO $ do
            t <- nowNs
            runExceptT (sendProtocolCommand c NRMBackground Nothing NoEntity (Cmd SIdleClient PING)) >>= \case
              Right _ -> usSince t >>= recordLat l >> incr (counter env "pings")
              Left e -> incr (counter env "ping_err") >> writeIORef (lastErr env) ("HELD PING " <> classify e)
          threadDelay period
          go rest
        False -> threadDelay 100_000 >> go cs

writeSamples :: FilePath -> IORef [Sample] -> IO ()
writeSamples out samples = do
  xs <- reverse <$> readIORef samples
  withFile (out <> ".connects.csv") WriteMode $ \h -> do
    hPutStrLn h "phase,epoch_ms,us"
    forM_ xs $ \(ph, t, us) -> hPutStrLn h $ ph <> "," <> show t <> "," <> show us

type KV = M.Map String String

parseKV :: [String] -> KV
parseKV args = M.fromList [(k, drop 1 v) | a <- args, let (k, v) = break (== '=') a]

req :: KV -> String -> IO String
req kv k = maybe (hPutStrLn stderr ("missing " <> k) >> exitFailure) pure $ M.lookup k kv

opt :: Read a => KV -> String -> a -> IO a
opt kv k d = case M.lookup k kv of
  Nothing -> pure d
  Just s -> case reads s of
    [(x, "")] -> pure x
    _ -> hPutStrLn stderr ("bad " <> k) >> exitFailure

serverArg :: KV -> IO SMPServer
serverArg kv = req kv "server" >>= either (\e -> hPutStrLn stderr e >> exitFailure) pure . strDecode . B.pack

connectClient :: TVar ChaChaDRG -> SMPServer -> Int -> IO () -> IO (Either SMPClientError SMPClient)
connectClient g srv i onDisconnect = do
  ts <- getCurrentTime
  getProtocolClient g NRMBackground (fromIntegral i, srv, Nothing) defaultSMPClientConfig {qSize = 256} [] Nothing ts (\_ -> onDisconnect)

chunks :: Int -> [a] -> [[a]]
chunks _ [] = []
chunks n xs = let (a, b) = splitAt n xs in a : chunks n b

classify :: SMPClientError -> String
classify = \case
  PCEResponseTimeout -> "timeout"
  PCENetworkError _ -> "network"
  PCEProtocolError e -> "protocol " <> show e
  PCETransportError e -> "transport " <> show e
  e -> take 60 (show e)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  hSetBuffering stderr LineBuffering
  args <- getArgs
  withGlobalLogging LogConfig {lc_file = Nothing, lc_stderr = True} $ do
    setLogLevel LogError
    case args of
      ("create" : rest) -> runCreate (parseKV rest)
      ("sub" : rest) -> runSub (parseKV rest)
      ("conn" : rest) -> runConn (parseKV rest)
      _ -> hPutStrLn stderr "usage: smp-stress create|sub|conn key=value..." >> exitFailure

runCreate :: KV -> IO ()
runCreate kv = do
  srv <- serverArg kv
  out <- req kv "out"
  keysFile <- req kv "keys"
  conns <- opt kv "conns" (500 :: Int)
  queues <- opt kv "queues" (100 :: Int)
  conc <- opt kv "conc" (4 :: Int)
  env <- newEnv ["created", "new_err", "skey_err", "conn_err"]
  latNew <- newLatSet (lats env) "new"
  latSkey <- newLatSet (lats env) "skey"
  latConn <- newLatSet (lats env) "connect"
  g <- C.newRandom
  rKeys@(_, rpKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
  (_, spKey) <- atomically $ C.generateAuthKeyPair C.SX25519 g
  (dhKey, _) <- atomically $ C.generateKeyPair @'C.X25519 g
  say $ "START create conns=" <> show conns <> " queues=" <> show queues <> " conc=" <> show conc
  _ <- forkIO $ reporter out env ["new", "skey", "connect"]
  t0 <- nowNs
  let connectN base = fmap concat $ forM (chunks 50 [0 .. conns - 1]) $ \is -> forConcurrently is $ \i -> do
        l <- newLat latConn
        let go n = do
              t <- nowNs
              connectClient g srv (base + i) (pure ()) >>= \case
                Right c -> usSince t >>= recordLat l >> pure c
                Left e
                  | n > (0 :: Int) -> incr (counter env "conn_err") >> threadDelay 500_000 >> go (n - 1)
                  | otherwise -> fail $ "connect error: " <> show e
        go 5
  rcs <- connectN 0
  scs <- connectN 100000
  t1 <- nowNs
  say $ "CONNECTED " <> show (2 * conns) <> " in_ms=" <> show ((t1 - t0) `div` 1_000_000)
  setPhase env "create"
  let perWorker = queues `div` conc
  ridss <- forConcurrently (zip rcs scs) $ \(rc, sc) -> fmap concat $ forConcurrently [1 .. conc] $ \_ -> do
    ln <- newLat latNew
    ls <- newLat latSkey
    acc <- newIORef []
    replicateM_ perWorker $ do
      ta <- nowNs
      runExceptT (createSMPQueue rc NRMBackground Nothing rKeys dhKey Nothing SMSubscribe (QRMessaging Nothing) Nothing) >>= \case
        Left e -> incr (counter env "new_err") >> writeIORef (lastErr env) ("NEW " <> show e)
        Right QIK {rcvId, sndId} -> do
          usSince ta >>= recordLat ln
          tb <- nowNs
          runExceptT (secureSndSMPQueue sc NRMBackground spKey sndId) >>= \case
            Left e -> incr (counter env "skey_err") >> writeIORef (lastErr env) ("SKEY " <> show e)
            Right () -> do
              usSince tb >>= recordLat ls
              incr (counter env "created")
              modifyIORef' acc (rcvId :)
    readIORef acc
  t2 <- nowNs
  let rids = concat ridss
      n = length rids
      ms = (t2 - t1) `div` 1_000_000
  ne <- readIORef (counter env "new_err")
  se <- readIORef (counter env "skey_err")
  ce <- readIORef (counter env "conn_err")
  le <- readIORef (lastErr env)
  say $ "CREATED queues=" <> show n <> " in_ms=" <> show ms <> " per_s=" <> show (fromIntegral n * 1000 `div` max 1 (fromIntegral ms) :: Int) <> " new_err=" <> show ne <> " skey_err=" <> show se <> " conn_err=" <> show ce <> " last_err=" <> show le
  setPhase env "done"
  withFile keysFile WriteMode $ \h -> do
    B.hPutStrLn h $ B64.encode $ C.encodePrivKey rpKey
    forM_ rids $ B.hPutStrLn h . strEncode
  threadDelay 1_500_000
  printLats env ""
  mapM_ closeProtocolClient (rcs <> scs)
  say "END"

runSub :: KV -> IO ()
runSub kv = do
  srv <- serverArg kv
  out <- req kv "out"
  keysFile <- req kv "keys"
  conns <- opt kv "conns" (1000 :: Int)
  chunkSize <- opt kv "chunk" (100 :: Int)
  connConc <- opt kv "connConc" (200 :: Int)
  restarts <- opt kv "restarts" (1 :: Int)
  hold <- opt kv "hold" (10 :: Int)
  ls <- B.lines <$> B.readFile keysFile
  (rpKey, rids) <- case ls of
    (k : rs) -> either fail pure $ (,) <$> (B64.decode k >>= C.decodePrivKey) <*> mapM strDecode (filter (not . B.null) rs)
    [] -> fail "empty keys file"
  let nq = length rids
      groups = chunks ((nq + conns - 1) `div` conns) rids
  env <- newEnv ["subscribed_queues", "connected", "connects", "conn_err", "sub_ok", "sub_err", "sub_timeout", "disconnects"]
  let gauge = counter env "subscribed_queues"
      conCnt = counter env "connected"
  latSets <- newIORef M.empty
  let latFor name = do
        ph <- readIORef (phase env)
        let key = ph <> "_" <> name
        m <- readIORef latSets
        case M.lookup key m of
          Just s -> newLat s
          Nothing -> do
            s <- newLatSet (lats env) key
            atomicModifyIORef' latSets $ \m' -> (M.insert key s m', ())
            newLat s
  g <- C.newRandom
  sem <- newTVarIO connConc
  say $ "START sub conns=" <> show conns <> " queues=" <> show nq <> " chunk=" <> show chunkSize <> " restarts=" <> show restarts
  _ <- forkIO $ reporter out env ["sub_connect", "sub_batch", "resub1_connect", "resub1_batch", "resub2_connect", "resub2_batch"]
  setPhase env "sub"
  t0 <- nowNs
  let worker (i, qs) = forever $ do
        down <- newEmptyTMVarIO
        atomically $ readTVar sem >>= \n -> if n > 0 then writeTVar sem (n - 1) else retry
        c <-
          let go = do
                l <- latFor "connect"
                t <- nowNs
                connectClient g srv i (atomically $ void $ tryPutTMVar down ()) >>= \case
                  Right c -> usSince t >>= recordLat l >> incr (counter env "connects") >> pure c
                  Left _ -> do
                    incr (counter env "conn_err")
                    d <- randomRIO (200_000, 500_000)
                    threadDelay d
                    go
           in go `E.finally` atomically (modifyTVar' sem (+ 1))
        incr conCnt
        mySubs <- newIORef (0 :: Int)
        forConcurrently_ (chunks chunkSize qs) $ \ch -> forM_ (L.nonEmpty ch) $ \ch' -> do
          l <- latFor "batch"
          t <- nowNs
          rs <- subscribeSMPQueues c (L.map (,rpKey) ch')
          usSince t >>= recordLat l
          let oks = length [() | Right _ <- L.toList rs]
              errs = [e | Left e <- L.toList rs]
          addTo (counter env "sub_ok") oks
          addTo mySubs oks
          addTo gauge oks
          forM_ errs $ \e -> do
            incr (counter env (if e == PCEResponseTimeout then "sub_timeout" else "sub_err"))
            writeIORef (lastErr env) ("SUB " <> classify e)
        atomically $ takeTMVar down
        atomicModifyIORef' conCnt $ \n -> (n - 1, ())
        incr (counter env "disconnects")
        k <- readIORef mySubs
        atomicModifyIORef' gauge $ \n -> (n - k, ())
        closeProtocolClient c
        d <- randomRIO (100_000, 500_000)
        threadDelay d
  _ <- forkIO $ forConcurrently_ (zip [0 ..] groups) worker
  let waitFor :: Int -> IO Bool -> IO Bool
      waitFor n p = do
        ok <- p
        if ok || n <= 0 then pure ok else threadDelay 20_000 >> waitFor (n - 1) p
      limit = 300 * 50
  ok0 <- waitFor limit ((>= nq) <$> readIORef gauge)
  t1 <- nowNs
  g0 <- readIORef gauge
  say $ "SUBSCRIBED queues=" <> show g0 <> " of=" <> show nq <> " complete=" <> show ok0 <> " in_ms=" <> show ((t1 - t0) `div` 1_000_000) <> " per_s=" <> show (fromIntegral g0 * 1_000_000_000 `div` max 1 (fromIntegral (t1 - t0)) :: Int)
  setPhase env "hold"
  threadDelay (hold * 1_000_000)
  forM_ [1 .. restarts] $ \r -> do
    setPhase env ("down" <> show r)
    okd <- waitFor (900 * 50) ((== 0) <$> readIORef conCnt)
    td <- nowNs
    say $ "DISCONNECTED_ALL restart=" <> show r <> " complete=" <> show okd
    setPhase env ("resub" <> show r)
    okr <- waitFor limit ((>= nq) <$> readIORef gauge)
    tr <- nowNs
    gr <- readIORef gauge
    say $ "RESUBSCRIBED_ALL restart=" <> show r <> " queues=" <> show gr <> " complete=" <> show okr <> " ms_since_all_disconnected=" <> show ((tr - td) `div` 1_000_000)
    setPhase env ("hold" <> show r)
    threadDelay (hold * 1_000_000)
  cs <- mapM (\(n, ref) -> (n,) <$> readIORef ref) (counters env)
  le <- readIORef (lastErr env)
  say $ "TOTAL " <> unwords [n <> "=" <> show v | (n, v) <- cs] <> " last_err=" <> show le
  printLats env ""
  say "END"

runConn :: KV -> IO ()
runConn kv = do
  srv <- serverArg kv
  out <- req kv "out"
  idle <- opt kv "idle" (10000 :: Int)
  conc <- opt kv "conc" (200 :: Int)
  hold <- opt kv "hold" (30 :: Int)
  churn <- opt kv "churn" (60 :: Int)
  churnConc <- opt kv "churnConc" (200 :: Int)
  let afterChurn = M.findWithDefault "close" "afterChurn" kv
  closeWait <- opt kv "closeWait" (60 :: Int)
  heldMax <- opt kv "heldMax" (120 :: Int)
  pingRate <- opt kv "pingRate" (0 :: Double)
  let pingFile = M.lookup "pingFile" kv
  env <- newEnv ["opened", "open_err", "churned", "churn_err", "disconnects", "pings", "ping_err"]
  latOpen <- newLatSet (lats env) "open_connect"
  latChurn <- newLatSet (lats env) "churn_connect"
  latPing <- newLatSet (lats env) "churn_ping"
  latHeldPing <- newLatSet (lats env) "held_ping"
  (samples, sample) <- newSampler
  g <- C.newRandom
  say $ "START conn idle=" <> show idle <> " conc=" <> show conc <> " hold=" <> show hold <> " churn=" <> show churn <> " churnConc=" <> show churnConc <> " afterChurn=" <> afterChurn <> " closeWait=" <> show closeWait <> " heldMax=" <> show heldMax <> " pingRate=" <> show pingRate <> " pingFile=" <> maybe "none" id pingFile
  _ <- forkIO $ reporter out env ["open_connect", "churn_connect", "churn_ping", "held_ping"]
  let waitFor :: Int -> IO Bool -> IO Bool
      waitFor n p = do
        ok <- p
        if ok || n <= 0 then pure ok else threadDelay 20_000 >> waitFor (n - 1) p
  setPhase env "open"
  next <- newIORef (0 :: Int)
  held <- newIORef []
  t0 <- nowNs
  replicateConcurrently_ conc $ do
    l <- newLat latOpen
    let loop = do
          i <- atomicModifyIORef' next $ \n -> (n + 1, n)
          when (i < idle) $ do
            let go = do
                  t <- nowNs
                  connectClient g srv i (incr (counter env "disconnects")) >>= \case
                    Right c -> do
                      us <- usSince t
                      recordLat l us
                      sample "open" us
                      incr (counter env "opened")
                      atomicModifyIORef' held (\cs -> (c : cs, ()))
                    Left e -> incr (counter env "open_err") >> writeIORef (lastErr env) ("OPEN " <> classify e) >> threadDelay 100_000 >> go
            go
            loop
    loop
  t1 <- nowNs
  oe <- readIORef (counter env "open_err")
  say $ "OPENED n=" <> show idle <> " in_ms=" <> show ((t1 - t0) `div` 1_000_000) <> " per_s=" <> show (fromIntegral idle * 1_000_000_000 `div` max 1 (fromIntegral (t1 - t0)) :: Int) <> " errors=" <> show oe
  setPhase env "hold"
  threadDelay (hold * 1_000_000)
  setPhase env "churn"
  tc0 <- nowNs
  let deadline = tc0 + fromIntegral churn * 1_000_000_000
  replicateConcurrently_ churnConc $ do
    l <- newLat latChurn
    lp <- newLat latPing
    let loop k = do
          now <- nowNs
          when (now < deadline) $ do
            t <- nowNs
            connectClient g srv (1_000_000 + k) (pure ()) >>= \case
              Right c -> do
                us <- usSince t
                recordLat l us
                sample "churn" us
                tp <- nowNs
                runExceptT (sendProtocolCommand c NRMBackground Nothing NoEntity (Cmd SIdleClient PING)) >>= \case
                  Right _ -> usSince tp >>= recordLat lp
                  Left e -> incr (counter env "churn_err") >> writeIORef (lastErr env) ("PING " <> classify e)
                closeProtocolClient c
                incr (counter env "churned")
              Left e -> incr (counter env "churn_err") >> writeIORef (lastErr env) ("CHURN " <> classify e) >> threadDelay 100_000
            loop (k + 1)
    loop (0 :: Int)
  tc1 <- nowNs
  nc <- readIORef (counter env "churned")
  ce <- readIORef (counter env "churn_err")
  say $ "CHURNED n=" <> show nc <> " in_ms=" <> show ((tc1 - tc0) `div` 1_000_000) <> " per_s=" <> show (fromIntegral nc * 1_000_000_000 `div` max 1 (fromIntegral (tc1 - tc0)) :: Int) <> " errors=" <> show ce
  d <- readIORef (counter env "disconnects")
  cs <- readIORef held
  case afterChurn of
    "held" -> do
      setPhase env "held"
      forM_ pingFile $ \f -> when (pingRate > 0 && not (null cs)) $ do
        l <- newLat latHeldPing
        void $ forkIO $ pinger env l f pingRate cs
      okh <- waitFor (heldMax * 50) ((>= idle) <$> readIORef (counter env "disconnects"))
      th1 <- nowNs
      hd <- readIORef (counter env "disconnects")
      say $ "HELD disconnects=" <> show hd <> " complete=" <> show okh <> " in_ms=" <> show ((th1 - tc1) `div` 1_000_000)
      setPhase env "close"
      mapM_ closeProtocolClient cs
    "closewait" -> do
      setPhase env "close"
      mapM_ closeProtocolClient cs
      tcl <- nowNs
      say $ "CLOSED n=" <> show (length cs) <> " in_ms=" <> show ((tcl - tc1) `div` 1_000_000)
      setPhase env "closewait"
      threadDelay (closeWait * 1_000_000)
    _ -> do
      setPhase env "close"
      mapM_ closeProtocolClient cs
      threadDelay 3_000_000
  writeSamples out samples
  le <- readIORef (lastErr env)
  say $ "TOTAL opened=" <> show (length cs) <> " disconnects_before_close=" <> show d <> " last_err=" <> show le
  printLats env ""
  say "END"
