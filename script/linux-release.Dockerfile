# hexpm/elixir:1.20.4-erlang-29.0.5-debian-bookworm-20260824-slim
FROM hexpm/elixir@sha256:468bb08c48e673cce404087adfafcac1a881b77326eff6bce438141f668e27c9 AS base

# OTP's socket NIF probes libsctp.so.1 before even a stdio client can run,
# writing directly to stdout on failure. Build just the same OTP's emulator
# without SCTP, so JSON, hooks and MCP need neither a filter nor libsctp1.
FROM base AS emulator
ARG TARGETARCH
RUN test "$(dpkg --print-architecture)" = "$TARGETARCH" && \
    apt-get update && apt-get install -y --no-install-recommends \
      build-essential ca-certificates curl libncurses-dev perl && useradd -m build
USER build
WORKDIR /home/build
RUN curl -fsSL https://github.com/erlang/otp/releases/download/OTP-29.0.5/otp_src_29.0.5.tar.gz -o otp.tar.gz && \
    echo '86f6f40d4638852b0383235b02a70d8450184e441e83a06a108bf8e5bf1b2e04  otp.tar.gz' | sha256sum -c - && \
    tar -xzf otp.tar.gz -C /tmp
# OTP embeds its include path in the VM's compile info.
WORKDIR /tmp/otp_src_29.0.5
ARG ERL_FLAGS
RUN --network=none if [ "$(uname -m)" = x86_64 ]; then \
      export CFLAGS='-O2 -march=x86-64 -mtune=generic' CXXFLAGS='-O2 -march=x86-64 -mtune=generic'; \
    fi && ./configure --disable-sctp --disable-pgo --without-javac --without-wx && \
    make -j4 erl_interface && make -j4 emulator && strip -o /home/build/beam.smp bin/*/beam.smp

FROM base
COPY --from=emulator /home/build/beam.smp /usr/local/lib/erlang/erts-17.0.5/bin/beam.smp
# Save the pinned image's libcrypto before installing any packaging utilities.
# apt verifies the package hashes against Debian's signed index.
RUN cp /usr/lib/$(uname -m)-linux-gnu/libcrypto.so.3 /opt/ && \
    cp /usr/share/doc/libssl3/copyright /opt/libssl3-copyright && \
    apt-get update && apt-get install -y --no-install-recommends \
      binutils ca-certificates file libarchive-tools make patchelf=0.14.3-1+b1 perl && \
    rm -rf /var/lib/apt/lists/* && ln -s /usr/bin/bsdtar /usr/local/bin/tar && \
    useradd -m builder && mkdir /tmp/release && chown builder /tmp/release
USER builder
WORKDIR /tmp/release
ENV MIX_ENV=prod RELEASE_DISTRIBUTION=none
ARG ERL_FLAGS
# builds.hex.pm/installs/{hex,rebar}.csv
RUN mix archive.install --force https://builds.hex.pm/installs/1.20.0/hex-2.8.0-otp-29.ez \
      --sha512 1d10ab72a0db26ad19488d4bee21d5367da6b42279fba688f66ae051a8284a63133888c9f4dedb1e40707ff4b88e64d7f6373770e755a22f0164112a5186164c && \
    mix local.rebar rebar3 https://builds.hex.pm/installs/1.18.4/rebar3-3.28.0-otp-29 \
      --force --sha512 b51946058fbe4aa823185bfe27204be59be439982ac3a3e1dbd9f8260b9af046fcfdfbd9066283c3fbba5a2a45dc3570550c12a9a548daf223b80cac222a6d0f
# Only the locked dependencies need network. Exqlite's checksum.exs pins its NIF.
COPY --chown=builder mix.exs mix.lock ./
RUN mix deps.get --only prod --check-locked && mix deps.compile exqlite --include-children && rm -rf _build
