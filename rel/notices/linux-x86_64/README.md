# Third-party notices for agent-hub on Linux x86_64

[components.tsv](components.tsv) lists the files, sources and attributions for each
release directory. Multiple rows cover embedded components. The second column names
the license and notice files relative to this directory. Hex package hashes are in
`mix.lock` at the commit in `../BUILD`. [native.sha256](native.sha256) covers the
shipped ELF files after assembly and the compiled IANA time-zone dataset. The
[MIT license](../LICENSE) covers agent-hub itself.

## Runtime sources and modifications

The runtime comes from the amd64 image `hexpm/elixir` at digest
`sha256:efef0cb89cf8b1faae11ef48aecbd3b280aa71f85755dd68a5b880cff1892053`.
In the index, OTP means [Erlang/OTP 29.0.5](https://github.com/erlang/otp/tree/5cf5f9725452f4e1b6a4890e8ff0305d76924b98)
and Elixir means [Elixir 1.20.4](https://github.com/elixir-lang/elixir/tree/759443e724f55bf58e71c0603644e99058918d52).
A suffix after `:` names a source path.

We replace the image's `beam.smp` with the same OTP release's emulator compiled
with `--disable-sctp --disable-pgo` from [otp_src_29.0.5.tar.gz](https://github.com/erlang/otp/releases/download/OTP-29.0.5/otp_src_29.0.5.tar.gz)
(SHA-256 `86f6f40d4638852b0383235b02a70d8450184e441e83a06a108bf8e5bf1b2e04`).
The source is unchanged. No SCTP library ships or is loaded by the emulator.
The emulator targets `-march=x86-64 -mtune=generic`. Its GNU property note
reports `x86-64-baseline`.

We changed the SONAME of Debian's `libssl3` 3.0.20-1~deb12u2 libcrypto
(original SHA-256 `72db1b3de8b7dfbaba4c056135f408da555f9d5e137c82129478e07e769f8070`)
to `libhubcrypto.so.3` and changed OTP's `crypto.so` and `otp_test_engine.so` to
load that sibling via `$ORIGIN`. The Debian copyright file covers the full source
package. We use the Apache-2.0 license for OpenSSL, including sources that also
offer BSD terms. No libssl, legacy provider, Perl templates or build tools ship.
The shared CC0 text covers
SipHash and OTP rand's xoroshiro reference code.

`beam.smp` embeds zlib (notice from `zlib.h`, lines 1–29), AsmJit, PCRE2, Ryu and
Zstandard including xxHash. OTP adapts Austin Appleby's public-domain MurmurHash3.
Its Ryu code also adapts Microsoft STL's `xcharconv_ryu.h`; OTP's `to_chars.h`
notes uncertainty about the LLVM exception. Both Ryu license options and the STL
license and notice are included. The system loader, glibc, libstdc++, libgcc and
libtinfo are not bundled.

OTP public_key BSD-licensed ASN.1 inputs: Copyright (c) 2010, 2016, 2018, 2024 and
2025 IETF Trust and the persons identified as the document authors. All rights
reserved. Copyright Ericsson AB 2009-2025 (`PKCS-1`), 2012-2025 (`PKCS-10`),
2013-2025 (`ECPrivateKey`), 2026 (`X509-ML-KEM-2025`) and 2025 (remaining BSD
inputs). All Rights Reserved. See `otp/BSD-3-Clause.txt`. The DH groups in
`src/pubkey_moduli.hrl` carry Copyright Ericsson AB 2015-2025. All Rights Reserved.
See `otp/BSD-2-Clause.txt`.

RSA Security Inc. Public-Key Cryptography Standards (PKCS), `PKCS-3.asn1` and
`PKCS5v2-0.asn1`, carry Copyright (C) The Internet Society (2000). All Rights
Reserved. Copyright Ericsson AB 2010-2025 and 2011-2025, respectively. See the two
`otp/LicenseRef-RSA-*` permission texts.

The [Exqlite x86_64 NIF](https://github.com/elixir-sqlite/exqlite/releases/download/v0.43.0/exqlite-nif-2.17-x86_64-linux-gnu-0.43.0.tar.gz)
has compressed SHA-256 `a46134582c2d77b0c42bfdc2da6c96e813bf152c93d4e24e727b01e0a4da3a15`
from the locked package's `checksum.exs`. It embeds public-domain SQLite 3.54.1.
The [upstream Linux build](https://github.com/elixir-sqlite/exqlite/blob/v0.43.0/.github/workflows/linux-precompile.yml)
and [Makefile](https://github.com/elixir-sqlite/exqlite/blob/v0.43.0/Makefile) use
Ubuntu 22.04 GCC's default x86-64 target without `-march=native`. The NIF records
GCC 11.4.0 but has no minimum ISA note.
The FTS tokenizer uses Unicode 6.1 data, PCRE2 uses 16.0, and OTP stdlib and
Elixir use Unicode 17.0 (© 2025 Unicode®, Inc.).
