defmodule Hub.Rex.ClientTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Hub.Rex.Client

  doctest Hub.Rex.Client

  describe "parse_endpoint/1" do
    test "unix socket with percent-encoded path" do
      assert Client.parse_endpoint(
               "unix:///Users/me/Library/Application%20Support/rex/server.sock"
             ) ==
               {:ok, {:unix, "/Users/me/Library/Application Support/rex/server.sock"}}
    end

    test "http and https with default ports" do
      assert Client.parse_endpoint("http://mini:7297") == {:ok, {:http, "mini", 7297}}
      assert Client.parse_endpoint("http://mini") == {:ok, {:http, "mini", 80}}

      assert Client.parse_endpoint("https://mini-rex.example.ts.net") ==
               {:ok, {:https, "mini-rex.example.ts.net", 443}}
    end

    test "rejects anything else" do
      for bad <- ["", "unix://", "unix://host/x.sock", "ws://mini", "/tmp/x.sock", "http://", nil] do
        assert Client.parse_endpoint(bad) == {:error, :invalid_endpoint}, inspect(bad)
      end
    end
  end

  describe "check_transport/2" do
    test "plain http only to this machine, unless allowed" do
      assert Client.check_transport({:http, "mini", 7297}, false) == {:error, :plaintext_remote}
      assert Client.check_transport({:http, "mini", 7297}, true) == :ok

      for host <- ["127.0.0.1", "::1", "localhost"],
          do: assert(Client.check_transport({:http, host, 7297}, false) == :ok, host)

      assert Client.check_transport({:https, "far-rex.tailnet.ts.net", 443}, false) == :ok
      assert Client.check_transport({:unix, "/x.sock"}, false) == :ok
    end
  end

  describe "frames" do
    test "hello carries the reconnect token only when present" do
      assert Client.hello_frame("agent-hub", "agent-hub@mini", nil) == %{
               "type" => "hello",
               "api_revision" => 8,
               "client" => %{
                 "kind" => "agent",
                 "name" => "agent-hub",
                 "version" => "0.1.11",
                 "label" => "agent-hub@mini"
               }
             }

      hello = Client.hello_frame("agent-hub", nil, "tok")
      assert hello["reconnect_token"] == "tok"
      refute Map.has_key?(hello["client"], "label")
      assert {:ok, json} = Client.encode_frame(hello)
      assert byte_size(json) < 512
    end

    test "keymap payload stringifies keys and defaults kind to client" do
      payload =
        Client.keymap_payload([
          %{name: "agent_hub", title: "Agent hub", args: %{"type" => "object"}}
        ])

      assert payload == %{
               "server_actions" => "none",
               "actions" => [
                 %{
                   "name" => "agent_hub",
                   "title" => "Agent hub",
                   "args" => %{"type" => "object"},
                   "kind" => "client"
                 }
               ]
             }
    end

    test "encode_frame refuses frames over the cap" do
      assert {:ok, _} = Client.encode_frame(%{"a" => String.duplicate("x", 100)}, 200)

      assert {:error, %{code: "too_large"}} =
               Client.encode_frame(%{"a" => String.duplicate("x", 300)}, 200)

      assert {:error, %{code: "too_large"}} =
               Client.encode_frame(%{"a" => String.duplicate("x", 900_001)})
    end

    test "a reply refused as too large is replaced by the short error once, not again" do
      assert {:retry, {:error, "too_large", _} = short} =
               Client.after_too_large({:ok, %{"a" => 1}})

      assert Client.after_too_large(short) == :stop
      assert {:retry, _} = Client.after_too_large({:error, "internal", "x"})
    end

    test "a server's frame limit is taken within the client's own bounds" do
      assert Client.frame_limit(0) == 4_096
      assert Client.frame_limit(-5) == 4_096
      assert Client.frame_limit(100_000) == 100_000
      assert Client.frame_limit(10_000_000) == 900_000
      assert Client.frame_limit("big") == 65_536
      assert Client.frame_limit(nil) == 65_536
    end

    test "a server's text reaches the log as one clipped line" do
      assert Client.log_text("bad\nline\e[2Jx", 200) == "bad line [2Jx"
      assert Client.log_text(String.duplicate("y", 500), 200) == String.duplicate("y", 200)
      assert Client.log_text(<<"a", 0xFF, "b">>, 10) == "a?b"
      assert Client.log_text(%{"k" => "v\n"}, 200) == ~S(%{"k" => "v\n"})
      assert Client.log_text(true, 10) == "true"
    end

    test "a server's error fields of another JSON type do not raise" do
      assert %{code: ~S(%{"x" => 1}), message: "[1, 2]"} =
               Client.normalize_error(%{"code" => %{"x" => 1}, "message" => [1, 2]})

      assert %{code: "5", message: "m", status: 400} =
               Client.normalize_error(%{"code" => 5, "message" => "m", "status" => 400})
    end

    test "decode_message tags welcome, responses, errors and events" do
      assert {:welcome, %{"protocol" => "rex.control.v1"}} =
               Client.decode_message(~s({"type":"welcome","protocol":"rex.control.v1"}))

      assert {:response, "3", {:ok, %{"x" => 1}}} =
               Client.decode_message(~s({"type":"response","id":"3","seq":1,"payload":{"x":1}}))

      assert {:response, "4", {:error, %{code: "refused", message: "no", status: 403}}} =
               Client.decode_message(
                 ~s({"type":"response","id":"4","error":{"code":"refused","message":"no","status":403}})
               )

      assert {:event, "client_perform_requested", %{"call_id" => "1"}} =
               Client.decode_message(
                 ~s({"type":"event","seq":2,"payload":{"type":"client_perform_requested","payload":{"call_id":"1"}}})
               )

      assert {:other, %{"type" => "mystery"}} = Client.decode_message(~s({"type":"mystery"}))
      assert {:error, :invalid_json} = Client.decode_message("not json")
      assert {:error, :invalid_json} = Client.decode_message("[1]")
    end

    test "reply_payload maps handler results" do
      assert Client.reply_payload("1", {:ok, %{"a" => 1}}) == %{
               "call_id" => "1",
               "result" => %{"a" => 1}
             }

      assert Client.reply_payload("1", {:error, "refused", "no"}) ==
               %{"call_id" => "1", "error" => %{"code" => "refused", "message" => "no"}}

      assert %{"error" => %{"code" => "internal"}} = Client.reply_payload("1", :whatever)
      assert %{"error" => %{"code" => "internal"}} = Client.reply_payload("1", {:ok, "not a map"})
    end

    test "resolution/2 handles resolved, ambiguous and not_found" do
      resolved = %{
        "results" => [%{"status" => "resolved", "target" => %{"client_id" => "client:1"}}]
      }

      assert Client.resolution(resolved, "x") == {:ok, "client:1"}

      assert {:error, %{code: "ambiguous"}} =
               Client.resolution(%{"results" => [%{"status" => "ambiguous"}]}, "x")

      assert {:error, %{code: "not_found"}} =
               Client.resolution(%{"results" => [%{"status" => "not_found"}]}, "x")

      assert {:error, %{code: "not_found"}} = Client.resolution(%{}, "x")
    end
  end

  describe "without a server" do
    test "keeps retrying and reports not connected" do
      path =
        Path.join(
          System.tmp_dir!(),
          "rex-missing-#{System.pid()}-#{System.unique_integer([:positive])}.sock"
        )

      capture_log(fn ->
        pid = start_supervised!({Client, endpoint: "unix://" <> path, label: "nobody"})

        refute Client.connected?(pid)
        assert Client.perform(pid, "anyone", "x", %{}) == {:error, :not_connected}
        assert Client.request(pid, "client.list", %{}, 1_000) == {:error, :not_connected}
        assert Process.alive?(pid)
      end)
    end
  end

  defmodule EchoHandler do
    def handle("agent_hub_test_echo", %{"msg" => "refuse"}, _requester, _test_pid),
      do: {:error, "refused", "test says no"}

    def handle("agent_hub_test_echo", %{"msg" => "crash"}, _requester, _test_pid),
      do: raise("boom")

    def handle("agent_hub_test_echo", %{"msg" => msg}, requester, test_pid) do
      send(test_pid, {:requester, requester})
      {:ok, %{"echo" => msg}}
    end
  end

  describe "live Rex server" do
    @describetag :rex
    @describetag skip:
                   System.get_env("REX_LIVE") != "1" &&
                     "set REX_LIVE=1 to run against $REX_SERVER"

    setup do
      # config/test.exs sets :warning; lift this module so its connect logs can be checked.
      Logger.put_module_level(Client, :info)
      on_exit(fn -> Logger.delete_module_level(Client) end)

      endpoint = System.fetch_env!("REX_SERVER")
      suffix = System.unique_integer([:positive])
      label_a = "agent-hub-test-#{suffix}-a"
      label_b = "agent-hub-test-#{suffix}-b"

      actions = [
        %{
          name: "agent_hub_test_echo",
          title: "Agent hub test echo",
          args: %{
            "type" => "object",
            "properties" => %{"msg" => %{"type" => "string"}},
            "required" => ["msg"]
          }
        }
      ]

      {{a, b}, log} =
        with_log(fn ->
          a =
            start_supervised!(
              {Client,
               id: :a,
               endpoint: endpoint,
               label: label_a,
               actions: actions,
               handler: {EchoHandler, :handle, [self()]}},
              restart: :temporary
            )

          b =
            start_supervised!({Client, id: :b, endpoint: endpoint, label: label_b},
              restart: :temporary
            )

          wait_until(fn -> Client.connected?(a) and Client.connected?(b) end)
          {a, b}
        end)

      %{reconnect_token: token_a} = :sys.get_state(a)
      %{reconnect_token: token_b} = :sys.get_state(b)
      assert is_binary(token_a) and is_binary(token_b)
      refute log =~ token_a
      refute log =~ token_b
      assert log =~ "connected"

      %{a: a, b: b, label_a: label_a, label_b: label_b}
    end

    test "round trip by label, with the server-stamped requester", %{a: a, b: b, label_a: label_a} do
      assert {:ok, %{"echo" => "hello"}} =
               Client.perform(b, label_a, "agent_hub_test_echo", %{"msg" => "hello"})

      assert_receive {:requester, %{"client_id" => "client:" <> _, "principal" => principal}}
      assert principal["kind"] == "peer"

      %{client_id: id_a} = :sys.get_state(a)

      assert {:ok, %{"echo" => "by id"}} =
               Client.perform(b, id_a, "agent_hub_test_echo", %{"msg" => "by id"})
    end

    test "handler errors reach the caller unchanged", %{b: b, label_a: label_a} do
      assert {:error, %{code: "refused", message: "test says no"}} =
               Client.perform(b, label_a, "agent_hub_test_echo", %{"msg" => "refuse"})

      assert {:error, %{code: "internal"}} =
               Client.perform(b, label_a, "agent_hub_test_echo", %{"msg" => "crash"})
    end

    test "undeclared actions are not_supported", %{a: a, b: b, label_a: label_a, label_b: label_b} do
      # Rex rejects it for a client that declared actions.
      assert {:error, %{code: "not_supported"}} =
               Client.perform(b, label_a, "agent_hub_nope", %{})

      # A caller-only client declares nothing, so Rex asks it and it answers not_supported itself.
      assert {:error, %{code: "not_supported"}} =
               Client.perform(a, label_b, "agent_hub_nope", %{})
    end

    test "schema violations and unknown labels", %{b: b, label_a: label_a} do
      assert {:error, %{code: "bad_request"}} =
               Client.perform(b, label_a, "agent_hub_test_echo", %{"msg" => 1})

      assert {:error, %{code: "not_found"}} = Client.perform(b, "agent-hub-test-nobody", "x", %{})
    end

    test "oversized frames are refused locally and the connection survives", %{
      b: b,
      label_a: label_a
    } do
      big = String.duplicate("x", 950_000)

      assert {:error, %{code: "too_large"}} =
               Client.perform(b, label_a, "agent_hub_test_echo", %{"msg" => big})

      assert Client.connected?(b)

      assert {:ok, %{"echo" => "still here"}} =
               Client.perform(b, label_a, "agent_hub_test_echo", %{"msg" => "still here"})
    end
  end

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() ->
        :ok

      attempts == 0 ->
        flunk("condition not met in time")

      true ->
        Process.sleep(50)
        wait_until(fun, attempts - 1)
    end
  end
end
