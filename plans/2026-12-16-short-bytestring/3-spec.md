# Unpinned IDs and server addresses in the agent: specification

References are to master ab2e289.

## 1. Types

Changed types:

| Type | Module | Before | After |
|---|---|---|---|
| `EntityId` (with `RecipientId`, `SenderId`, `NotifierId`, `LinkId`, `ServiceId`, `XFTPFileId`, `NtfEntityId`) | Transport.hs:537 | `newtype EntityId = EntityId {unEntityId :: ByteString}` | `newtype EntityId = EntityId {unEntityId :: ShortByteString}` |
| `KeyHash` | Crypto.hs:1011 | `newtype KeyHash = KeyHash {unKeyHash :: ByteString}` | `newtype KeyHash = KeyHash {unKeyHash :: ShortByteString}` |
| `TransportHost` | Transport/Client.hs:70–75 | `THOnionHost ByteString` | `THOnionHost ShortByteString` |
| `ConnId` | Agent/Protocol.hs:1395 | `type ConnId = ByteString` | `type ConnId = ShortByteString` |
| `AEntityId` | Agent/Protocol.hs:363 | `type AEntityId = ByteString` | `type AEntityId = ShortByteString` |
| `SndFileId`, `RcvFileId` | FileTransfer/Types.hs:53–55 | `ByteString` | `ShortByteString` |
| `TransportSession` | Client.hs:577 | `(UserId, ProtoServer msg, Maybe ByteString)` | `(UserId, ProtoServer msg, Maybe ShortByteString)` |

Unchanged, with the rule that keeps them:

| Values | Rule |
|---|---|
| keys in crypton types (`PrivateKey`, `PublicKey`, `DhSecret`), `SbKey`, `SbChainKey`, `Key`, `IV`, ratchet state | R2; the ratchet is read from the database per message |
| `MsgBody`, `EncRcvMsgBody`, `EncTransmission`, `Tail`, `Large`, transport blocks, file chunks | R3 |
| `CorrId`, `MsgId`, `SessionId`, `ConfirmationId`, `InvitationId`, `invLocks` keys | kept for one request, one event or one server session, or rare |
| `THDomainName HostName` | a `String`, unpinned: outside D1 (questions.md, Q2) |

New instances, each with its laws:

```haskell
-- Simplex.Messaging.Encoding
instance Encoding ShortByteString where
  smpEncode s = B.cons (lenEncode $ SB.length s) (SB.fromShort s)
  smpP = SB.toShort <$> (A.take =<< lenP)

-- Simplex.Messaging.Encoding.String
instance StrEncoding ShortByteString where
  strEncode = strEncode . SB.fromShort
  strDecode = fmap SB.toShort . U.decode
  strP = SB.toShort <$> base64urlP

-- Simplex.Messaging.Agent.Store.SQLite.DB, orphans
instance ToField ShortByteString where toField = toField . SB.fromShort
instance FromField ShortByteString where fromField f = SB.toShort <$> fromField f

-- Simplex.Messaging.Agent.Store.Postgres.DB, orphans
instance ToField ShortByteString where toField = toField . SB.fromShort
instance ToField (Binary ShortByteString) where toField (Binary s) = toField (Binary $ SB.fromShort s)
instance FromField ShortByteString where fromField f dat = SB.toShort <$> fromField f dat
```

Laws, for every `b :: ByteString` (R1):

- `smpEncode (SB.toShort b) == smpEncode b`, and `smpDecode (smpEncode s) == Right s` for `SB.length s <= 255`;
- `strEncode (SB.toShort b) == strEncode b`, and `strDecode (strEncode s) == Right s`;
- a value written with `toField` and read with `fromField` is equal to it, and the column holds the bytes that the `ByteString` instance writes.

`EntityId`: `Encoding` becomes `smpP = EntityId <$> smpP`, as `SB.toShort` copies the parsed bytes (replaces `B.copy`, Transport.hs:543); `StrEncoding` stays derived; `Show` keeps its text, as `Show ShortByteString` shows the same string as `Show ByteString`; `NoEntity` stays `EntityId ""` through `IsString ShortByteString`.

`KeyHash`: its `Encoding`, `StrEncoding`, JSON, `IsString`, `ToField` and `FromField` instances (Crypto.hs:1013–1033) keep their definitions; they resolve to the new `ShortByteString` instances.

`TransportHost`: `strEncode (THOnionHost h) = SB.fromShort h`; `strP` applies `SB.toShort` to the parsed onion name.

## 4. Protocol and API

- Protocol messages, links, JSON and database contents are unchanged (R1): every encoding goes through the instances above.
- The agent's functions take and return `ConnId`, `SndFileId` and `RcvFileId` as `ShortByteString`; simplex-chat adapts in its own pull request.

## 5. Database

No migration. Columns keep their types and bytes: `ToField` writes `SB.fromShort` of the value, as before.

## 6. Changes by module

Conversions at the boundaries (R5), by kind:

| Kind | Conversion | Sites |
|---|---|---|
| parse from the network | `SB.toShort` in `Encoding ShortByteString` | every `smpP` of the changed types |
| decode from base64url | `SB.toShort` in `StrEncoding ShortByteString` | links, commands, JSON, `KeyHash` in database rows |
| read from the database | `SB.toShort` in `FromField` | `EntityId`, `ConnId`, file IDs, `KeyHash` |
| random IDs | `SB.toShort` once at creation | `randomId` (AgentStore.hs:3178) for connections and files; `randomId` in Server.hs:2331–2332, FileTransfer/Server.hs:719, Notifications/Server.hs:944; `EntityId <$> randomBytes` in Server.hs:734, 1700 |
| IDs derived by hashing | `SB.toShort` of the digest | Agent.hs:1124, 1441; Crypto/ShortLink.hs:51 |
| hashing an ID | `SB.fromShort` before the call | `queueIdHash` (Protocol.hs:1606); Notifications/Server.hs:637 compiles unchanged with `Hashable ShortByteString` of hashable-1.5.1.0, and its push worker choice is in memory only |
| certificate fingerprints | `XV.Fingerprint (SB.fromShort kh)` | Transport.hs:804; Client.hs:1156; Transport/Client.hs:320; FileTransfer/Client.hs:186; Agent/Client.hs:649; Notifications/Server/Env.hs:139 |
| SOCKS onion address | `SB.fromShort h` | Transport/Client.hs:195 |
| short links | `SB.fromShort` of the link ID and key hash in `slEncode` | Agent/Protocol.hs:1736–1750 |
| key hashes from certificates | `SB.toShort fp` | Crypto.hs:1247; Transport/Credentials.hs:29; RemoteControl/Client.hs:205; server `Main` and `Env` modules (Server/Main.hs:365, 391; Server/Env/STM.hs:584; FileTransfer/Server/Main.hs:121, 222; FileTransfer/Server/Env.hs:213; Notifications/Server/Main.hs:87, 153; Notifications/Server/Env.hs:130) |
| empty checks | `SB.null` for `B.null` | Protocol.hs:1927–1958, 2145–2150; Notifications/Protocol.hs:251–260, 371–375; FileTransfer/Protocol.hs:366–370; Notifications/Protocol.hs:392; Agent.hs:2176, 2192 |
| logs | the log helpers take `ShortByteString` and encode it with `SB.fromShort` | Agent/Client.hs:1169, 1264, 1279, 1936, 1949, 2014, 2021, 2155; Agent.hs:1903 |
| server stores | `EntityId` field instances with `SB.fromShort` and `SB.toShort` | Server/QueueStore/Postgres.hs:684–686; Notifications/Server/Store/Postgres.hs:242; FileTransfer/Server/Store/Postgres.hs:336, 351–352; FileTransfer/Server/StoreLog.hs:106; Server.hs:2420 |
| transport sessions | the XFTP chunk digest as the session key: `SB.toShort` | Agent/Client.hs:1090, 2229 |

Modules whose code changes beyond the type of a binding: Encoding.hs, Encoding/String.hs, Transport.hs, Transport/Client.hs, Crypto.hs, Protocol.hs, Client.hs, Agent.hs, Agent/Client.hs, Agent/Protocol.hs, Agent/Store/AgentStore.hs, Agent/Store/SQLite/DB.hs, Agent/Store/Postgres/DB.hs, FileTransfer/Types.hs, FileTransfer/Agent.hs, and the server modules of the table. Other uses compile unchanged through the instances and `IsString`.

`BatchingTests` "tDecodeClient" and "tDecodeServer" (plans/2026-12-03-copy-response-ids.md) check that parsed IDs are outside the block; they check instead that each parsed ID is unpinned (`isByteArrayPinned#` of its array is false).

## 7. Tests

| Rule | Test |
|---|---|
| R1 | `/Core tests/Encoding tests/`: QuickCheck properties of the laws of §1 for `Encoding` and `StrEncoding` of `ShortByteString`, `EntityId`, `KeyHash` and `TransportHost` |
| R1 | a database test in `/Agent core tests/` (SQLite) and the same with `-fclient_postgres`: `ToField` and `FromField` of `ShortByteString` round-trip, and the stored bytes equal those of `ByteString` |
| R1 | the whole suite, reduced build with `/`, on the final commit: agent, server, XFTP, notification and short link tests read and write the same bytes |
| R4 | `/Core tests/Batching tests/`: IDs parsed from a block are unpinned |
| R2 | review: the diff changes no crypton key type |
| R6 | the memory harness (simplex-chat plan, Tests) on the base commit and on the final commit, results in the pull request |

## 8. Order of work

One pull request, in commits that each pass the reduced build with the tests named:

```mermaid
flowchart LR
  s1["1. instances and their laws<br/>Encoding tests"] --> s2["2. EntityId, KeyHash, onion host<br/>whole suite"]
  s2 --> s3["3. ConnId, agent entity and file IDs,<br/>session keys<br/>whole suite, PostgreSQL agent store"]
  s3 --> s4["4. simplex-chat on this commit<br/>chat suite, harness"]
```

1. The `ShortByteString` instances with their property and database tests.
2. `EntityId`, `KeyHash` and `THOnionHost`, with the batching tests changed.
3. `ConnId`, `AEntityId`, `SndFileId`, `RcvFileId` and `TransportSession`.
4. simplex-chat pinned to the commit of step 3 (its own plan), then the measurement of R6.
