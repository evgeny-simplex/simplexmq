# Reads of stored and received keys

## Problem

The agent stores its keys and sends public keys in DER: X.509 SubjectPublicKeyInfo for public keys,
PKCS #8 for private keys (`encodePubKey`, `encodePrivKey`, src/Simplex/Messaging/Crypto.hs:635-636, :715-716).
Each read decodes the DER into an ASN.1 list with asn1-encoding and converts it with crypton-x509
(`decodePubKey`, `decodePrivKey`, `decodeASNKey`, :1614-1619, :1645-1646).
The database fields of keys (:805-819) and the `Encoding` and `StrEncoding` instances of keys use these functions,
so every row with keys and every received public key goes through them.
The costs page measured 13.8 KiB of allocation per private key.

## Change

`decodePubKey` and `decodePrivKey` first match the whole DER prefix that crypton-x509 writes for the four key types,
then pass the remaining bytes to the function that crypton-x509 calls for that type.
Any other input, and a key that this function rejects, is decoded by the ASN.1 path, as before.

| Key | DER prefix, hex | Key bytes | Function |
|---|---|---|---|
| Ed25519 public | `302a300506032b6570032100` | 32 | `Ed25519.publicKey` |
| Ed448 public | `3043300506032b6571033a00` | 57 | `Ed448.publicKey` |
| X25519 public | `302a300506032b656e032100` | 32 | `X25519.publicKey` |
| X448 public | `3042300506032b656f033900` | 56 | `X448.publicKey` |
| Ed25519 private | `302e020100300506032b657004220420` | 32 | `Ed25519.secretKey` |
| Ed448 private | `3047020100300506032b6571043b0439` | 57 | `Ed448.secretKey` |
| X25519 private | `302e020100300506032b656e04220420` | 32 | `X25519.secretKey` |
| X448 private | `3046020100300506032b656f043a0438` | 56 | `X448.secretKey` |

The prefixes are the DER of crypton-x509 1.11.0: `encodeInner` of `PubKey` (Data/X509/PublicKey.hs:399-406,
decoded at :240-255) and `newcurveToASN1` (Data/X509/PrivateKey.hs:780-790, decoded by `newcurveFromASN1`, :535-571).
These functions reject keys of other lengths, so an input with extra or missing bytes takes the ASN.1 path.

```mermaid
flowchart LR
  S["DER bytes"] --> P{"whole prefix of one of the 8 encodings"}
  P -->|yes| F["crypton key function on the rest"]
  F -->|passed| K["key"]
  F -->|failed| A
  P -->|no| A["ASN.1 decoding and crypton-x509, as before"]
  A --> K
  A --> E["error, as before"]
```

## Effects

- The stored format, the accepted inputs and the error texts are unchanged.
- Keys from the network are decoded in the same way.

## The encoding rule

contributing/CODE.md: "You MUST NOT add ad hoc encoding, parsing or decoding functions for these forms."
The fast path is inside `decodePubKey` and `decodePrivKey`, the decoders that the `Encoding`, `StrEncoding`,
`FromField` and `FromJSON` instances of keys already call, so the instances and their callers stay as they are.
It accepts the same inputs and returns the same keys and errors as the ASN.1 path, which the tests check,
so the form is decoded by one decoder with one accepted set, as before.

## Open pull requests

- #2039 (reject keys and certificates with invalid encoding), consolidated in #2102,
  changes `decodeASNKey`, which this change keeps as the fallback, so the two compose.
  Their tests add lines at the same place of tests/CoreTests/CryptoTests.hs, a textual conflict.
  With #2039 merged first, the tests of this change compare the fast path with the hardened ASN.1 path.

## Tests

- "X509 key decoding as ASN.1" (tests/CoreTests/CryptoTests.hs), for each key type:
  random keys, their encodings with a byte appended, cut at a random length, and with a random byte at a random position,
  give the same result as the ASN.1 path.
- "should decode changed prefixes, other encodings and typed keys as the ASN.1 decoder",
  with the outcome of each decoding compared with the ASN.1 path, exceptions included, for a key pair of each type:
  - each byte of the 12-byte and 16-byte prefixes set to each of its 256 values,
    the unused-bits count of the BIT STRING among them;
  - a BER long-form length byte (0x81) inserted at each position of the prefixes;
  - public encodings decoded as private keys and private encodings as public keys;
  - decoding to each typed key of the four algorithms and to the signature and DH key types;
  - the four malformed inputs of #2039's `testInvalidKeyEncoding`.
- "X509 key encoding": encoding and decoding, as before.
- A/B of allocation against master in the simplex-chat CLI, with the method of the costs page.

## Results

- Reduced build 52846340998: the encryption tests and the functional tests passed,
  375 examples, and 365 with the PostgreSQL agent store; "X509 key decoding as ASN.1" passed 100 cases per key type.
- A/B on an x86-64 builder, simplex-chat master 55fd5cdf9d with simplexmq master 94a855e01 and with this change,
  a group of 20 with delivery receipts and a direct pair, allocation per message from `+RTS -s`:

  | Unit | Master | Change |
  |---|---|---|
  | group message sent to 19 members, with its 19 receipts | 52.8 MiB | −7.45 MiB (−14.1%) |
  | group message received, with the receipt sent | 2.55 MiB | −354 KiB (−13.6%) |
  | direct message sent, with its receipt | 3.51 MiB | −300 KiB (−8.4%) |
  | direct message received, with the receipt sent | 2.59 MiB | −356 KiB (−13.4%) |
