# oven/bun:1.4.4-slim and hexpm/elixir:1.20.4-erlang-29.0.5-debian-bookworm-20260824-slim
FROM oven/bun@sha256:1846adf22496bd711036aae8be147e57bdebbaea2e5264e3e0b5af1db187d9a4 AS bun
FROM hexpm/elixir@sha256:468bb08c48e673cce404087adfafcac1a881b77326eff6bce438141f668e27c9
COPY --from=bun /usr/local/bin/bun /usr/local/bin/bun
# The macOS archive tests use bsdtar's owner flags and mtree format.
ARG TARGETARCH
RUN test "$(dpkg --print-architecture)" = "$TARGETARCH" && \
    apt-get update && apt-get install -y --no-install-recommends \
    acl build-essential ca-certificates file git jq libarchive-tools lsof netcat-openbsd \
    perl procps python3 sqlite3 zsh \
    && rm -rf /var/lib/apt/lists/* && ln -s /usr/bin/bsdtar /usr/local/bin/tar \
    && useradd -m tester
USER tester
WORKDIR /home/tester/hub
ENV MIX_ENV=test RELEASE_DISTRIBUTION=none
ARG ERL_FLAGS
RUN mix local.hex --force && mix local.rebar --force
COPY --chown=tester mix.exs mix.lock ./
COPY --chown=tester config/ config/
RUN mix deps.get --check-locked && mix deps.compile
