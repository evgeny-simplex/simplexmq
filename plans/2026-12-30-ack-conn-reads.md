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

## Tests

- The agent's functional tests, which acknowledge messages with and without receipts
  (`/SMP client agent, server memory message store/Functional API/`).
- `testGetConnWithSndQueues` (tests/AgentTests/SQLiteTests.hs), which checks the connection types of this read.
- A/B of allocation against master in the simplex-chat CLI, with the method of the costs page.
