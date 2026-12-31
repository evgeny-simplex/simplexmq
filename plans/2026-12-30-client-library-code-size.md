# Smaller code of the client library

The app cores grow toward the iOS size limit, which stops new features.

## Decisions

| Build | ghc-options of the library |
|---|---|
| with `client_library`: simplex-chat's app cores of Android, iOS, Windows, Linux and macOS, its CLI of the Docker image and its light support bot | `-O1 -funfolding-use-threshold=30 -funfolding-creation-threshold=250`, after the stanza's `-O2` |
| without `client_library`: the servers, simplex-chat's CLI and bots of its releases | `-O2`, unchanged |

## Acceptance

| Measured against master | Where |
|---|---|
| libsimplex.so of arm64 and armv7a | the Nix Android cores of simplex-chat's CI, pinned to this branch |
| the iOS core | the Nix iOS core of a build.yml dispatch |
| CPU and allocation per received and sent message, start, image resizing | the CLI with the same flags, A/B in one session on one box |

Measured before, x86-64, code reachable from the C API: 39.8 → 32.2 MB (−19%).

## Measured

A/B of simplex-chat master's code with and without the flags in both packages, x86-64, one box, interleaved, 3 rounds:

| Per message, 300 messages | master | flags |
|---|---|---|
| CPU, received | 15.0 ms | 15.0 ms |
| CPU, sent | 19.1 ms | 19.1 ms |
| allocation, received | 2.76 MB | 2.82 MB (+2.2%) |
| allocation, sent | 3.75 MB | 3.87 MB (+3.1%) |

Start with the chat list of 300 contacts and 60 groups: 85–89 ms on master, 84–88 ms with the flags.

| Image resizing (simplex-chat's C API) | master | flags |
|---|---|---|
| preview of 12,500 bytes from a 140 KB JPEG | 110.7 ms<br>6.5 MB allocated | 120.9 ms (+9%)<br>29.0 MB allocated |
| preview of 12,500 bytes from a PNG with alpha | 132.9 ms | 138.0 ms (+3.8%) |
| image of 255 KB, both files | 600 ms, 92 ms | 602 ms, 92 ms |
| peak live heap of the JPEG preview | 4.11 MB | 4.13 MB |

The owner's answer to the preview allocation: "this is very bad".
simplex-chat's src/Simplex/Chat/Image.hs keeps `-O2` and GHC's default thresholds in its `OPTIONS_GHC`, until the fit in C replaces its loops.

GHC command lines (`cabal build -v2`): with `client_library`, `-O2 -O1 -funfolding-use-threshold=30 -funfolding-creation-threshold=250`; without it, `-O2`.
