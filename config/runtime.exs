import Config

# Darwin's allocator has already read this at exec. Only undo the launcher's default,
# never a setting the caller supplied. This runs for both release boot scripts.
if System.get_env("HUB_MALLOC_SET") == "1" do
  System.delete_env("MallocSpaceEfficient")
  System.delete_env("HUB_MALLOC_SET")
end

# How often other names may wake one listening session, per rolling hour (`Hub.WakeCap`;
# 0: off). Unset: the default in lib/hub/wake_cap.ex. Not in tests, which set their own.
with wakes when wakes not in [nil, ""] <- System.get_env("HUB_MAX_WAKES_PER_HOUR"),
     false <- config_env() == :test do
  case Integer.parse(wakes) do
    {n, ""} when n >= 0 ->
      config :hub, :hub, max_wakes_per_hour: n

    _ ->
      IO.warn("HUB_MAX_WAKES_PER_HOUR must be a whole number, 0 or more; the default stays")
  end
end

# After how many idle minutes a Claude Code session is reminded, once, of a request it took and
# left open (`Hub.still_open/3`; 0: never), where reminders are on (`Hub.idle_reminders/0`).
# Unset: the default in lib/hub.ex. Not in tests.
with minutes when minutes not in [nil, ""] <- System.get_env("HUB_IDLE_REMINDER_MINUTES"),
     false <- config_env() == :test do
  case Integer.parse(minutes) do
    {n, ""} when n >= 0 ->
      config :hub, :hub, idle_reminder_after_s: n * 60

    _ ->
      IO.warn("HUB_IDLE_REMINDER_MINUTES must be a whole number, 0 or more; the default stays")
  end
end

if config_env() != :test do
  # One data directory chosen at start (a release, or a second hub on this machine). Unset,
  # a checkout keeps the paths from config.exs (its var/), and a release uses
  # the OS user-data directory (~/Library/Application Support/agent-hub on macOS), never the
  # build checkout. A release is recognised by its own root, not by RELEASE_ROOT alone: that
  # variable is inherited by every process the hub starts, a `mix run` in an agent included.
  # Keep the path short: a unix socket path is limited to 104 bytes on macOS.
  release_root = System.get_env("RELEASE_ROOT")

  release? =
    release_root not in [nil, ""] and Path.expand(release_root) == to_string(:code.root_dir())

  prod? = config_env() == :prod

  # Match the release's two pre-VM lookups (env.sh and bin/hub). OTP's basedir also
  # accepts a relative XDG_DATA_HOME, which would put a different hub in each cwd.
  home =
    case System.get_env("HUB_HOME") do
      home when home not in [nil, ""] ->
        home

      _ when release? ->
        case {:os.type(), System.get_env("XDG_DATA_HOME")} do
          {{:unix, :darwin}, _} -> "~/Library/Application Support/agent-hub"
          {_, "/" <> _ = data} -> Path.join(data, "agent-hub")
          _ -> "~/.local/share/agent-hub"
        end

      # config/prod.exs leaves the paths unset: they belong to the machine, not the build
      _ when prod? ->
        raise "MIX_ENV=prod outside a release needs HUB_HOME"

      _ ->
        nil
    end

  if home do
    home = Path.expand(home)

    config :hub, Hub.Repo, database: Path.join(home, "hub.db")

    config :hub,
      hub_socket: Path.join(home, "hub.sock"),
      log_dir: Path.join(home, "logs")
  end

  # the agent CLIs by path, for a hub started where they are not on PATH; empty is not set
  for {key, env} <- [amp_bin: "HUB_AMP_BIN", codex_bin: "HUB_CODEX_BIN"],
      bin = System.get_env(env),
      bin != "",
      do: config(:hub, [{key, bin}])
end
