defmodule Hub.ClientStart do
  @moduledoc false
  # HubCli is compiled separately into priv/hub/ebin after Mix assembles the release.
  @compile {:no_warn_undefined, HubCli}

  # The release's direct start skips both --eval and the daemon's runtime.exs. The
  # clean boot starts Elixir; keep its CLI's argument conversion, errors and exit hooks.
  def main do
    # Plain arguments in ERL_AFLAGS can precede the launcher's marker.
    [~c"--" | args] = Enum.drop_while(:init.get_plain_arguments(), &(&1 != ~c"--"))
    System.argv(Enum.map(args, &IO.chardata_to_string/1))

    Kernel.CLI.run(fn _ ->
      load!()
      HubCli.run_or_gone(fn -> HubCli.main(System.argv()) end)
    end)
  end

  def load! do
    # rel/package.sh sets this for the Linux VM alone. Unlike hubd, the direct
    # client does not run runtime.exs before launching other programs.
    if :os.type() == {:unix, :linux} and System.get_env("OPENSSL_MODULES") == "/dev/null",
      do: System.delete_env("OPENSSL_MODULES")

    System.put_env("HUB_SOCKET", socket())
    # OTP takes the parent of ebin for the application name. After the prepend,
    # asking for :hub would give us priv/hub itself.
    dir = Application.app_dir(:hub, "priv/hub")
    ebin = Path.join(dir, "ebin")

    beams =
      case File.ls(ebin) do
        {:ok, files} ->
          for f <- files, Path.extname(f) == ".beam", do: String.to_atom(Path.rootname(f))

        {:error, _} ->
          []
      end

    unless HubCli in beams and Code.prepend_path(ebin) == true and
             :code.ensure_modules_loaded(beams) == :ok do
      IO.puts(
        :stderr,
        "hub: this install of agent-hub has no usable hub client in #{ebin}: reinstall agent-hub"
      )

      System.halt(1)
    end

    :persistent_term.put({HubCli, :dir}, dir)
  end

  # The only setting the client needs from config/runtime.exs. The folder parity
  # test in hub_client_build_test.exs exercises both with the same environment.
  def socket do
    case System.get_env("HUB_SOCKET") do
      s when s in [nil, ""] -> Path.join(Path.expand(home()), "hub.sock")
      s -> s
    end
  end

  defp home do
    case {System.get_env("HUB_HOME"), :os.type(), System.get_env("XDG_DATA_HOME")} do
      {home, _, _} when home not in [nil, ""] -> home
      {_, {:unix, :darwin}, _} -> "~/Library/Application Support/agent-hub"
      {_, _, "/" <> _ = data} -> Path.join(data, "agent-hub")
      _ -> "~/.local/share/agent-hub"
    end
  end
end
