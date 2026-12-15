# agent-hub on Linux arm64

Unpack the archive as your own user. On Debian 12 and Ubuntu 22.04 or 24.04, install
`perl`, `procps` and `libsctp1` if missing. Without `libsctp1`, Erlang prints a
warning into command output. Use a UTF-8 locale, for example `export LANG=C.UTF-8`.
The runtime uses `libc6`, `libstdc++6`, `libgcc-s1` and `libtinfo6`. Erlang, Elixir,
SQLite and OpenSSL's libcrypto are included.

Run `bin/hubd start` in this directory. In another terminal in the same directory:

```sh
bin/hubd status
bin/hub --as reviewer inbox
bin/hub --as writer ask reviewer 'Can we ship?'
bin/hub --as reviewer inbox
```

Use the call number in `bin/hub --as reviewer answer NUMBER 'Yes'`, then read
`bin/hub --as writer inbox`. Stop with `bin/hubd stop` (Linux 5.3+ with pidfd support).

Data stays under `$XDG_DATA_HOME/agent-hub` when `XDG_DATA_HOME` is absolute,
otherwise `~/.local/share/agent-hub`. To choose a different directory, set `HUB_HOME`
to the same absolute path in both terminals. Keep this directory private.
