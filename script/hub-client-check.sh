#!/bin/sh
# Whether the hub client compiles cleanly: priv/hub/hub.exs and the part files it lists,
# compiled together as the release step compiles them (rel/hub_client_compile.exs). Prints
# nothing and exits 0; or prints the warnings or errors and exits 1. A warning counts: in the
# client it would land in every hook's output.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd -P)
exec elixir -e '
[root] = System.argv()
Code.require_file("rel/hub_client_compile.exs", root)

case HubClientCompile.compile(Path.join(root, "priv/hub/hub.exs")) do
  {:ok, _} -> :ok
  {:error, why} -> IO.puts(:stderr, why) && System.halt(1)
end
' "$root"
