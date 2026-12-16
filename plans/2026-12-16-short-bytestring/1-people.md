# Unpinned IDs and server addresses in the agent: for people

## 1. Problem

On iOS, the notification service is stopped by the system when its memory passes 25 MB, and the notifications it was showing are lost.
IDs and server addresses kept in the agent's memory are pinned: the collector cannot move them, and each one keeps its 4 KB block, and the block its 1 MB megablock, from being freed.

## 2. User stories

- U1. An iOS user with the app in the background receives a notification for every message, also after many notifications in one run of the notification service.
- U2. A user with thousands of contacts and groups keeps the app running for days, and its memory does not grow with each message received.
- U3. An operator of SMP, XFTP and notification servers runs a server with millions of queues in less memory.

## 3. Product surface

Nothing changes in what users see or send: messages, links, databases and the apps' API keep their bytes.
The change is measured: block fragmentation, live data and memory in use of the core while it receives messages, before and after, with the RTS options of the notification service.

## 5. Principles and rules

- R1 (U1, U2, U3). The bytes of every encoding are unchanged: protocol messages, links, database fields and JSON.
- R2 (U1, U2, U3). Secret keys stay in the crypto library's types, which zero their bytes when they are freed.
- R3 (U1, U2). Values of 3,276 bytes or more, such as message bodies and transport blocks, stay as they are: the collector handles them alike either way.
- R4 (U1, U2, U3). The values kept in memory beyond one request or event are unpinned: connection IDs, queue IDs, file IDs of the agent, server key hashes and onion host names.
- R5 (U1, U2). A value is copied once where it enters: from the network, the database or a string; it is converted back only where a library requires pinned bytes, such as hashing, signing and encoding.
- R6 (U1). The same measurement runs on the base branch and on the change, and its results are in the pull request.

## 6. System design

Where values cross between the two representations:

```mermaid
flowchart LR
  net["network<br/>transport block"] -->|"parse: one copy"| mem
  db["database row"] -->|"read: one copy"| mem
  str["links, JSON, commands<br/>base64url"] -->|"decode: one copy"| mem
  mem["agent, chat and server memory<br/>unpinned IDs and addresses"]
  mem -->|"encode"| out["network, database,<br/>JSON, logs"]
  mem -->|"pinned copy per call"| crypto["hash, signature,<br/>TLS handshake"]
  keys["secret keys<br/>crypto library types"] --- mem
```

The agent's long-lived holders and the values each one keeps:

```mermaid
flowchart TB
  subgraph agent["agent memory, per connection"]
    subs["subscriptions<br/>connection ID, queue ID, server"]
    conns["subscribed connections<br/>connection ID"]
    locks["connection locks<br/>connection ID"]
    cmd["command workers<br/>connection ID, server"]
    dlv["delivery workers<br/>server, queue ID, send queue"]
    get["message fetch locks<br/>server, queue ID"]
  end
  srv["server address<br/>hosts, port, key hash"]
  subs --> srv
  cmd --> srv
  dlv --> srv
  get --> srv
```

## 7. Core types

```haskell
newtype EntityId = EntityId {unEntityId :: ShortByteString}

type ConnId = ShortByteString

type AEntityId = ShortByteString

type SndFileId = ShortByteString

type RcvFileId = ShortByteString

newtype KeyHash = KeyHash {unKeyHash :: ShortByteString}

data TransportHost
  = THIPv4 (Word8, Word8, Word8, Word8)
  | THIPv6 (Word32, Word32, Word32, Word32)
  | THOnionHost ShortByteString
  | THDomainName HostName

type TransportSession msg = (UserId, ProtoServer msg, Maybe ShortByteString)
```
