{-# LANGUAGE BangPatterns #-}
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
{-# OPTIONS_GHC -fno-full-laziness -fno-cse #-}

module EncodersCensus (encodersCensusRole) where

import AgentTests.DoubleRatchetTests (initRatchets, initRatchetsKEMAccepted)
import AgentTests.FunctionalAPITests (getSMPAgentClient')
import Control.Concurrent (MVar, forkIO, killThread, newEmptyMVar, newMVar, putMVar, takeMVar, threadDelay, withMVar)
import Control.Concurrent.STM
import Control.Exception (evaluate)
import Control.Monad
import Control.Monad.Trans.Except (ExceptT, runExceptT)
import Data.Aeson ((.=))
import qualified Data.Aeson as J
import qualified Data.ByteString.Base64.URL as U
import qualified Data.ByteString.Char8 as B
import qualified Data.ByteString.Lazy.Char8 as LB
import Data.IORef
import Data.List.NonEmpty (NonEmpty (..))
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import Data.Time.Clock (diffUTCTime, getCurrentTime)
import Data.Time.Clock.System (getSystemTime)
import Data.Word (Word64, Word8)
import qualified Data.X509 as X
import Foreign.Marshal.Alloc (mallocBytes)
import Foreign.Ptr (Ptr)
import Foreign.Storable (peekElemOff)
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Stats (RTSStats (..), getRTSStats)
import qualified Network.Socket as S
import qualified Network.Socket.ByteString as SB
import qualified Network.TLS as T
import SMPAgentClient (agentCfg, initAgentServers)
import SMPClient (cfgMS, testPort, updateCfg, withSmpServerConfigOn)
import qualified Simplex.Messaging.Agent as A
import Simplex.Messaging.Agent.Client (AgentClient (agentEnv, subQ))
import Simplex.Messaging.Agent.Env.SQLite (AgentConfig (smpCfg, tbqSize), Env (store), InitialAgentServers (netCfg))
import qualified Simplex.Messaging.Agent.Protocol as AP
import Simplex.Messaging.Agent.Store (Connection' (DuplexConnection), SomeConn' (SomeConn), StoredRcvQueue (RcvQueue, dbQueueId))
import Simplex.Messaging.Agent.Store.AgentStore (getConn)
import Simplex.Messaging.Agent.Store.Common (withTransaction)
import Simplex.Messaging.Agent.Store.Entity (DBEntityId' (..))
import Simplex.Messaging.Client (data NRMInteractive, ProtocolClientConfig (defaultTransport), defaultNetworkConfig, defaultSMPClientConfig)
import qualified Simplex.Messaging.Crypto as C
import Simplex.Messaging.Crypto.Ratchet (InitialKeys (..), PQEncryption (..), PQSupport (..), data PQEncOff, data PQEncOn, data PQSupportOff, data PQSupportOn)
import qualified Simplex.Messaging.Crypto.Ratchet as CR
import Simplex.Messaging.Encoding
import Simplex.Messaging.Encoding.Builder (base64Url, bytes)
import Simplex.Messaging.Encoding.String (strDecode, strEncode)
import Simplex.Messaging.Parsers (parseAll)
import qualified Simplex.Messaging.Protocol as SMP
import Simplex.Messaging.Server.Env.STM (AStoreType (..), ServerConfig (msgQueueQuota), defaultMsgQueueQuota)
import Simplex.Messaging.Server.MsgStore.Types (SMSType (..), SQSType (..))
import Simplex.Messaging.Transport (SMPVersion, SessionId, THandleParams (..), TLS, Transport (..), TransportConfig (..), TransportPeer (..), currentClientSMPRelayVersion, defaultSupportedParams, smpBlockSize, supportedServerSMPRelayVRange)
import Simplex.Messaging.Version (maxVersion)
import System.Directory (createDirectoryIfMissing)
import System.Environment (getEnvironment, getExecutablePath, lookupEnv)
import System.IO
import System.IO.Unsafe (unsafePerformIO)
import System.Mem (getAllocationCounter, performMajorGC, performMinorGC)
import System.Process (CreateProcess (..), StdStream (..), createProcess, proc)
import System.Timeout (timeout)
import Util (HasTestEnv, TestEnv (..), testDir, testPath)

foreign import ccall unsafe "pinned_alloc_census" c_census :: Ptr Word64 -> IO Int

censusBuffer :: Ptr Word64
censusBuffer = unsafePerformIO $ mallocBytes (8 * 64)
{-# NOINLINE censusBuffer #-}

censusNames :: [J.Key]
censusNames =
  [ "gcs",
    "small_blocks",
    "small_filled",
    "small_arrays",
    "small_payload",
    "small_unparsed",
    "large_pinned",
    "large_pinned_filled",
    "large_pinned_blocks",
    "large_arr_words",
    "large_arr_words_filled",
    "large_arr_words_blocks",
    "large_other",
    "large_other_filled",
    "large_other_blocks",
    "allocated_bytes",
    "duplicates"
  ]

census :: IO [Integer]
census = do
  n <- c_census censusBuffer
  mapM (fmap toInteger . peekElemOff censusBuffer) [0 .. n - 1]

censusDelta :: [Integer] -> [Integer] -> J.Value
censusDelta c0 c1 = J.object $ zipWith (.=) censusNames $ zipWith (-) c1 c0

perUnit :: Int -> [Integer] -> [Integer] -> J.Value
perUnit n c0 c1 = J.object $ zipWith (\k d -> k .= (fromIntegral d / fromIntegral n :: Double)) censusNames $ zipWith (-) c1 c0

encodersCensusRole :: String -> IO ()
encodersCensusRole = \case
  "micro" -> withRoleEnv 910 runMicro
  "base64" -> withRoleEnv 914 runBase64
  "server" -> withRoleEnv 911 runServer
  "peer" -> withRoleEnv 912 runPeer
  _ -> withRoleEnv 913 runMeasured

withRoleEnv :: Int -> (HasTestEnv => IO ()) -> IO ()
withRoleEnv testNo action = do
  portBase <- maybe 15000 read <$> lookupEnv "CENSUS_PORT_BASE"
  let ?testEnv = TestEnv {testNo, portBase}
  createDirectoryIfMissing True testDir
  hSetBuffering stdout LineBuffering
  action

writeResult :: J.Value -> IO ()
writeResult v = do
  out <- fromMaybe "encoders-census.jsonl" <$> lookupEnv "CENSUS_OUT"
  label <- fromMaybe "" <$> lookupEnv "CENSUS_LABEL"
  LB.appendFile out $ J.encode (J.object ["label" .= label, "result" .= v]) <> "\n"

chatBody :: Int -> B.ByteString
chatBody size = B.take size $ B.concat $ replicate (size `div` B.length chunk + 1) chunk
  where
    chunk = "{\"v\":\"1-16\",\"msgId\":\"AAECAwQFBgcICQoL\",\"event\":\"x.msg.new\",\"params\":{\"content\":{\"type\":\"text\",\"text\":\"hello, this is a message\"}}}"

thParams :: SessionId -> THandleParams SMPVersion p
thParams sessionId =
  THandleParams
    { sessionId,
      blockSize = smpBlockSize,
      thVersion = currentClientSMPRelayVersion,
      thServerVRange = supportedServerSMPRelayVRange,
      thAuth = Nothing,
      implySessId = True,
      encryptBlock = Nothing,
      serviceAuth = True,
      serverInfo = Nothing
    }

runE :: Show e => ExceptT e IO a -> IO a
runE a = runExceptT a >>= either (error . show) pure

bsLen :: Either e B.ByteString -> Int
bsLen = either (const (-1)) B.length

micro :: [(J.Key, J.Value)] -> String -> Int -> IORef a -> (a -> IO Int) -> IO ()
micro attrs name k ref f = do
  _ <- readIORef ref >>= f
  performMajorGC
  a0 <- getAllocationCounter
  c0 <- census
  t0 <- getMonotonicTimeNSec
  total <- loop 0 0
  t1 <- getMonotonicTimeNSec
  c1 <- census
  a1 <- getAllocationCounter
  let v =
        J.object $
          [ "kind" .= ("micro" :: String),
            "name" .= name,
            "iterations" .= k,
            "result_bytes" .= (total `div` k),
            "alloc_bytes" .= (fromIntegral (a0 - a1) / fromIntegral k :: Double),
            "ns_per_iteration" .= (fromIntegral (t1 - t0) / fromIntegral k :: Double),
            "per_iteration" .= perUnit k c0 c1,
            "total" .= censusDelta c0 c1
          ]
            <> attrs
  writeResult v
  putStrLn $ "micro " <> name <> " " <> show attrs
  where
    loop :: Int -> Int -> IO Int
    loop !i !acc
      | i >= k = pure acc
      | otherwise = do
          n <- readIORef ref >>= f
          loop (i + 1) (acc + n)

data SendInputs = SendInputs
  { siBody :: B.ByteString,
    siAgentMsg :: AP.AgentMessage,
    siAMsg :: AP.AMessage,
    siAgentMsgB :: SizedBuilder,
    siAgentMsgStr :: B.ByteString,
    siBob :: CR.Ratchet 'C.X448,
    siMek :: CR.MsgEncryptKey 'C.X448,
    siEncAgentMsg :: SizedBuilder,
    siEnvelope :: SizedBuilder,
    siClientMsg :: SizedBuilder,
    siCbEnc :: B.ByteString,
    siClientEnvelope :: B.ByteString,
    siTForAuth :: B.ByteString,
    siTToSend :: SizedBuilder,
    siAuth :: C.CbAuthenticator,
    siBatch1 :: SizedBuilder
  }

data RcvInputs = RcvInputs
  { riBlock :: B.ByteString,
    riDecBlock :: B.ByteString,
    riEncRcvBody :: B.ByteString,
    riRcvBody :: B.ByteString,
    riCbEnc :: B.ByteString,
    riClientMsg :: B.ByteString,
    riEncAgentMsg :: B.ByteString,
    riAlice :: CR.Ratchet 'C.X448,
    riRatchetJSON :: B.ByteString,
    riAgentMsgStr :: B.ByteString,
    riAckBatch :: SizedBuilder
  }

runBase64 :: IO ()
runBase64 = do
  reps <- maybe 10 read <$> lookupEnv "CENSUS_REPS"
  forM_ [(32, 1000000), (1024, 50000), (16384, 4000)] $ \(size, k) -> do
    ref <- newIORef $ B.pack $ take size $ cycle ['\0' .. '\255']
    forM_ [1 .. reps :: Int] $ \rep -> do
      let attrs = ["size" .= size, "rep" .= rep]
      micro attrs "base64Url into the buffer" k ref $ \s -> evaluate (B.length (buildBytes (base64Url s)))
      micro attrs "U.encode copied into the buffer" k ref $ \s -> evaluate (B.length (buildBytes (bytes (U.encode s))))
      micro attrs "U.encode alone" k ref $ \s -> evaluate (B.length (U.encode s))

runMicro :: HasTestEnv => IO ()
runMicro = do
  k <- maybe 1000 read <$> lookupEnv "CENSUS_K"
  g <- C.newRandom
  (srvPub, _) <- atomically $ C.generateKeyPair @'C.X25519 g
  (_, sndPriv) <- atomically $ C.generateKeyPair @'C.X25519 g
  (_, rcvPriv) <- atomically $ C.generateKeyPair @'C.Ed25519 g
  (e2ePub, e2ePriv) <- atomically $ C.generateKeyPair @'C.X25519 g
  (srvDhPub, rcvDhPriv) <- atomically $ C.generateKeyPair @'C.X25519 g
  let e2eDh = C.dh' e2ePub e2ePriv
      rcvDh = C.dh' srvDhPub rcvDhPriv
  sessId <- atomically $ C.randomShortBytes 32 g
  sessSecret <- atomically $ C.randomBytes 32 g
  let (ck, _) = C.sbcInit sessId sessSecret
      ((sk, blockNonce), _) = C.sbcHkdf ck
      ps :: THandleParams SMPVersion 'TClient
      ps = thParams sessId
  sndId <- SMP.EntityId <$> atomically (C.randomShortBytes 24 g)
  rcvId <- SMP.EntityId <$> atomically (C.randomShortBytes 24 g)
  msgId <- atomically $ SMP.randomMsgId 24 g
  cmNonce <- atomically $ C.randomCbNonce g
  corrNonce@(C.CbNonce corrId) <- atomically $ C.randomCbNonce g
  ts <- getSystemTime
  forM_ [PQSupportOff, PQSupportOn] $ \pq -> do
    (alice, bob) <- case pq of
      PQSupportOn -> (\(a, b, _, _, _) -> (a, b)) <$> initRatchetsKEMAccepted @'C.X448
      PQSupportOff -> (\(a, b, _, _, _) -> (a, b)) <$> initRatchets @'C.X448
    let pqEnc = CR.pqSupportToEnc pq
        v = CR.currentE2EEncryptVersion
        paddedLen = AP.e2eEncAgentMsgLength pq
        pqName = if supportPQ pq then "on" else "off" :: String
    forM_ [150, 12000 :: Int] $ \size -> do
      let attrs = ["pq" .= pqName, "size" .= size]
          body = chatBody size
          aMsg = AP.A_MSG body
          agentMsg = AP.AgentMessage (AP.APrivHeader 1000 (C.sha256Hash "previous")) aMsg
          agentMsgB = smpEncode agentMsg
          agentMsgStr = buildBytes agentMsgB
      (mek1, bob1) <- runE $ CR.rcEncryptHeader bob (Just pqEnc) v
      enc1 <- runE $ CR.rcEncryptMsg mek1 paddedLen agentMsgB
      (dec1, alice1, _) <- runE $ CR.rcDecrypt g alice M.empty (buildBytes enc1)
      either (error . show) (\_ -> pure ()) dec1
      (mek2, bob2) <- runE $ CR.rcEncryptHeader bob1 (Just pqEnc) v
      enc2 <- runE $ CR.rcEncryptMsg mek2 paddedLen agentMsgB
      let envelope = smpEncode (AP.AgentMsgEnvelope (maxVersion AP.supportedSMPAgentVRange) (TailBuilder enc2))
          clientMsg = smpEncode (SMP.ClientMessage SMP.PHEmpty (TailBuilder envelope))
      cbEnc <- either (error . show) pure $ C.cbEncrypt e2eDh cmNonce clientMsg SMP.e2eEncMessageLength
      let clientEnvelope = buildBytes $ smpEncode (SMP.ClientMsgEnvelope (SMP.PubHeader SMP.currentSMPClientVersion Nothing) cmNonce cbEnc)
          SMP.TransmissionForAuth {SMP.tForAuth = tForAuth, SMP.tToSend = tToSend} = SMP.encodeTransmissionForAuth ps (SMP.CorrId corrId, sndId, SMP.Cmd SMP.SSender (SMP.SEND SMP.noMsgFlags clientEnvelope))
          auth = C.cbAuthenticate srvPub sndPriv corrNonce tForAuth
          batch1 = SMP.tEncodeBatch1 True (Just (SMP.TAAuthenticator auth, Nothing), tToSend)
      si <-
        newIORef
          =<< evaluate
            SendInputs
              { siBody = body,
                siAgentMsg = agentMsg,
                siAMsg = aMsg,
                siAgentMsgB = agentMsgB,
                siAgentMsgStr = agentMsgStr,
                siBob = bob2,
                siMek = mek2,
                siEncAgentMsg = enc2,
                siEnvelope = envelope,
                siClientMsg = clientMsg,
                siCbEnc = cbEnc,
                siClientEnvelope = clientEnvelope,
                siTForAuth = tForAuth,
                siTToSend = tToSend,
                siAuth = auth,
                siBatch1 = batch1
              }
      let rcvMsgBody = SMP.encodeRcvMsgBody (SMP.RcvMsgBody ts SMP.noMsgFlags (C.unsafeMaxLenBS clientEnvelope))
          encRcvBody = C.cbEncryptMaxLenBS rcvDh msgId rcvMsgBody
          srvT = SMP.encodeTransmission ps (SMP.NoCorrId, rcvId, SMP.MSG (SMP.RcvMessage msgId (SMP.EncRcvMsgBody encRcvBody)))
          srvBatch = SMP.tEncodeBatch1 True (Nothing, srvT)
      block <- either (error . show) pure $ C.sbEncrypt sk blockNonce srvBatch (smpBlockSize - 16)
      decBlock <- either (error . show) pure $ C.sbDecrypt sk blockNonce block
      let ackT = SMP.encodeTransmissionForAuth ps (SMP.CorrId corrId, rcvId, SMP.Cmd SMP.SRecipient (SMP.ACK msgId))
          ackBatch = SMP.tEncodeBatch1 True (Just (SMP.TASignature (C.ASignature C.SEd25519 (C.sign' rcvPriv (SMP.tForAuth ackT))), Nothing), SMP.tToSend ackT)
      ri <-
        newIORef
          =<< evaluate
            RcvInputs
              { riBlock = block,
                riDecBlock = decBlock,
                riEncRcvBody = encRcvBody,
                riRcvBody = clientEnvelope,
                riCbEnc = cbEnc,
                riClientMsg = buildBytes clientMsg,
                riEncAgentMsg = buildBytes enc2,
                riAlice = alice1,
                riRatchetJSON = LB.toStrict (J.encode alice1),
                riAgentMsgStr = agentMsgStr,
                riAckBatch = ackBatch
              }
      forM_ [B.length body, B.length agentMsgStr, builderLength enc2, builderLength envelope, builderLength clientMsg, B.length cbEnc, B.length clientEnvelope, B.length tForAuth, builderLength tToSend, builderLength batch1, B.length block, B.length decBlock, B.length encRcvBody, builderLength ackBatch] $ \n -> void (evaluate n)
      let m :: forall b. String -> Int -> IORef b -> (b -> IO Int) -> IO ()
          m = micro attrs
      m "S01 smpEncode AgentMessage (encodeAgentMsgStr)" k si $ \SendInputs {siAgentMsg} -> evaluate (B.length (buildBytes (smpEncode siAgentMsg)))
      m "S02 smpEncode AMessage (snd_message_bodies.agent_msg)" k si $ \SendInputs {siAMsg} -> evaluate (B.length (buildBytes (smpEncode siAMsg)))
      m "S03 sha256Hash AgentMessage (internal_hash)" k si $ \SendInputs {siAgentMsgStr} -> evaluate (B.length (C.sha256Hash siAgentMsgStr))
      m "S04 rcEncryptHeader" k si $ \SendInputs {siBob} -> runE (CR.rcEncryptHeader siBob (Just pqEnc) v) >>= \(mek, rc') -> evaluate (mek `seq` rc' `seq` B.length (CR.msgEncHeader mek))
      m "S05 Ratchet JSON (ratchets.ratchet_state)" k si $ \SendInputs {siBob} -> evaluate (B.length (LB.toStrict (J.encode siBob)))
      m "S06 smpEncode MsgEncryptKey (snd_messages.msg_encrypt_key)" k si $ \SendInputs {siMek} -> evaluate (B.length (buildBytes (smpEncode siMek)))
      m "S07 pad AgentMessage (inside encryptAEAD)" k si $ \SendInputs {siAgentMsgB} -> evaluate (bsLen (C.pad siAgentMsgB paddedLen))
      m "S08 rcEncryptMsg" k si $ \SendInputs {siMek, siAgentMsgB} -> runE (CR.rcEncryptMsg siMek paddedLen siAgentMsgB) >>= evaluate . builderLength
      m "S09 smpEncode AgentMsgEnvelope" k si $ \SendInputs {siEncAgentMsg} -> evaluate (builderLength (smpEncode (AP.AgentMsgEnvelope (maxVersion AP.supportedSMPAgentVRange) (TailBuilder siEncAgentMsg))))
      m "S10 smpEncode ClientMessage" k si $ \SendInputs {siEnvelope} -> evaluate (builderLength (smpEncode (SMP.ClientMessage SMP.PHEmpty (TailBuilder siEnvelope))))
      m "S11 pad ClientMessage (inside cbEncrypt)" k si $ \SendInputs {siClientMsg} -> evaluate (bsLen (C.pad siClientMsg SMP.e2eEncMessageLength))
      m "S12 cbEncrypt ClientMessage (agentCbEncrypt)" k si $ \SendInputs {siClientMsg} -> evaluate (bsLen (C.cbEncrypt e2eDh cmNonce siClientMsg SMP.e2eEncMessageLength))
      m "S13 smpEncode ClientMsgEnvelope" k si $ \SendInputs {siCbEnc} -> evaluate (B.length (buildBytes (smpEncode (SMP.ClientMsgEnvelope (SMP.PubHeader SMP.currentSMPClientVersion Nothing) cmNonce siCbEnc))))
      m "S14 encodeTransmissionForAuth SEND" k si $ \SendInputs {siClientEnvelope} ->
        let SMP.TransmissionForAuth {SMP.tForAuth = a, SMP.tToSend = b} = SMP.encodeTransmissionForAuth ps (SMP.CorrId corrId, sndId, SMP.Cmd SMP.SSender (SMP.SEND SMP.noMsgFlags siClientEnvelope))
         in evaluate (B.length a + builderLength b)
      m "S15 cbAuthenticate SEND" k si $ \SendInputs {siTForAuth} -> evaluate (let C.CbAuthenticator a = C.cbAuthenticate srvPub sndPriv corrNonce siTForAuth in B.length a)
      m "S16 tEncodeBatch1 SEND" k si $ \SendInputs {siAuth, siTToSend} -> evaluate (builderLength (SMP.tEncodeBatch1 True (Just (SMP.TAAuthenticator siAuth, Nothing), siTToSend)))
      m "S17 pad block (inside sbEncrypt)" k si $ \SendInputs {siBatch1} -> evaluate (bsLen (C.pad siBatch1 (smpBlockSize - 16)))
      m "S18 sbEncrypt block (tPutBlock)" k si $ \SendInputs {siBatch1} -> evaluate (bsLen (C.sbEncrypt sk blockNonce siBatch1 (smpBlockSize - 16)))
      m "R01 sbDecrypt block (tGetBlock)" k ri $ \RcvInputs {riBlock} -> evaluate (bsLen (C.sbDecrypt sk blockNonce riBlock))
      m "R02 tParse and tDecodeClient MSG" k ri $ \RcvInputs {riDecBlock} -> evaluate $ case SMP.tParse ps riDecBlock of
        r :| _ -> case SMP.tDecodeClient @SMPVersion @SMP.ErrorType @SMP.BrokerMsg ps r of
          (_, _, Right (SMP.MSG (SMP.RcvMessage _ (SMP.EncRcvMsgBody b)))) -> B.length b
          _ -> -1
      m "R03 cbDecrypt and parse server-encrypted body (decryptSMPMessage)" k ri $ \RcvInputs {riEncRcvBody} -> evaluate $ case parseAll SMP.clientRcvMsgBodyP =<< either (Left . show) Right (C.cbDecrypt rcvDh msgId riEncRcvBody) of
        Right (SMP.ClientRcvMsgBody _ _ b) -> B.length b
        _ -> -1
      m "R04 smpDecode ClientMsgEnvelope" k ri $ \RcvInputs {riRcvBody} -> evaluate $ case smpDecode riRcvBody of
        Right (SMP.ClientMsgEnvelope _ _ b) -> B.length b
        Left _ -> -1
      m "R05 cbDecrypt ClientMessage (agentCbDecrypt)" k ri $ \RcvInputs {riCbEnc} -> evaluate (bsLen (C.cbDecrypt e2eDh cmNonce riCbEnc))
      m "R06 smpDecode ClientMessage and AgentMsgEnvelope" k ri $ \RcvInputs {riClientMsg} -> evaluate $ case smpDecode riClientMsg of
        Right (SMP.ClientMessage _ (Tail b)) -> case smpDecode b of
          Right (AP.AgentMsgEnvelope _ (Tail e)) -> B.length e
          _ -> -1
        Left _ -> -1
      m "R07 sha256Hash encrypted message (encryptedMsgHash)" k ri $ \RcvInputs {riEncAgentMsg} -> evaluate (B.length (C.sha256Hash riEncAgentMsg))
      m "R08 Ratchet JSON decode (getRatchetForUpdate)" k ri $ \RcvInputs {riRatchetJSON} -> evaluate $ case J.eitherDecodeStrict' riRatchetJSON of
        Right (rc :: CR.Ratchet 'C.X448) -> rc `seq` B.length riRatchetJSON
        Left _ -> -1
      m "R09 rcDecrypt" k ri $ \RcvInputs {riAlice, riEncAgentMsg} -> runE (CR.rcDecrypt g riAlice M.empty riEncAgentMsg) >>= \(r, rc', d) -> evaluate (rc' `seq` d `seq` bsLen r)
      m "R10 Ratchet JSON encode (updateRatchet)" k ri $ \RcvInputs {riAlice} -> evaluate (B.length (LB.toStrict (J.encode riAlice)))
      m "R11 smpDecode AgentMessage" k ri $ \RcvInputs {riAgentMsgStr} -> evaluate $ case smpDecode riAgentMsgStr of
        Right (AP.AgentMessage _ (AP.A_MSG b)) -> B.length b
        _ -> -1
      m "R12 sha256Hash AgentMessage (internal_hash)" k ri $ \RcvInputs {riAgentMsgStr} -> evaluate (B.length (C.sha256Hash riAgentMsgStr))
      m "R13 encodeTransmissionForAuth, sign and tEncodeBatch1 ACK" k ri $ \_ ->
        let SMP.TransmissionForAuth {SMP.tForAuth = a, SMP.tToSend = b} = SMP.encodeTransmissionForAuth ps (SMP.CorrId corrId, rcvId, SMP.Cmd SMP.SRecipient (SMP.ACK msgId))
            sig = C.sign' rcvPriv a
         in evaluate (builderLength (SMP.tEncodeBatch1 True (Just (SMP.TASignature (C.ASignature C.SEd25519 sig), Nothing), b)))
      m "S19 sbEncrypt ACK block (tPutBlock)" k ri $ \RcvInputs {riAckBatch} -> evaluate (bsLen (C.sbEncrypt sk blockNonce riAckBatch (smpBlockSize - 16)))
  runTlsMicro k

runTlsMicro :: Int -> IO ()
runTlsMicro k = do
  (cs, ss) <- S.socketPair S.AF_UNIX S.Stream S.defaultProtocol
  captured <- newIORef Nothing
  cred <- either error id <$> T.credentialLoadX509 "tests/fixtures/server.crt" "tests/fixtures/server.key"
  let serverBackend =
        T.Backend
          { T.backendFlush = pure (),
            T.backendClose = S.close ss,
            T.backendSend = \b -> readIORef captured >>= maybe (SB.sendAll ss b) (writeIORef captured . Just . (b :)),
            T.backendRecv = recvExactly ss
          }
      serverParams = T.defaultParamsServer {T.serverShared = T.defaultShared {T.sharedCredentials = T.Credentials [cred]}, T.serverSupported = defaultSupportedParams}
      clientParams = (T.defaultParamsClient "localhost" "") {T.clientHooks = T.defaultClientHooks {T.onServerCertificate = \_ _ _ _ -> pure []}, T.clientSupported = defaultSupportedParams}
  sctx <- T.contextNew serverBackend serverParams
  cctx <- T.contextNew cs clientParams
  serverDone <- newEmptyMVar
  _ <- forkIO $ T.handshake sctx >> putMVar serverDone ()
  T.handshake cctx
  takeMVar serverDone
  tls <- getTransportConnection TransportConfig {logTLSErrors = True, transportTimeout = Nothing} False (X.CertificateChain []) cctx :: IO (TLS 'TClient)
  let block = B.replicate smpBlockSize '#'
      attrs = ["pq" .= ("any" :: String), "size" .= smpBlockSize]
  ref <- newIORef =<< evaluate block
  drainBuf <- mallocBytes 65536 :: IO (Ptr Word8)
  drain <- forkIO . forever $ S.recvBuf ss drainBuf 65536
  micro attrs "T01 TLS send of a block (cPut)" k ref $ \b -> cPut tls b >> pure (B.length b)
  killThread drain
  writeIORef captured (Just [])
  replicateM_ (k + 1) $ T.sendData sctx (LB.fromStrict block)
  records <- maybe [] reverse <$> readIORef captured
  writeIORef captured Nothing
  _ <- forkIO $ mapM_ (SB.sendAll ss) records
  micro attrs "T02 TLS receive of a block (cGet)" k ref $ \_ -> B.length <$> cGet tls smpBlockSize

recvExactly :: S.Socket -> Int -> IO B.ByteString
recvExactly sock = fmap B.concat . go
  where
    go 0 = pure []
    go n = SB.recv sock n >>= \s -> if B.null s then pure [] else (s :) <$> go (n - B.length s)

scenarioCfg :: HasTestEnv => AgentConfig
scenarioCfg = agentCfg {tbqSize = 1024, smpCfg = defaultSMPClientConfig {defaultTransport = (testPort, transport @TLS)}}

scenarioServers :: HasTestEnv => InitialAgentServers
scenarioServers = initAgentServers {netCfg = defaultNetworkConfig}

data Counters = Counters
  { cons :: TVar Int,
    msgs :: TVar Int,
    rcvds :: TVar Int,
    sents :: TVar Int
  }

newCounters :: IO Counters
newCounters = Counters <$> newTVarIO 0 <*> newTVarIO 0 <*> newTVarIO 0 <*> newTVarIO 0

incr :: TVar Int -> IO ()
incr v = atomically $ modifyTVar' v (+ 1)

waitCount :: String -> TVar Int -> Int -> IO ()
waitCount what v n =
  timeout 180000000 (atomically $ readTVar v >>= \x -> unless (x >= n) retry) >>= \case
    Just () -> pure ()
    Nothing -> readTVarIO v >>= \x -> hPutStrLn stderr ("timeout: " <> what <> " " <> show x <> " of " <> show n)

logLeft :: Show e => String -> Either e a -> IO ()
logLeft what = either (hPutStrLn stderr . ((what <> ": ") <>) . show) (const $ pure ())

processEvents :: String -> AgentClient -> Counters -> TVar (Maybe B.ByteString) -> IO ()
processEvents name c Counters {cons, msgs, rcvds, sents} rcptV =
  forever $
    atomically (readTBQueue (subQ c)) >>= \case
      (_, connId, AP.AEvt AP.SAEConn ev) -> case ev of
        AP.CONF confId _ _ _ -> void . forkIO $ runExceptT (A.allowConnectionAsync c "" connId confId (B.pack name)) >>= logLeft "allow"
        AP.CON _ -> incr cons
        AP.MSG AP.MsgMeta {AP.recipient = (msgId, _)} _ _ -> do
          rcpt <- readTVarIO rcptV
          runExceptT (A.ackMessageAsync c "" connId msgId rcpt) >>= logLeft "ack"
          incr msgs
        AP.RCVD AP.MsgMeta {AP.recipient = (msgId, _)} _ -> do
          runExceptT (A.ackMessageAsync c "" connId msgId Nothing) >>= logLeft "ack receipt"
          incr rcvds
        AP.SENT {} -> incr sents
        AP.ERR e -> hPutStrLn stderr (name <> " ERR " <> show e)
        _ -> pure ()
      _ -> pure ()

runServer :: HasTestEnv => IO ()
runServer =
  withSmpServerConfigOn (transport @TLS) (updateCfg (cfgMS (ASType SQSMemory SMSMemory)) $ \sc -> sc {msgQueueQuota = defaultMsgQueueQuota}) testPort $ \_ -> do
    putStrLn "ready"
    void $ evaluate . length =<< getContents

sendBodies :: AgentClient -> Counters -> AP.ConnId -> PQEncryption -> Int -> Int -> IO ()
sendBodies c Counters {sents} connId pq n size = do
  s0 <- readTVarIO sents
  replicateM_ n $ runExceptT (A.sendMessage c connId pq SMP.noMsgFlags (chatBody size)) >>= logLeft "send"
  waitCount "SENT" sents (s0 + n)

runPeer :: HasTestEnv => IO ()
runPeer = do
  b <- getSMPAgentClient' 2 scenarioCfg scenarioServers (testPath "agent-peer.db")
  cs@Counters {cons, msgs, rcvds} <- newCounters
  rcptV <- newTVarIO Nothing
  _ <- forkIO $ processEvents "peer" b cs rcptV
  conns <- newIORef ([] :: [(AP.ConnId, PQEncryption)])
  putStrLn "ready"
  let loop = do
        eof <- isEOF
        unless eof $ do
          line <- B.getLine
          case B.words line of
            ["join", pqStr, uri] -> do
              let pq = if pqStr == "on" then PQSupportOn else PQSupportOff
              case strDecode @(AP.ConnectionRequestUri 'AP.CMInvitation) uri of
                Left e -> hPutStrLn stderr ("peer: link " <> e)
                Right cReq ->
                  runExceptT
                    ( do
                        (connId, _) <- A.prepareConnectionToJoin b 1 True cReq pq
                        _ <- A.joinConnection b NRMInteractive 1 connId True cReq "peer" pq SMP.SMSubscribe
                        pure connId
                    )
                    >>= \case
                      Left e -> hPutStrLn stderr ("peer: join " <> show e)
                      Right connId -> modifyIORef' conns (<> [(connId, CR.pqSupportToEnc pq)])
              putStrLn "ok"
            ["wait-con", k] -> waitCount "peer CON" cons (readInt k) >> putStrLn "ok"
            ["wait-msg", k] -> waitCount "peer MSG" msgs (readInt k) >> putStrLn "ok"
            ["wait-rcvd", k] -> waitCount "peer RCVD" rcvds (readInt k) >> putStrLn "ok"
            ["send", i, n, size] -> do
              (connId, pq) <- (!! readInt i) <$> readIORef conns
              sendBodies b cs connId pq (readInt n) (readInt size)
              putStrLn "ok"
            ["quit"] -> pure ()
            _ -> hPutStrLn stderr ("peer: " <> B.unpack line)
          unless (line == "quit") loop
  loop
  A.disposeAgentClient b
  where
    readInt = maybe 0 fst . B.readInt

data Peer = Peer {peerIn :: Handle, peerOut :: Handle, peerLock :: MVar ()}

spawnRole :: String -> IO Peer
spawnRole role = do
  exe <- getExecutablePath
  env <- filter ((/= "ENCODERS_CENSUS") . fst) <$> getEnvironment
  (Just hIn, Just hOut, _, _) <- createProcess (proc exe []) {env = Just (("ENCODERS_CENSUS", role) : env), std_in = CreatePipe, std_out = CreatePipe}
  hSetBuffering hIn LineBuffering
  ready <- hGetLine hOut
  unless (ready == "ready") $ error (role <> ": " <> ready)
  Peer hIn hOut <$> newMVar ()

peerSend :: Peer -> B.ByteString -> IO ()
peerSend Peer {peerIn, peerLock} line = withMVar peerLock $ \_ -> B.hPutStrLn peerIn line

peerCmd :: Peer -> B.ByteString -> IO ()
peerCmd p@Peer {peerOut} line = do
  peerSend p line
  r <- hGetLine peerOut
  unless (r == "ok") $ hPutStrLn stderr ("peer: " <> B.unpack line <> ": " <> r)

bshowInt :: Int -> B.ByteString
bshowInt = B.pack . show

data Expected = Expected {peerMsgs :: IORef Int, peerRcvds :: IORef Int}

runMeasured :: HasTestEnv => IO ()
runMeasured = do
  n <- maybe 100 read <$> lookupEnv "CENSUS_N"
  server <- spawnRole "server"
  peer <- spawnRole "peer"
  cs@Counters {cons, msgs} <- newCounters
  rcptV <- newTVarIO Nothing
  ex <- Expected <$> newIORef 0 <*> newIORef 0
  let dbA = testPath "agent-measured.db"
  c <- getSMPAgentClient' 1 scenarioCfg scenarioServers dbA
  t <- forkIO $ processEvents "measured" c cs rcptV
  let connect :: Int -> PQSupport -> IO AP.ConnId
      connect i pq = do
        k0 <- readTVarIO cons
        let ik = if supportPQ pq then IKUsePQ else IKLinkPQ PQSupportOff
        Right (connId, AP.CCLink cReq _) <- runExceptT $ A.createConnection c NRMInteractive 1 True True AP.SCMInvitation Nothing Nothing ik False SMP.SMSubscribe
        peerCmd peer ("join " <> (if supportPQ pq then "on" else "off") <> " " <> buildBytes (strEncode cReq))
        waitCount "measured CON" cons (k0 + 1)
        peerCmd peer ("wait-con " <> bshowInt (i + 1))
        pure connId
  connOff <- connect 0 PQSupportOff
  connOn <- connect 1 PQSupportOn
  let conns = [("off", connOff, 0 :: Int, PQEncOff), ("on", connOn, 1, PQEncOn)]
      sendToPeer connId pq k size = do
        sendBodies c cs connId pq k size
        e <- atomicModifyIORef' (peerMsgs ex) (\x -> (x + k, x + k))
        peerCmd peer ("wait-msg " <> bshowInt e)
      receiveFromPeer i k size rcpt = do
        atomically $ writeTVar rcptV rcpt
        m0 <- readTVarIO msgs
        peerCmd peer ("send " <> bshowInt i <> " " <> bshowInt k <> " " <> bshowInt size)
        waitCount "measured MSG" msgs (m0 + k)
        forM_ rcpt $ \_ -> do
          e <- atomicModifyIORef' (peerRcvds ex) (\x -> (x + k, x + k))
          peerCmd peer ("wait-rcvd " <> bshowInt e)
        atomically $ writeTVar rcptV Nothing
      window :: String -> String -> Int -> Int -> IO () -> IO ()
      window name pqName size k action = do
        performMajorGC
        s0 <- getRTSStats
        c0 <- census
        t0 <- getCurrentTime
        action
        c1 <- census
        t1 <- getCurrentTime
        performMinorGC
        s1 <- getRTSStats
        writeResult $
          J.object
            [ "kind" .= ("window" :: String),
              "name" .= name,
              "pq" .= pqName,
              "size" .= size,
              "messages" .= k,
              "seconds" .= (realToFrac (diffUTCTime t1 t0) :: Double),
              "gcs_in_window" .= (gcs s1 - gcs s0),
              "allocated_bytes_per_message" .= (fromIntegral (allocated_bytes s1 - allocated_bytes s0) / fromIntegral k :: Double),
              "cpu_ns_per_message" .= (fromIntegral (cpu_ns s1 - cpu_ns s0) / fromIntegral k :: Double),
              "mutator_cpu_ns_per_message" .= (fromIntegral (mutator_cpu_ns s1 - mutator_cpu_ns s0) / fromIntegral k :: Double),
              "max_live_bytes" .= max_live_bytes s1,
              "max_mem_in_use_bytes" .= max_mem_in_use_bytes s1,
              "per_message" .= perUnit k c0 c1,
              "total" .= censusDelta c0 c1
            ]
        putStrLn $ "window " <> name <> " pq=" <> pqName <> " size=" <> show size
  forM_ conns $ \(_, connId, i, pq) -> do
    sendToPeer connId pq 5 150
    receiveFromPeer i 5 150 Nothing
    receiveFromPeer i 5 150 (Just "")
  forM_ conns $ \(pqName, connId, i, pq) -> forM_ [150, 12000] $ \size -> do
    window "send" pqName size n $ sendBodies c cs connId pq n size
    e <- atomicModifyIORef' (peerMsgs ex) (\x -> (x + n, x + n))
    peerCmd peer ("wait-msg " <> bshowInt e)
    window "receive" pqName size n $ receiveFromPeer i n size Nothing
    window "receive with receipt" pqName size n $ receiveFromPeer i n size (Just "")
  killThread t
  A.disposeAgentClient c
  threadDelay 1000000
  c' <- getSMPAgentClient' 1 scenarioCfg scenarioServers dbA
  _ <- forkIO $ processEvents "measured" c' cs rcptV
  let getMessages connId k = do
        Right (SomeConn _ (DuplexConnection _ (RcvQueue {dbQueueId = DBEntityId qId} :| _) _)) <- withTransaction (store $ agentEnv c') (`getConn` connId)
        forM_ [1 .. k] $ \_ -> do
          m0 <- readTVarIO msgs
          r :| _ <- A.getConnectionMessages c' (AP.ConnMsgReq connId qId Nothing :| [])
          case r of
            Right (Just _) -> waitCount "measured GET MSG" msgs (m0 + 1)
            Right Nothing -> hPutStrLn stderr "GET: no message"
            Left e -> hPutStrLn stderr ("GET: " <> show e)
  forM_ conns $ \(pqName, connId, i, _) -> forM_ [150, 12000] $ \size -> do
    peerCmd peer ("send " <> bshowInt i <> " " <> bshowInt (n + 1) <> " " <> bshowInt size)
    getMessages connId 1
    window "receive by GET" pqName size n $ getMessages connId n
  readTVarIO (rcvds cs) >>= \r -> putStrLn ("receipts received: " <> show r)
  peerSend peer "quit"
  hClose (peerIn server)
  A.disposeAgentClient c'
