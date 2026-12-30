# Smaller code of the client library

The app cores grow toward the iOS size limit, which stops new features.

## Decisions

| Build | ghc-options of the library |
|---|---|
| with `client_library`: the Android, iOS and Windows cores | `-O1 -funfolding-use-threshold=30 -funfolding-creation-threshold=250`, after the stanza's `-O2` |
| without `client_library`: the servers, the CLI, the desktop cores of Linux and macOS | `-O2`, unchanged |

## Acceptance

| Measured against master | Where |
|---|---|
| libsimplex.so of arm64 and armv7a | the Nix Android cores of simplex-chat's CI, pinned to this branch |
| the iOS core | the Nix iOS core of a build.yml dispatch |
| CPU and allocation per received and sent message, start | the CLI with the same flags, A/B in one session on one box |

Measured before, x86-64, code reachable from the C API: 39.8 → 32.2 MB (−19%); CPU per received message and at start unchanged.
