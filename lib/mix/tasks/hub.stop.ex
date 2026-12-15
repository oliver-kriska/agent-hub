defmodule Mix.Tasks.Hub.Stop do
  @shortdoc "Stop the running hub (finds it by its socket, sends SIGTERM)"
  @moduledoc """
  usage: mix hub.stop

  Stops the hub that listens on this HUB_HOME's socket (`hub.sock`), from a checkout
  (`mix run --no-halt`) or a release. It needs no Erlang distribution: it finds the process
  by its socket (`lsof` on macOS, peer credentials on Linux), sends it SIGTERM and waits
  up to 30 s for it to end. Linux needs Perl with syscall.ph and kernel pidfd support.
  In a release, `bin/hubd stop` runs this task when distribution is off.
  """
  use Hub.MixTask

  @switches []
  @doc false
  def switches, do: @switches
  @doc "This task's help: its @moduledoc without the trailing newline, as Hub.MixTask prints it."
  def help, do: Hub.CLI.for_caller(String.trim_trailing(@moduledoc))

  @impl true
  def run(argv) do
    {_opts, args} = Hub.CLI.parse!(argv, @switches, help: "hub.stop")
    if args != [], do: Hub.CLI.usage_fail!(@moduledoc, "hub.stop")
    Hub.CLI.load_config!()
    socket = Application.fetch_env!(:hub, :hub_socket)

    case Hub.Stop.stop(socket) do
      {:ok, pid} -> Hub.CLI.info("stopped the hub (PID #{pid}, #{socket})")
      {:error, reason} -> Hub.CLI.fail!(Hub.Stop.describe(reason, socket))
    end
  end
end
