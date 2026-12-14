{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE StrictData #-}
{-# LANGUAGE TemplateHaskell #-}

module Simplex.Messaging.Agent.Store.SQLite.DB
  ( BoolInt (..),
    Binary (..),
    Connection (..),
    SlowQueryStats (..),
    TrackQueries (..),
    FromField (..),
    ToField (..),
    SQLError,
    open,
    close,
    execute,
    execute_,
    executeMany,
    query,
    query_,
    blobFieldDecoder,
    fromTextField_,
    DBTrace,
    dbTrace,
    traceTxn,
    traceAction,
  )
where

import Control.Concurrent (ThreadId, forkIO, myThreadId)
import Control.Concurrent.STM
import Control.Exception
import Control.Monad (forever, when)
import Crypto.Hash (Digest, MD5, hash)
import qualified Data.Aeson.TH as J
import Data.ByteArray.Encoding (Base (Base16), convertToBase)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.IORef
import Data.Int (Int64)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (decodeLatin1, encodeUtf8)
import qualified Data.Text.IO as TIO
import Data.Time (diffUTCTime, getCurrentTime)
import Data.Typeable (Typeable)
import Data.Word (Word64)
import Database.SQLite.Simple (FromRow, ResultError (..), Query, SQLData (..), SQLError, ToRow (..))
import qualified Database.SQLite.Simple as SQL
import Database.SQLite.Simple.FromField (FieldParser, FromField (..), returnError)
import Database.SQLite.Simple.Internal (Field (..))
import Database.SQLite.Simple.Ok (Ok (Ok))
import Database.SQLite.Simple.ToField (ToField (..))
import GHC.Clock (getMonotonicTimeNSec)
import System.Directory (createDirectoryIfMissing)
import System.Environment (lookupEnv)
import System.FilePath ((</>))
import System.IO (IOMode (..), hFlush, openFile)
import System.IO.Unsafe (unsafePerformIO)
import Simplex.Messaging.Parsers (defaultJSON)
import Simplex.Messaging.TMap (TMap)
import qualified Simplex.Messaging.TMap as TM
import Simplex.Messaging.Util (diffToMicroseconds, tshow)

newtype BoolInt = BI {unBI :: Bool}
  deriving newtype (FromField, ToField)

newtype Binary a = Binary {fromBinary :: a}
  deriving newtype (FromField, ToField)

data Connection = Connection
  { conn :: SQL.Connection,
    track :: TrackQueries,
    slow :: TMap Query SlowQueryStats
  }

data TrackQueries = TQAll | TQSlow Int64 | TQOff
  deriving (Eq)

data SlowQueryStats = SlowQueryStats
  { count :: Int64,
    timeMax :: Int64,
    timeAvg :: Int64,
    errs :: Map Text Int
  }
  deriving (Show)

timeIt :: Connection -> Query -> IO a -> IO a
timeIt Connection {slow, track} sql a
  | track == TQOff = makeQuery
  | otherwise = do
      t <- getCurrentTime
      r <- makeQuery
      t' <- getCurrentTime
      let diff = diffToMicroseconds $ diffUTCTime t' t
      when (trackQuery diff) $ atomically $ TM.alter (updateQueryStats diff) sql slow
      pure r
  where
    makeQuery =
      a `catch` \e -> do
        atomically $ TM.alter (Just . updateQueryErrors e) sql slow
        throwIO e
    trackQuery diff = case track of
      TQOff -> False
      TQSlow t -> diff > t
      TQAll -> True
    updateQueryErrors :: SomeException -> Maybe SlowQueryStats -> SlowQueryStats
    updateQueryErrors e Nothing = SlowQueryStats 0 0 0 $ M.singleton (tshow e) 1
    updateQueryErrors e (Just st@SlowQueryStats {errs}) =
      st {errs = M.alter (Just . maybe 1 (+ 1)) (tshow e) errs}
    updateQueryStats :: Int64 -> Maybe SlowQueryStats -> Maybe SlowQueryStats
    updateQueryStats diff Nothing = Just $ SlowQueryStats 1 diff diff M.empty
    updateQueryStats diff (Just SlowQueryStats {count, timeMax, timeAvg, errs}) =
      Just $
        SlowQueryStats
          { count = count + 1,
            timeMax = max timeMax diff,
            timeAvg = (timeAvg * count + diff) `div` (count + 1),
            errs
          }

open :: String -> TrackQueries -> IO Connection
open f track = do
  conn <- SQL.open f
  slow <- TM.emptyIO
  pure Connection {conn, slow, track}

close :: Connection -> IO ()
close = SQL.close . conn

execute :: ToRow q => Connection -> Query -> q -> IO ()
execute c sql q = traceStmt sql (toRow q) $ timeIt c sql $ SQL.execute (conn c) sql q
{-# INLINE execute #-}

execute_ :: Connection -> Query -> IO ()
execute_ c sql = traceStmt sql [] $ timeIt c sql $ SQL.execute_ (conn c) sql
{-# INLINE execute_ #-}

executeMany :: ToRow q => Connection -> Query -> [q] -> IO ()
executeMany c sql qs = traceStmt sql (concatMap toRow qs) $ timeIt c sql $ SQL.executeMany (conn c) sql qs
{-# INLINE executeMany #-}

query :: (ToRow q, FromRow r) => Connection -> Query -> q -> IO [r]
query c sql q = traceStmt sql (toRow q) $ timeIt c sql $ SQL.query (conn c) sql q
{-# INLINE query #-}

query_ :: FromRow r => Connection -> Query -> IO [r]
query_ c sql = traceStmt sql [] $ timeIt c sql $ SQL.query_ (conn c) sql
{-# INLINE query_ #-}

data DBTrace = DBTrace
  { traceQueue :: TQueue Text,
    traceSeq :: IORef Int64,
    traceTxns :: IORef (Map ThreadId [Int64]),
    traceSeen :: IORef (S.Set Text),
    traceSelf :: IORef (Map Int64 Word64)
  }

dbTrace :: Maybe DBTrace
dbTrace = unsafePerformIO $
  lookupEnv "SIMPLEX_DB_TRACE" >>= \case
    Just dir | not (null dir) -> do
      createDirectoryIfMissing True dir
      t0 <- getMonotonicTimeNSec
      h <- openFile (dir </> ("db-trace-" <> show t0 <> ".tsv")) WriteMode
      traceQueue <- newTQueueIO
      traceSeq <- newIORef 0
      traceTxns <- newIORef M.empty
      traceSeen <- newIORef S.empty
      traceSelf <- newIORef M.empty
      _ <- forkIO $ forever $ do
        ls <- atomically $ (:) <$> readTQueue traceQueue <*> flushTQueue traceQueue
        mapM_ (TIO.hPutStrLn h) ls
        hFlush h
      pure $ Just DBTrace {traceQueue, traceSeq, traceTxns, traceSeen, traceSelf}
    _ -> pure Nothing
{-# NOINLINE dbTrace #-}

emit :: DBTrace -> [Text] -> IO ()
emit DBTrace {traceQueue} = atomically . writeTQueue traceQueue . T.intercalate "\t"

hashHex :: ByteString -> Text
hashHex = decodeLatin1 . BS.take 16 . convertToBase Base16 . (hash :: ByteString -> Digest MD5)

traceTxn :: DBTrace -> Text -> Bool -> Word64 -> IO a -> IO a
traceTxn tr@DBTrace {traceSeq, traceTxns, traceSelf} store priority tReq a = do
  tAcq <- getMonotonicTimeNSec
  tid <- myThreadId
  n <- atomicModifyIORef' traceSeq $ \i -> (i + 1, i + 1)
  atomicModifyIORef' traceTxns $ \m -> (M.insertWith (++) tid [n] m, ())
  let done res = do
        tRel <- getMonotonicTimeNSec
        atomicModifyIORef' traceTxns $ \m -> (M.update (\ns -> if length ns > 1 then Just (drop 1 ns) else Nothing) tid m, ())
        self <- atomicModifyIORef' traceSelf $ \m -> (M.delete n m, M.findWithDefault 0 n m)
        emit tr ["T", tshow n, store, if priority then "1" else "0", T.drop 9 (tshow tid), tshow tReq, tshow tAcq, tshow tRel, res, tshow self]
  r <- a `onException` done "err"
  done "ok"
  pure r

traceAction :: IO a -> IO a
traceAction a = case dbTrace of
  Nothing -> a
  Just tr -> do
    n <- currentTxn tr
    t0 <- getMonotonicTimeNSec
    r <- a
    t1 <- getMonotonicTimeNSec
    emit tr ["A", tshow n, tshow t0, tshow t1]
    pure r

currentTxn :: DBTrace -> IO Int64
currentTxn DBTrace {traceTxns} = do
  tid <- myThreadId
  (\case Just (n : _) -> n; _ -> 0) . M.lookup tid <$> readIORef traceTxns

traceStmt :: Query -> [SQLData] -> IO a -> IO a
traceStmt sql ps a = case dbTrace of
  Nothing -> a
  Just tr@DBTrace {traceSeen, traceSelf} -> do
    t0 <- getMonotonicTimeNSec
    let stmt res = do
          t1 <- getMonotonicTimeNSec
          n <- currentTxn tr
          let text = SQL.fromQuery sql
              qh = hashHex $ encodeUtf8 text
              ph = if null ps then "" else hashHex $ encodeUtf8 $ tshow ps
              verb = T.toUpper $ T.takeWhile (`notElem` (" \n\t(" :: String)) $ T.stripStart text
              values = if verb == "SELECT" || verb == "WITH" then T.intercalate "\US" (map value ps) else ""
          new <- atomicModifyIORef' traceSeen $ \s -> if S.member qh s then (s, False) else (S.insert qh s, True)
          when new $ emit tr ["Q", qh, T.unwords $ T.words text]
          emit tr ["S", tshow n, tshow t0, tshow (t1 - t0), verb, qh, ph, res, values]
          t2 <- getMonotonicTimeNSec
          atomicModifyIORef' traceSelf $ \m -> (M.insertWith (+) n (t2 - t1) m, ())
        value = \case
          SQLInteger i -> tshow i
          SQLFloat d -> tshow d
          SQLText t -> T.map (\c -> if c == '\t' || c == '\n' || c == '\US' then ' ' else c) (T.take 40 t)
          SQLBlob b -> "blob:" <> tshow (BS.length b)
          SQLNull -> "null"
    r <- a `onException` stmt "err"
    stmt "ok"
    pure r

blobFieldDecoder :: Typeable k => (ByteString -> Either String k) -> FieldParser k
blobFieldDecoder dec = \case
  f@(Field (SQLBlob b) _) ->
    case dec b of
      Right k -> Ok k
      Left e -> returnError ConversionFailed f ("couldn't parse field: " ++ e)
  f -> returnError ConversionFailed f "expecting SQLBlob column type"

fromTextField_ :: Typeable a => (Text -> Maybe a) -> Field -> Ok a
fromTextField_ fromText = \case
  f@(Field (SQLText t) _) ->
    case fromText t of
      Just x -> Ok x
      _ -> returnError ConversionFailed f ("invalid text: " <> T.unpack t)
  f -> returnError ConversionFailed f "expecting SQLText column type"

$(J.deriveJSON defaultJSON ''SlowQueryStats)
