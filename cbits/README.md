# Streamlined NTRU Prime: sntrup761

The implementation of sntrup761 is the _exact_ copy from this [Internet draft](https://www.ietf.org/archive/id/draft-josefsson-ntruprime-streamlined-00.html).

## Implementations compiled for device timings

The app uses `sntrup761.c` above. The code of OpenSSH and of libntruprime is compiled into the library only to be timed beside it on devices and compared with it in tests (`sntrup761Times`, `bufferKeypair`, `bufferEnc` and `bufferDec` in [Bindings.hs](../src/Simplex/Messaging/Crypto/SNTRUP761/Bindings.hs)). Each is called with one buffer of randomness per operation, 6279 bytes for a key pair and 3044 bytes for an encapsulation, as in [simplex_sntrup761.c](./simplex_sntrup761.c) and [simplex_libntruprime.c](./simplex_libntruprime.c).

### OpenSSH

[sntrup761/sntrup761.c](./sntrup761/sntrup761.c) is `sntrup761.c` of OpenSSH, unmodified:

- source: https://github.com/openssh/openssh-portable/blob/1cc936b2fabffeac7fff14ca1070d7d7a317ab7b/sntrup761.c
- SHA-256: `61560b7d7f0a6749090ebe807321baab5bfe7d69a861ff28e65b1b459b6549b0`

It is compiled as part of `simplex_sntrup761.c`, with `sntrup761/includes.h` and `sntrup761/crypto_api.h` written for simplexmq.

```sh
curl -fsSL https://raw.githubusercontent.com/openssh/openssh-portable/1cc936b2fabffeac7fff14ca1070d7d7a317ab7b/sntrup761.c | cmp - cbits/sntrup761/sntrup761.c
```

### libntruprime

[libntruprime](./libntruprime) holds the files of libntruprime-20260717 that its portable sntrup761 code compiles, unmodified, at their paths in the tarball, with symbolic links replaced by their targets:

- source: https://libntruprime.cr.yp.to/libntruprime-20260717.tar.gz
- SHA-256 of the tarball: `768350cd57a9395d80545d2091ed27cd7ccf93c09b41671e4e50e053bcb0bff1`
- licence: public domain (`doc/license.md` of the tarball)

Implementations: `crypto_kem/sntrup761/factored`; `crypto_core` `inv3sntrup761/bits64`, `invsntrup761/portable`, `mult3sntrup761/compact`, `multsntrup761/compact`, `scale3sntrup761/ref`, `weightsntrup761/ref`, `wforcesntrup761/simpler`; `crypto_decode` and `crypto_encode` `761x1531` and `761x4591` (`int16`, `portable`), the others `ref`; `crypto_verify/1039/ref`; `crypto_sort/int32/portable4`, `crypto_sort/uint32/useint32`; `cryptoint` 20250414.

[simplex_libntruprime](./simplex_libntruprime) is written for simplexmq:

- one `.c` file for each compiled libntruprime `.c` file, which sets the names of its functions (`CRYPTO_NAMESPACE`) and includes it;
- the headers that the build of libntruprime generates from its `api` file, `crypto_<operation>.h` and `crypto_<operation>_<primitive>.h`, with names prefixed by `simplex_libntruprime_`;
- `randombytes.h`: randomness from the buffer of `simplex_libntruprime.c`;
- `crypto_hash_sha512.h`: SHA-512 by OpenSSL ([sha512.c](./sha512.c));
- `crypto_kem.h`: internal linkage of the KEM functions, which `simplex_libntruprime.c` calls after including `kem.c`.

The C code of the library is compiled with `-fwrapv`, which libntruprime requires.

```sh
curl -fsSLO https://libntruprime.cr.yp.to/libntruprime-20260717.tar.gz
echo "768350cd57a9395d80545d2091ed27cd7ccf93c09b41671e4e50e053bcb0bff1  libntruprime-20260717.tar.gz" | sha256sum -c
tar -xzf libntruprime-20260717.tar.gz
(cd cbits/libntruprime && find . -type f) | while read -r f; do cmp "libntruprime-20260717/$f" "cbits/libntruprime/$f"; done
```
