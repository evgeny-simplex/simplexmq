# Unpinned IDs and server addresses in the agent: decisions

The user's decisions.

## Scope

### D1. Long-lived values move to ShortByteString
- Decision: the core's ByteString values that are kept in memory move to ShortByteString, so that the collector can move them and the heap does not fragment; the migration is made in any case.
- Date and place: 2026-12-16, conversation.
- Shapes: R4, R5

## Order

### D2. The CI build first, this change in parallel
- Decision: the CI build is the first priority; this change is the second and proceeds in parallel with it.
- Date and place: 2026-12-16, conversation.

### D3. The notification service is evaluated after the change
- Decision: the effect on the notification service's memory is measured after this change, and further changes are decided from that measurement.
- Date and place: 2026-12-16, conversation.
- Shapes: R6
