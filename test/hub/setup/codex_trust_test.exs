defmodule Hub.Setup.CodexTrustTest do
  use ExUnit.Case, async: true

  alias Hub.Setup.CodexTrust

  # Hashes from the reference computation that matched the ones Codex 0.175.0 wrote itself
  @start "sha256:7958de4fb3c00de335ae3a8c7f2c65eda126df4d43e1f6584bf602d4af8ff57a"
  @prompt "sha256:7481d40d5816310e506b4db0fbf0355712b6c34a5ade55a6b2ce3070d2d994c5"
  @start_matcher "sha256:aa98d4af54b13a8e25ae55cf0df0531bb09b06a9cd33bedcb4acebef5f126b9f"
  @defaults "sha256:9f83d2c9d1b48d3700283cd1d70b9fc7ad739f3245049d933978e90187ee8a84"

  @hook %{
    "type" => "command",
    "command" => "/prefix/bin/hub codex-hook",
    "timeout" => 5,
    "async" => true
  }

  @moduletag :tmp_dir

  defp hooks_json(groups_by_event), do: Jason.encode!(%{"hooks" => groups_by_event})

  defp state(path, event, gi, hi, values) do
    body =
      Enum.map_join(values, "", fn
        {k, v} when is_binary(v) -> "#{k} = #{Jason.encode!(v)}\n"
        {k, v} -> "#{k} = #{v}\n"
      end)

    "[hooks.state.#{Jason.encode!("#{path}:#{event}:#{gi}:#{hi}")}]\n" <> body
  end

  test "the hash is Codex's: matcher only where the event uses one, defaults filled in" do
    assert CodexTrust.hash("SessionStart", %{}, @hook) == @start
    assert CodexTrust.hash("UserPromptSubmit", %{"matcher" => "ignored"}, @hook) == @prompt
    assert CodexTrust.hash("SessionStart", %{"matcher" => "startup"}, @hook) == @start_matcher

    # no timeout is 600, no async is false; commandWindows is not part of it
    assert CodexTrust.hash("UserPromptSubmit", %{}, %{
             "type" => "command",
             "command" => "x",
             "commandWindows" => "y"
           }) == @defaults

    assert CodexTrust.hash("SessionStart", %{}, Map.put(@hook, "timeout", 1.5)) == :unknown

    # the entry `hub.setup --codex` writes hashes to the pinned value
    entry =
      Jason.decode!(Jason.encode!(Hub.Setup.Hooks.entry("/prefix/bin/hub codex-hook", :codex)))

    assert CodexTrust.hash("SessionStart", entry, hd(entry["hooks"])) == @start
  end

  test "trusted, untrusted, changed and turned off, by the hub hook's place", %{tmp_dir: dir} do
    path = Path.join(dir, "hooks.json")
    other = %{"hooks" => [%{"type" => "command", "command" => "echo hi"}]}

    hooks =
      hooks_json(%{
        "SessionStart" => [other, %{"hooks" => [@hook]}],
        "UserPromptSubmit" => [%{"hooks" => [@hook]}]
      })

    # trusted at its own place; an entry at the old place (0) does not count
    # a key named hooks in another table is no record of trust
    config =
      "model = \"x\"\n[features]\nhooks = true\n[hooks.state]\n" <>
        state(path, "session_start", 0, 0, trusted_hash: @start) <>
        state(path, "session_start", 1, 0, trusted_hash: @start, enabled: true) <>
        state(path, "user_prompt_submit", 0, 0, trusted_hash: @prompt)

    assert CodexTrust.status(path, hooks, config) ==
             {:ok, [{"SessionStart", :trusted}, {"UserPromptSubmit", :trusted}]}

    config =
      state(path, "session_start", 1, 0, trusted_hash: @prompt) <>
        state(path, "user_prompt_submit", 0, 0, trusted_hash: @prompt, enabled: false)

    assert CodexTrust.status(path, hooks, config) ==
             {:ok, [{"SessionStart", :changed}, {"UserPromptSubmit", :disabled}]}

    assert CodexTrust.status(path, hooks, nil) ==
             {:ok, [{"SessionStart", :untrusted}, {"UserPromptSubmit", :untrusted}]}
  end

  test "a record written another way is not guessed at", %{tmp_dir: dir} do
    path = Path.join(dir, "hooks.json")
    hooks = hooks_json(%{"SessionStart" => [%{"hooks" => [@hook]}]})
    key = Jason.encode!("#{path}:session_start:0:0")

    for config <- [
          "[hooks.state]\n#{key} = { trusted_hash = #{Jason.encode!(@start)} }\n",
          "[hooks]\nstate.#{key}.trusted_hash = #{Jason.encode!(@start)}\n",
          "[hooks.state.#{key}.more]\nx = 1\n",
          "[[hooks.state.#{key}]]\ntrusted_hash = #{Jason.encode!(@start)}\n",
          "hooks = { state = {} }\n",
          "[hooks.state.#{key}]\nenabled = true\n[hooks.state.#{key}]\nenabled = false\n",
          "[hooks.state\n"
        ] do
      assert {:error, _} = CodexTrust.status(path, hooks, config)
    end
  end

  test "a hooks folder reached through a link is looked up under both names", %{tmp_dir: dir} do
    real = Path.join(dir, "real-codex")
    File.mkdir_p!(real)
    link = Path.join(dir, "codex-link")
    File.ln_s!(real, link)
    hooks = hooks_json(%{"SessionStart" => [%{"hooks" => [@hook]}]})

    config = state(Path.join(real, "hooks.json"), "session_start", 0, 0, trusted_hash: @start)

    assert CodexTrust.status(Path.join(link, "hooks.json"), hooks, config) ==
             {:ok, [{"SessionStart", :trusted}]}
  end

  test "no hub hook, or no hooks file: nothing to say" do
    assert CodexTrust.status("/x/hooks.json", nil, nil) == {:ok, []}
    assert CodexTrust.status("/x/hooks.json", hooks_json(%{"Stop" => []}), nil) == {:ok, []}
    assert {:error, _} = CodexTrust.status("/x/hooks.json", "not json", nil)
  end
end
