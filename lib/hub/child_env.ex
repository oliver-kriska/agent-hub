defmodule Hub.ChildEnv do
  @moduledoc """
  What a child process must not inherit from the hub: secrets that are in this
  VM's environment for its own use. A child's environment is one `env` away from a prompt or
  a log, so every launcher unsets these; everything else (PATH, HOME, HUB_HOME, API
  keys the agent CLIs need) passes through as before.

  Denied:
    * `SLACK_*`: Slack tokens the shell that starts the hub may hold.
    * `RELEASE_*`: `RELEASE_COOKIE` (lets anyone rpc into a distributed release node) and the
      values `bin/hubd` exports. None are needed: bin/hub sets RELEASE_ROOT and
      RELEASE_SYS_CONFIG from its own path, and an inherited
      RELEASE_ROOT/RELEASE_SYS_CONFIG would only point a nested release at ours.
    * `ERL_CRASH_DUMP`: where the hub's own crash dump goes (the data directory, set by
      `rel/env.sh`). A BEAM an agent runs (`mix test`) must not write its dump over the
      hub's, nor into the hub's data directory.
    * `HUB_STABLE_ROOT`, `HUB_RESTARTABLE`, `HUB_HANDOVER`, `HUB_INNER_RUN`: the start
      wrapper's (`rel/env.sh`) word to this hub about its own upgrade and its inner run; a
      hub or test release an agent starts must not take them as its own. Every variable of
      ours that `rel/env.sh.eex` exports or hands its inner run is denied
      (`test/hub/child_env_test.exs` reads the script).
    * `HUB_MALLOC_SET`: marks the launcher's own allocator setting, cleared at boot.
      A caller's own `MallocSpaceEfficient` passes through.

  Extend `@deny_prefixes` / `@deny_names`; every launcher picks the change up.

  This stops accidental leaks (an agent running `env`, a CLI logging its environment), not a
  hostile agent: children run as the same user and could read this VM's own environment.
  Fixed system tools (`/bin/ps`, `/bin/kill`, `/usr/bin/id`) are called by absolute path and
  are not scrubbed; they start nothing else.
  """

  @deny_prefixes ["SLACK_", "RELEASE_"]
  @deny_names [
    "ERL_CRASH_DUMP",
    "HUB_STABLE_ROOT",
    "HUB_RESTARTABLE",
    "HUB_HANDOVER",
    "HUB_INNER_RUN",
    "HUB_MALLOC_SET"
  ]

  @doc "Whether a variable must not reach a child."
  @spec denied?(String.t()) :: boolean()
  def denied?(name), do: name in @deny_names or String.starts_with?(name, @deny_prefixes)

  @doc "The `:env` option for `System.cmd/3`: unset every denied variable set here."
  @spec cmd_env() :: [{String.t(), nil}]
  def cmd_env, do: for(name <- present(), do: {name, nil})

  @doc "The `:env` option for `Port.open/2`: unset every denied variable set here."
  @spec port_env() :: [{charlist(), false}]
  def port_env, do: for(name <- present(), do: {String.to_charlist(name), false})

  defp present, do: System.get_env() |> Map.keys() |> Enum.filter(&denied?/1)
end
