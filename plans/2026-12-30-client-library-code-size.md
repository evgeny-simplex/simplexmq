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

simplex-chat's Nix Android cores of fork CI, pinned to this branch, against master's:

| libsimplex.so | master | flags, simplex-chat 8095d174cb | flags and Image.hs at `-O2`, simplex-chat 32b9a77d8a |
|---|---|---|---|
| arm64 | 78,626,304 bytes | 70,506,976 bytes (−10.3%) | 70,699,072 bytes (−10.1%) |
| armv7a | 84,068,048 bytes | 77,888,816 bytes (−7.4%) | 78,152,736 bytes (−7.0%) |

simplex-chat's Nix iOS core of fork CI, pinned to this branch, at simplex-chat 32b9a77d8a,
against master's of internal-release at 55fd5cdf9d, as archives before the app's linker removes unused code:

| Archive | master | flags and Image.hs at `-O2` | `__text` |
|---|---|---|---|
| all packages and C libraries, libHSsimplex-chat-…-ghc9.14.2.a | 361,045,408 bytes | 338,575,592 bytes (−6.2%) | 121,941,828 → 111,614,916 bytes (−8.5%) |
| simplex-chat, libHSsimplex-chat-….a | 99,629,728 bytes | 84,008,904 bytes (−15.7%) | 37,244,960 → 30,018,456 bytes (−19.4%) |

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
