# Third-party notices for agent-hub

[components.tsv](components.tsv) maps each third-party release directory to its license/notice files, upstream revision and attribution. A directory can have more than one entry: for example, the Exqlite wrapper and the SQLite code in its binary have different terms. Paths in the second column are relative to this notice bundle. These notices cover the third-party components. The [MIT license](https://github.com/oliver-kriska/agent-hub/blob/main/LICENSE) covers agent-hub itself.

## Where the binaries came from

| Shipped input | Upstream artifact reviewed | SHA-256 of that artifact |
| --- | --- | --- |
| Erlang/OTP 29.0.5 (ERTS 17.0.5), macOS arm64 | [erlef/otp_builds](https://github.com/erlef/otp_builds/releases/download/OTP-29.0.5/otp-aarch64-apple-darwin.tar.gz) | `24b9e00da2b9ad25b1f182e2efd73ff316e46ec4b143c0cc3c69dbd27d5a594d` |
| Elixir 1.20.4 for OTP 29 | [Hex build](https://builds.hex.pm/builds/elixir/v1.20.4-otp-29.zip) | `7863c546cda13fecc949e562e326042451dacf8fd8698a36783cb71eeb223b46` |
| Exqlite 0.44.0, macOS arm64 NIF ABI 2.17 | [Exqlite prebuild](https://github.com/elixir-sqlite/exqlite/releases/download/v0.44.0/exqlite-nif-2.17-aarch64-apple-darwin-0.44.0.tar.gz) | `f5bca24e8dd3b3b3fd04606df56a478d8ad6821b90e74b02701d673a37a0a1f7` |

In the reviewed build (before extraction, `581387b`), all 18 OTP Mach-O files matched the upstream tarball byte for byte. Mix strips BEAM metadata during assembly; the executable module digests of all four Elixir applications matched the Hex build. `checksum.exs` in the locked Exqlite Hex tarball pins the compressed NIF. The release check compares the shipped `.so` with the digest of the `.so` inside that archive. [native.sha256](native.sha256) records the shipped Mach-O files and time-zone dataset. These are content comparisons, not signatures or source-build attestations.

**OTP** in the index means [erlang/otp at OTP-29.0.5](https://github.com/erlang/otp/tree/5cf5f9725452f4e1b6a4890e8ff0305d76924b98); **Elixir** means [elixir-lang/elixir at v1.20.4](https://github.com/elixir-lang/elixir/tree/759443e724f55bf58e71c0603644e99058918d52). A suffix after `:` names a path in that tree. Hex package tarballs are at `https://repo.hex.pm/tarballs/NAME-VERSION.tar`; their SHA-256 digests are in `mix.lock` at the agent-hub commit recorded in `../BUILD`.

## Code and data inside other components

**ERTS.** `beam.smp` contains the AsmJit JIT assembler, PCRE2 regex engine (without PCRE2's JIT), Ryu number formatter and Zstandard compressor, including xxHash. Their `otp/` texts come from `erts/emulator/{asmjit,pcre,ryu,zstd}`; the `vendor.info` files identify the imported revisions. We include Zstandard's BSD license (upstream also offers GPLv2). OTP's term hashing adapts Austin Appleby's public-domain MurmurHash3. This build uses **system** zlib (`/usr/lib/libz.1.dylib`), not OTP's vendored zlib. macOS frameworks, libc++, ncurses and other system libraries are not copied into this archive.

OTP also adapted part of Microsoft STL's `xcharconv_ryu.h`. Its [`to_chars.h`](https://github.com/erlang/otp/blob/5cf5f9725452f4e1b6a4890e8ff0305d76924b98/erts/emulator/ryu/to_chars.h) cites a historical revision and flags uncertainty about the LLVM exception. Both Ryu license options and the STL LICENSE and NOTICE at OTP's vendor pin are included; the choice of applicable terms is not resolved here.

**OTP public_key.** The BSD-licensed ASN.1 inputs carry Copyright (c) 2010, 2016, 2018, 2024 and 2025 IETF Trust and the persons identified as the document authors. All rights reserved. Copyright Ericsson AB 2009-2025 (`PKCS-1`), 2012-2025 (`PKCS-10`), 2013-2025 (`ECPrivateKey`), 2026 (`X509-ML-KEM-2025`) and 2025 (remaining BSD inputs). All Rights Reserved. See `otp/BSD-3-Clause.txt`. The DH groups in `src/pubkey_moduli.hrl` carry Copyright Ericsson AB 2015-2025. All Rights Reserved. See `otp/BSD-2-Clause.txt`.

RSA Security Inc. Public-Key Cryptography Standards (PKCS), `PKCS-3.asn1` and `PKCS5v2-0.asn1`, carry Copyright (C) The Internet Society (2000). All Rights Reserved. Copyright Ericsson AB 2010-2025 and 2011-2025, respectively. Their two distinct permission texts are in `otp/LicenseRef-RSA-*`. These and the BSD texts come from OTP's `LICENSES/`. The [OTP source SBOM](https://github.com/erlang/otp/releases/download/OTP-29.0.5/bom.spdx.json) covers the full source tree, not just the files shipped here.

**Unicode.** OTP stdlib and Elixir use tables generated from Unicode 17.0 data (© 2025 Unicode®, Inc.); PCRE2 uses 16.0 data. `unicode/LICENSE.txt` is the [Unicode License V3](https://github.com/unicode-org/unicodetools/blob/ecd26be2e82be37609090942c14e518e57e905d8/LICENSE) from the Unicode 17 release tag. Elixir's own `LICENSES/` supplies its Unicode notice, trademark policy and the shared `Apache-2.0.txt`.

**OpenSSL.** OTP's `crypto.so` contains `OpenSSL 3.5.7 9 Jun 2026`; `otp_test_engine.so` contains the version `3.5.7`. Both define libcrypto symbols and link only to macOS libSystem. `openssl/` contains the [upstream license and authors](https://github.com/openssl/openssl/tree/8cf17aaeb4599f8af87fefd810b5b5fee90fe69e) and source-header notices, with file paths and line ranges. The shared [CC0 text](https://github.com/spdx/license-list-data/blob/c4a7237ec8f4654e867546f9f409749300f1bf4c/text/CC0-1.0.txt) accompanies OpenSSL's SipHash and OTP rand's xoroshiro reference code. The embedded version identifies a reference release, not the full static-library build recipe.

**SQLite and time zones.** The SQLite source ID in `sqlite3_nif.so` matches `c_src/sqlite3.c` at the Exqlite pin. `sqlite/LICENSE.md` reproduces the [SQLite 3.55.0 public-domain dedication](https://github.com/sqlite/sqlite/blob/65ceee7c97b1ec3db2c2e76a78f3c254abc1d473/LICENSE.md), distinct from the NIF wrapper's MIT license. The FTS tokenizer also uses tables generated from Unicode 6.1 data. `tzdb/LICENSE` covers the compiled IANA tz dataset `2026d`, separate from the MIT license for the Elixir `tzdata` library. No IANA tz utilities ship.

**Hex packages.** `deps/` here contains notices, not package sources. EctoSQLite3, Exqlite, Finch, Tzdata and YamlElixir declare MIT; Yamerl declares BSD-2-Clause. The other shipped Hex packages declare Apache-2.0. Those package-level declarations do not replace the embedded component notices in the index.

Five Hex archives lack a standalone license: Ecto and Ecto SQL's upstream LICENSE.md files are identical to `elixir/LICENSE`; MintWebSocket has its upstream file under `hex/`; DBConnection and NimblePool state their grants in their READMEs. The index also records Req's vendored NimbleOwnership, Mint's OTP shims, HPAX's RFC 7541 tables and Telemetry's separate `NOTICE`. Build tools (`elixir_make`, `cc_precompiler`) and test dependencies (`plug`, `plug_crypto`) are not release applications.

## Updating these notices

`rel/install-notices.sh` runs between assembly and archiving. It reads only local inputs. For each new or changed release app, check the resolved Hex contents **and** the matching upstream tag for notices, README grants, embedded code and data. Add the versioned directory, pinned source, attributions and relative text paths to `rel/notices/components.tsv`. Paths starting `deps/` are copied from locked packages; check in any other texts under `rel/notices/`.

A changed Mach-O or tz dataset stops packaging even if its containing app version did not change. Identify the new input and any statically linked or generated components before replacing the affected SHA-256 entries. `otool -L` only lists dynamic libraries. Compare against the supplier archive, inspect embedded versions, and consult source notices and `vendor.info`/SBOMs. Never update a hash solely to make packaging pass.
