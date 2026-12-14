import Config

# A release logs at info like dev; debug would log every SQL query.
config :logger, level: :info

# A release takes every path from config/runtime.exs at start (HUB_HOME, else the OS
# user-data directory). Without these lines sys.config would carry config.exs's paths into
# the build checkout (user name, worktree), which a release never uses.
config :hub, Hub.Repo, database: nil

config :hub,
  hub_socket: nil,
  log_dir: nil
