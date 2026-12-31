# Receive queue of a pending message

## Problem

For each message that the delivery worker sends, `getPendingQueueMsg` reads the connection's receive queues
with their keys and returns the first one with the message (src/Simplex/Messaging/Agent/Store/AgentStore.hs:1125-1128).
The worker reads it for three message types only (`runSmpQueueMsgDelivery`, src/Simplex/Messaging/Agent.hs):

| Message type | Use of the receive queue |
|---|---|
| `HELLO` | `AUTH` error: `NOT_AVAILABLE` with a receive queue, `NOT_ACCEPTED` without (:2465-2469);<br>sent: `CON` when the queue is active (:2510-2527) |
| `CONN_INFO`, `CONN_INFO_REPLY` | sent: confirmations removed when a receive queue exists (`setStatus`, :2583-2588) |

## Change

`getPendingQueueMsg` reads the receive queues only for `HELLO`, `CONN_INFO` and `CONN_INFO_REPLY`,
in the same transaction as before; for the other types it returns `Nothing` with the message.

```mermaid
sequenceDiagram
  participant W as delivery worker
  participant D as database
  W->>D: next pending message of the send queue
  alt HELLO, CONN_INFO, CONN_INFO_REPLY
    W->>D: receive queues of the connection, the first one returned
  else other types
    Note over W,D: before: receive queues read<br>after: no read
  end
  W->>W: message sent
```

## Effects

- The worker gets the same receive queue for the three types, and does not read it for the others.
- A message of another type is no longer marked failed when a receive queue row of its connection fails to load
  (`tryGetItem` marks the message failed on an error or exception of `getMsgData`, AgentStore.hs:1163-1167).

## Tests

- `testGetPendingQueueMsgRcvQueue` (tests/AgentTests/SQLiteTests.hs):
  a duplex connection with a pending `A_MSG` gets no receive queue;
  the same message with the types `HELLO`, `CONN_INFO` and `CONN_INFO_REPLY` gets the connection's receive queue.
- The agent's connection tests, which send `HELLO`, `CONN_INFO` and `CONN_INFO_REPLY` (`/SMP client agent/`).
- A/B of allocation against master in the simplex-chat CLI, with the method of the costs page.

## Results

- Reduced build 52851777775: the store tests and the functional tests passed, 311 examples with the PostgreSQL agent store.
- A/B on an x86-64 builder, simplex-chat master 55fd5cdf9d with simplexmq master 94a855e01 and with this change,
  a group of 20 with delivery receipts and a direct pair, allocation per message from `+RTS -s`:

  | Unit | Master | Change |
  |---|---|---|
  | group message sent to 19 members, with its 19 receipts | 52.8 MiB | −853 KiB (−1.6%) |
  | group message received, with the receipt sent | 2.55 MiB | −44 KiB (−1.7%) |
  | direct message sent, with its receipt | 3.51 MiB | −52 KiB (−1.4%) |
  | direct message received, with the receipt sent | 2.59 MiB | −61 KiB (−2.3%) |
