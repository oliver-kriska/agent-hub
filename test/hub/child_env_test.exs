defmodule Hub.ChildEnvTest do
  # Secrets in this VM's env (Slack tokens, the release cookie) must not reach any child
  # process; PATH, HOME, HUB_NAME and HUB_HOME must. One test per launcher, each
  # child being a fake that dumps its env. Env is global: async: false.
  use ExUnit.Case, async: false

  @fake Path.expand("../support/fake_env_cli.sh", __DIR__)
  @secrets %{
    "SLACK_BOT_TOKEN" => "xoxb-child-env-test",
    "SLACK_APP_TOKEN" => "xapp-child-env-test",
    "RELEASE_COOKIE" => "cookie-child-env-test",
    "RELEASE_ROOT" => "/release/child-env-test"
  }
  @kept %{
    "HUB_NAME" => "child-env-test",
    "HUB_HOME" => "/data/child-env-test"
  }

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    set = Map.merge(@secrets, @kept) |> Map.put("FAKE_ENV_LOG", Path.join(tmp_dir, "env.log"))
    # A bin dir with the fake under each CLI name found on PATH, ahead of the real ones.
    bin = Path.join(tmp_dir, "bin")
    File.mkdir_p!(bin)
    for name <- ["rex", "claude", "rsvg-convert"], do: File.ln_s!(@fake, Path.join(bin, name))
    set = Map.put(set, "PATH", bin <> ":" <> System.get_env("PATH"))

    saved = Map.new(Map.keys(set), &{&1, System.get_env(&1)})
    System.put_env(set)

    on_exit(fn ->
      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end)

    {:ok, log: set["FAKE_ENV_LOG"]}
  end

  test "the deny list" do
    for name <- [
          "SLACK_BOT_TOKEN",
          "SLACK_X",
          "RELEASE_COOKIE",
          "RELEASE_ROOT",
          "ERL_CRASH_DUMP",
          "HUB_STABLE_ROOT",
          "HUB_RESTARTABLE",
          "HUB_HANDOVER",
          "HUB_INNER_RUN"
        ],
        do: assert(Hub.ChildEnv.denied?(name), name)

    for name <- ["PATH", "HOME", "HUB_NAME", "HUB_HOME", "HUB_SOCKET", "SLACK"],
        do: refute(Hub.ChildEnv.denied?(name), name)
  end

  # The start wrapper's words to its hub: whatever of ours rel/env.sh.eex exports, or hands
  # its inner run on the command line, must not reach a child. A name renamed in the script
  # and not in Hub.ChildEnv fails here.
  test "every variable of ours the start wrapper sets is denied" do
    script = File.read!(Path.expand("../../rel/env.sh.eex", __DIR__))

    exported =
      for [_, names] <-
            Regex.scan(~r/^\s*export\s+([A-Z][A-Z0-9_]*(?:\s+[A-Z][A-Z0-9_]*)*)\s*$/m, script),
          n <- String.split(names),
          do: n

    inner = for [_, n] <- Regex.scan(~r/([A-Z][A-Z0-9_]*)=1\s+"\$RELEASE_ROOT\//, script), do: n

    ours =
      Enum.uniq(for n <- exported ++ inner, String.starts_with?(n, ["HUB_", "RELEASE_"]), do: n)

    for n <- ~w(HUB_STABLE_ROOT HUB_RESTARTABLE HUB_HANDOVER HUB_INNER_RUN),
        do: assert(n in ours, "not found in rel/env.sh.eex: #{n} (found: #{inspect(ours)})")

    for n <- ours, do: assert(Hub.ChildEnv.denied?(n), "#{n} reaches a child")
  end

  test "Hub.Proc children (background claude, turn runner, Amp threads)", %{tmp_dir: tmp_dir} do
    {:ok, port, pid} =
      Hub.Proc.spawn("/usr/bin/env", [], cd: tmp_dir, stderr_path: Path.join(tmp_dir, "err"))

    assert {:exit, 0, out} = Hub.Proc.collect(port, pid, 5_000)
    assert_clean(out)
  end

  test "rsvg-convert (hub thread render)", %{log: log} do
    assert {:ok, png} = Hub.Thread.Render.png("<svg xmlns='http://www.w3.org/2000/svg'/>")
    assert_clean(File.read!(log))

    [output, input, mode] = String.split(png, "\n", parts: 3)
    dir = Path.dirname(input)
    assert Path.dirname(output) == dir
    assert Path.dirname(dir) == Path.expand(System.tmp_dir!())
    assert String.starts_with?(mode, "drwx------")
    refute File.exists?(dir)
  end

  defp assert_clean(env_dump) do
    env =
      for line <- String.split(env_dump, "\n", trim: true),
          [name, value] <- [String.split(line, "=", parts: 2)],
          into: %{},
          do: {name, value}

    for {name, _} <- @secrets, do: refute(Map.has_key?(env, name), "#{name} reached the child")
    for {name, value} <- @kept, do: assert(env[name] == value, "#{name} did not reach the child")
    assert env["PATH"] == System.get_env("PATH")
    assert env["HOME"] == System.get_env("HOME")
  end
end
