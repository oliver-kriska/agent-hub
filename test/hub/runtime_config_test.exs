defmodule Hub.RuntimeConfigTest do
  # config/runtime.exs as a release (or `mix run` outside test) reads it. It reads the
  # process environment, so the variables it looks at are saved, cleared and restored.
  use ExUnit.Case, async: false

  @config Path.expand("../../config", __DIR__)

  setup do
    saved =
      Enum.filter(System.get_env(), fn {k, _} ->
        k in ["HUB_HOME", "XDG_DATA_HOME", "RELEASE_ROOT"] or k =~ ~r/^SLACK_/ or
          k in ["HUB_AMP_BIN", "HUB_CODEX_BIN"]
      end)

    Enum.each(saved, fn {k, _} -> System.delete_env(k) end)

    on_exit(fn ->
      System.delete_env("HUB_HOME")
      System.delete_env("XDG_DATA_HOME")
      System.delete_env("RELEASE_ROOT")
      Enum.each(~w(HUB_AMP_BIN HUB_CODEX_BIN), &System.delete_env/1)
      Enum.each(saved, fn {k, v} -> System.put_env(k, v) end)
    end)
  end

  defp prod(file), do: Config.Reader.read!(Path.join(@config, file), env: :prod)

  # a checkout (`mix run`, an agent's mix task): prod is only ever a release, and outside one
  # it needs HUB_HOME (config/prod.exs leaves the paths unset; see Hub.HubOnlyTest)
  defp dev(file), do: Config.Reader.read!(Path.join(@config, file), env: :dev)

  test "HUB_HOME moves the database, socket and log folder under one directory" do
    System.put_env("HUB_HOME", "/tmp/hub-home-test/../hub-home")
    app_env = Config.Reader.merge(prod("config.exs"), prod("runtime.exs"))[:hub]

    assert app_env[Hub.Repo][:database] == "/tmp/hub-home/hub.db"
    assert app_env[:hub_socket] == "/tmp/hub-home/hub.sock"
    assert app_env[:log_dir] == "/tmp/hub-home/logs"

    # the rest of the Repo settings from config.exs survive the merge
    assert app_env[Hub.Repo][:default_transaction_mode] == :immediate
    assert app_env[Hub.Repo][:pool_size] == 5
  end

  test "an unset or empty HUB_HOME sets no paths, so config.exs defaults stay" do
    System.put_env("XDG_DATA_HOME", "/tmp/xdg")

    for value <- [nil, ""] do
      if value, do: System.put_env("HUB_HOME", value), else: System.delete_env("HUB_HOME")
      app_env = dev("runtime.exs")[:hub] || []

      for key <- [Hub.Repo, :hub_socket, :log_dir],
          do: refute(Keyword.has_key?(app_env, key), inspect({value, key}))
    end
  end

  test "a release without HUB_HOME uses the OS user-data directory, not the build checkout" do
    System.put_env("RELEASE_ROOT", to_string(:code.root_dir()))
    app_env = prod("runtime.exs")[:hub]
    home = :filename.basedir(:user_data, "agent-hub")

    assert app_env[Hub.Repo][:database] == Path.join(home, "hub.db")
    assert app_env[:hub_socket] == Path.join(home, "hub.sock")

    # HUB_HOME still wins in a release
    System.put_env("HUB_HOME", "/tmp/hub-home")
    assert prod("runtime.exs")[:hub][:hub_socket] == "/tmp/hub-home/hub.sock"
  end

  test "an inherited RELEASE_ROOT that is not this VM's root changes nothing" do
    System.put_env("RELEASE_ROOT", "/some/release/that/started/this/process")
    app_env = dev("runtime.exs")[:hub] || []
    refute Keyword.has_key?(app_env, :hub_socket)
  end

  test "HUB_AMP_BIN and HUB_CODEX_BIN set the agent CLIs' paths" do
    System.put_env("HUB_HOME", "/tmp/hub-home")
    System.put_env("HUB_AMP_BIN", "/opt/b/amp")
    System.put_env("HUB_CODEX_BIN", "/opt/c/codex")
    app_env = Config.Reader.merge(prod("config.exs"), prod("runtime.exs"))[:hub]

    assert {app_env[:amp_bin], app_env[:codex_bin]} == {"/opt/b/amp", "/opt/c/codex"}

    for unset <- [&System.delete_env/1, &System.put_env(&1, "")] do
      Enum.each(~w(HUB_AMP_BIN HUB_CODEX_BIN), unset)
      app_env = Config.Reader.merge(prod("config.exs"), prod("runtime.exs"))[:hub]
      assert {app_env[:amp_bin], app_env[:codex_bin]} == {"amp", "codex"}
    end
  end
end
