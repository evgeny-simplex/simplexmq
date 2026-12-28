# Limits of the report form

## Problem

`POST /report` accepts 5 reports a minute from one address and 30 from one network, each with up to 20 links, so one address can send 7,200 reports with 144,000 links a day. `Retry-After: 60` and "please try again in a minute" state the one-minute window.

## Decisions

- Limits of `POST /report`; a report with several links is counted once, and a form with an error is not counted, as before:

| window | per address | per network |
|---|---|---|
| 5 minutes | 1 | 5 |
| day | 3 | 10 |

- Address: IPv4 address or IPv6 /64; network: IPv4 /24 or IPv6 /48; both from the peer address of the connection, as before.
- The two windows are checked, then both counts are added, in one STM transaction: a refused report is counted in neither window.
- Windows are fixed and aligned to UTC: the 5 minutes from a multiple of 300 seconds, and the UTC day. The counts are in memory, at most 32768 keys per window, and start from zero at a restart.
- Over a limit: `429` with `Retry-After` set to the seconds to the end of the refusing window, the later of the two when both refuse, the text "Too many reports were sent from your network, please try again later.", the filled form and the operator's contacts.
- Links per report on `/report`: 5, in the form's `data-max-links` and in `reportRequest`; this replaces, for `/report`, the limit of 20 of D16 of plans/2026-12-25-operator-reports/2-decisions.md. The links field of Add links on `/admin` keeps 20, `maxAdminLinks`.
- `GET /report?link=` keeps its limits of 5 lookups a minute per address and 30 per network, `maxAddressLinkChecks` and `maxNetworkLinkChecks`.
- Login attempts are unchanged.

```mermaid
flowchart LR
  P[POST /report, valid form] --> C{address and network under the limits of both windows}
  C -- no --> T[429, Retry-After: seconds to the end of the refusing window]
  C -- yes --> A[both windows count the report] --> R[processReport]
```

## Threat model

- Users attacking providers: one address sends at most 3 reports with 15 links a day, and one network at most 10 reports with 50 links. The counts of each window are bounded by 32768 keys; a client that fills a window with the keys of many networks lowers the counts of others, so more reports are accepted, never fewer. Keys are SHA3-256 of a salt made at each start and the address or network.
- Providers attacking users: unchanged; the server keeps no new data about clients.
- Network observers: unchanged.

## Test

- `tests/ReportsTests.hs`, "should limit reports per address and network": the second report of an address within 5 minutes is refused with `Retry-After` of 1 to 300 seconds; the sixth address of a /24 and of a /48 is refused; a refused report is counted in neither window; the fourth report of an address in a day and the eleventh of a network are refused with `Retry-After` of 1 to 86400 seconds, also after the 5-minute window ends, and accepted after the day ends; `POST /report` over the limit returns `429` with `Retry-After`, the text, the filled form and the operator's contacts, and stores nothing; link lookups keep their limit; a window with 32768 keys stays within that size.
- "should serve report page": `data-max-links="5"`, 6 links refused, 5 links accepted. "should serve admin page and commands": `data-max-links="20"`.
- Tests that post several reports from one address reset the counts between posts.
- Reduced build with the tests of "Abuse reports".
