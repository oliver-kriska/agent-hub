# hexpm/elixir:1.20.4-erlang-29.0.5-debian-bookworm-20260824-slim
FROM hexpm/elixir@sha256:4cf7cbd4d9d9dd496dfb8d47a9462ddead6de5f5f995948010b8cd73f9bed5cd
# Save the pinned image's libcrypto before installing any build utilities. Nothing
# from apt ships. apt verifies the package hashes against Debian's signed index.
RUN cp /usr/lib/aarch64-linux-gnu/libcrypto.so.3 /opt/ && \
    cp /usr/share/doc/libssl3/copyright /opt/libssl3-copyright && \
    apt-get update && apt-get install -y --no-install-recommends \
      binutils ca-certificates file libarchive-tools make patchelf=0.14.3-1+b1 perl && \
    rm -rf /var/lib/apt/lists/* && ln -s /usr/bin/bsdtar /usr/local/bin/tar && \
    useradd -m builder && mkdir /tmp/release && chown builder /tmp/release
USER builder
WORKDIR /tmp/release
ENV MIX_ENV=prod RELEASE_DISTRIBUTION=none
# builds.hex.pm/installs/{hex,rebar}.csv
RUN mix archive.install --force https://builds.hex.pm/installs/1.20.0/hex-2.8.0-otp-29.ez \
      --sha512 1d10ab72a0db26ad19488d4bee21d5367da6b42279fba688f66ae051a8284a63133888c9f4dedb1e40707ff4b88e64d7f6373770e755a22f0164112a5186164c && \
    mix local.rebar rebar3 https://builds.hex.pm/installs/1.18.4/rebar3-3.28.0-otp-29 \
      --force --sha512 b51946058fbe4aa823185bfe27204be59be439982ac3a3e1dbd9f8260b9af046fcfdfbd9066283c3fbba5a2a45dc3570550c12a9a548daf223b80cac222a6d0f
# Only the locked dependencies need network. Exqlite's checksum.exs pins its NIF.
COPY --chown=builder mix.exs mix.lock ./
RUN mix deps.get --only prod --check-locked && mix deps.compile exqlite --include-children && rm -rf _build
