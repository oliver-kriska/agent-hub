# oven/bun:1.4.4-slim and hexpm/elixir:1.20.4-erlang-29.0.5-debian-bookworm-20260824-slim
FROM oven/bun@sha256:b0d169a695f779087d0fe8c08b5b17f0d3a927dceac2a087c87a1351340c6565 AS bun
FROM hexpm/elixir@sha256:4cf7cbd4d9d9dd496dfb8d47a9462ddead6de5f5f995948010b8cd73f9bed5cd
COPY --from=bun /usr/local/bin/bun /usr/local/bin/bun
# The macOS archive tests use bsdtar's owner flags and mtree format.
RUN apt-get update && apt-get install -y --no-install-recommends \
    acl build-essential ca-certificates file git jq libarchive-tools lsof netcat-openbsd \
    perl procps python3 sqlite3 zsh \
    && rm -rf /var/lib/apt/lists/* && ln -s /usr/bin/bsdtar /usr/local/bin/tar \
    && useradd -m tester
USER tester
WORKDIR /home/tester/hub
ENV MIX_ENV=test RELEASE_DISTRIBUTION=none
RUN mix local.hex --force && mix local.rebar --force
COPY --chown=tester mix.exs mix.lock ./
COPY --chown=tester config/ config/
RUN mix deps.get --check-locked && mix deps.compile
