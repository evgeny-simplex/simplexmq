# Unpinned IDs and server addresses in the agent: open questions

## Q1. Servers change through the shared types only

D1 moves the core's long-lived values. `EntityId` and `KeyHash` are one type each in the agent and in the SMP, XFTP and notification servers, so the servers' queue maps and stores change with them (U3).

Options:
- A. The servers change only through the shared types: their maps keyed by queue IDs hold unpinned IDs; nothing else of the servers changes.
- B. Also the values that only the servers hold, such as queue records and message stores: a server survey and plan first, then a larger change.
- C. The servers keep pinned IDs: two ID types, one for clients and one for servers, with a conversion wherever they meet.

Recommendation: A.

## Q2. Host names stay as they are

`THDomainName` holds a `String`: three words per character, about 360 bytes for a 15-character name in each copy of a server address. It is unpinned, so it does not fragment the heap, and D1 does not cover it.

Options:
- A. A separate change after the measurement of D3, with its own plan.
- B. In this change: host names as `ShortByteString`, converted to `String` at each connection.

Recommendation: A.
