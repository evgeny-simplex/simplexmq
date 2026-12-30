# Connection reads of an acknowledgement

## Problem

Each received message is read with its connection (`getRcvConn`, src/Simplex/Messaging/Agent.hs:3407),
then acknowledged by the client with `ackMessageAsync`, which the agent runs as the `ACK` command (`ackMessage'`).
Both read the whole connection with its receive and send queues and their keys (`getConn`):

| Function | Line | Reads from the connection |
|---|---|---|
| `ackMessageAsync'` | Agent.hs:929 | the connection type |
| `ackMessage'` | :2631 | the constructor; for a duplex connection, its data and send queues, for a receipt (`sendRcpt`, :2651-2652) |

`ackMessage'` reads the receive queue of the message by `setMsgUserAck`, not from the connection.

## Change

Both read the connection with `getConnWithSndQueues` (Store/AgentStore.hs:2633-2638), as `sendMessagesB_` does:
the connection data, the send queues, and whether a receive queue exists, which keeps the connection type and its errors.

```mermaid
sequenceDiagram
  participant C as client
  participant A as agent
  participant D as database
  A->>D: getRcvConn: connection and its queues
  A-->>C: MSG
  C->>A: ackMessageAsync
  A->>D: before: getConn, all queues with keys<br>after: connection data, send queues, a receive queue exists
  A->>D: ACK command stored
  A->>D: ackMessage': the same read, then setMsgUserAck
  A->>A: ACK sent to the server, receipt queued
```

## Effects

- The connection types, the errors and the receipts are the same.
- `sendRcpt` takes `Connection' 'CDuplex () SndQueue`, so any use of a receive queue there is a compile error.

## Open pull requests

- #2095 (keep receiving while a server is slow) replaces `ackMessage'` with `prepareStep` and `commitStep`,
  and enqueues the receipt through `getDuplexConn`, which calls `getConn`.
  If #2095 merges after this change, its resolution keeps the lighter read for the receipt,
  with a variant of `getDuplexConn` or the `()` type, or the saving is lost without a failing test.
- #2079 and #2028, earlier versions of that work, change `ackMessage'` too.

## Tests

- The agent's functional tests, which acknowledge messages with and without receipts
  (`/SMP client agent, server memory message store/Functional API/`).
- `testGetConnWithSndQueues` (tests/AgentTests/SQLiteTests.hs), which checks the connection types of this read.
- A/B of allocation against master in the simplex-chat CLI, with the method of the costs page.

## Results

- Reduced build 52846559394: the store tests and the functional tests passed,
  433 examples, and 311 with the PostgreSQL agent store.
- A/B on an x86-64 builder, simplex-chat master 55fd5cdf9d with simplexmq master 94a855e01 and with this change,
  a group of 20 with delivery receipts and a direct pair, allocation per message from `+RTS -s`:

  | Unit | Master | Change |
  |---|---|---|
  | group message sent to 19 members, with its 19 receipts | 54.1 MiB | −1.56 MiB (−3.0%), 84 KiB per receipt |
  | group message received, with the receipt sent | 2.61 MiB | −84 KiB (−3.2%) |
  | direct message sent, with its receipt | 3.59 MiB | −80 KiB (−2.2%) |
  | direct message received, with the receipt sent | 2.65 MiB | −118 KiB (−4.5%) |
