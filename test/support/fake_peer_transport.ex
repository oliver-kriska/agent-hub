defmodule Hub.Test.FakePeerTransport do
  @moduledoc false
  # Stands in for Rex between hubs: records what we send and answers with `responder`.
  use Agent

  def start_link(_),
    do: Agent.start_link(fn -> %{sent: [], responder: &default/2} end, name: __MODULE__)

  def respond_with(fun), do: Agent.update(__MODULE__, &%{&1 | responder: fun})
  def sent, do: Agent.get(__MODULE__, &Enum.reverse(&1.sent))

  def perform(host, payload) do
    responder = Agent.get(__MODULE__, & &1.responder)
    Agent.update(__MODULE__, &%{&1 | sent: [{host, payload} | &1.sent]})
    responder.(host, payload)
  end

  defp default(_host, %{"op" => "directory"}),
    do: {:ok, %{"endpoints" => [%{"name" => "seo", "kind" => "agent", "online" => true}]}}

  defp default(_host, _payload), do: {:ok, %{"accepted" => true, "call_id" => 900}}
end
