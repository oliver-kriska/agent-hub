# agent-hub on Linux (experimental)

One hub connects coding agents on your machine by name. It keeps calls and answers in
SQLite and listens on a private Unix socket. On Ubuntu 24.04 machines, x86_64 and
arm64, a hand-started workflow runs the test suite, builds this archive, installs it
from this guide and starts the hub as a systemd user service. We also tested
installation and upgrades in Debian 12 and Ubuntu 22.04 and 24.04 arm64 containers.
The released x86_64 archive is built under emulation. Clients are tested with
stand-ins. These tests don't cover login, logout or real agent clients.

## Install as your own user

From 0.1.13 the hub and its commands read and write UTF-8 whatever the locale; with an
older version, use a UTF-8 locale (for example `export LANG=C.UTF-8`). The archive includes Erlang,
Elixir, SQLite and OpenSSL's libcrypto. It needs `libc6`, `libgcc-s1`, `libstdc++6`
and `libtinfo6`. If the loader names `libtinfo.so.6`, install `libtinfo6`; for
`libstdc++.so.6`, install `libstdc++6`. For `hubd stop` you need `perl` and Linux
5.3 or later with pidfd support. Session detection uses `ps` from `procps`.

Run this in an empty download folder. Use a fresh version directory each time.
Starting with 0.1.6, each release includes Linux arm64 and x86_64 archives.
The Linux downloads for 0.1.4 and 0.1.5 are arm64 only. The commands select the
archive with `uname -m`.
If you already have the archive and its `.sha256`, skip both `curl` lines.

```sh
V=0.1.17
base="$HOME/.local/agent-hub"
case $(uname -m) in
  aarch64) arch=arm64 ;;
  x86_64) arch=x86_64 ;;
  *) echo 'Unsupported Linux architecture' >&2; false ;;
esac &&
  file="agent-hub-$V-linux-$arch.tar.gz" &&
  curl -fLO "https://github.com/oliver-kriska/agent-hub/releases/download/v$V/$file" &&
  curl -fLO "https://github.com/oliver-kriska/agent-hub/releases/download/v$V/$file.sha256" &&
  sha256sum -c "$file.sha256" &&
  mkdir -p "$base" "$HOME/.local/share" &&
  chmod go-w "$HOME/.local" "$HOME/.local/share" "$base" &&
  tar -xzf "$file" -C "$base" &&
  ln -sfnT "agent-hub-$V" "$base/current"
```

On Ubuntu, `umask 002` creates group-writable folders. Clients refuse a socket under
one, even if the socket itself is private. `hubd start` warns and keeps running;
`hub setup --systemd` stops before enabling the service. Neither changes existing
permissions. If the folder is yours and isn't shared, run the `chmod go-w` command
in the message. Otherwise choose a private location for `HUB_HOME`.

Continue only if the checksum says `OK` and the block succeeds. In each terminal,
run `export PATH="$HOME/.local/agent-hub/current/bin:$PATH"` or use that full path.

## Choose one way to start

For this user at login, preview the unit, then enable it and start now:

```sh
hub setup --systemd --dry-run
hub setup --systemd
```

This writes `~/.config/systemd/user/agent-hub.service` (under `$XDG_CONFIG_HOME`
if absolute). It uses the user manager's environment, not your shell profile. After
your last logout it normally stops. If you want your user services to run even when
logged out, run `loginctl enable-linger "$USER"` yourself. Setup never does this.

The user manager's PATH is often shorter than your shell's. That matters only if the hub
itself runs Amp or Codex threads. If a call then fails with "was not found on the hub's
PATH", run `systemctl --user edit agent-hub.service`, add `[Service]` and, on the next
line, `Environment="PATH=VALUE"` with what `echo "$PATH"` prints, and restart the service.

Without a systemd user manager, run `hubd start` and leave that terminal open.
In a second terminal, or after the service starts, try a call without any agent:

```sh
hubd status
hub doctor
hub --as reviewer inbox
hub --as writer ask reviewer 'Can we ship?'
hub --as reviewer inbox
```

Use the call number in `hub --as reviewer answer NUMBER 'Yes'`, then read
`hub --as writer inbox`. See `hub setup --help` for client choices.

## Stop or upgrade

`systemctl --user stop agent-hub.service` stops the service until the next login or
manual start. `hub setup --remove-systemd` stops it and removes login startup; add
`--dry-run` to preview. For a terminal start, use `hubd stop`. Wait for hub-run turns
first: a stop can interrupt an Amp or Codex turn. On restart an interrupted request
fails rather than running again. Queued calls and recorded answers stay in the database.

To upgrade, repeat just the install block with the new `V`. Leave the old directory
in place. The running hub checks `current` twice, 30 seconds apart, waits for running
turns to finish, then starts the new build and takes queued work. No unit change or
manual restart is needed. `hub --version` shows both client and hub builds.

Data stays under `$XDG_DATA_HOME/agent-hub` when `XDG_DATA_HOME` is absolute,
otherwise `~/.local/share/agent-hub`. To choose a different directory, set `HUB_HOME`
to the same absolute path for the hub and every client. Keep this directory private.
