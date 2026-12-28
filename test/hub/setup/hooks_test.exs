defmodule Hub.Setup.HooksTest do
  use ExUnit.Case, async: true

  alias Hub.Setup.Hooks

  @moduletag :tmp_dir

  defp text(command) do
    Jason.encode!(%{
      "hooks" => %{
        "SessionStart" => [%{"hooks" => [%{"type" => "command", "command" => command}]}]
      }
    })
  end

  test "Claude and Codex literal paths use the same conservative shell word subset", ctx do
    bare = Path.join(ctx.tmp_dir, "old/bin/hub")
    quoted = Path.join(ctx.tmp_dir, "old tools/it's/bin/hub")

    for {kind, tool} <- [claude: "wait-hook", codex: "codex-hook"] do
      assert Hooks.literal_paths(text("#{bare} #{tool}"), kind) == [{"SessionStart", bare}]

      assert Hooks.literal_paths(text(Hooks.command(quoted, kind)), kind) ==
               [{"SessionStart", quoted}]

      for command <- [
            "\"#{bare}\" #{tool}",
            "#{Path.join(ctx.tmp_dir, "old,tools/hub")} #{tool}",
            "hub #{tool}",
            "relative/hub #{tool}",
            "#{bare}\n#{tool}",
            "#{bare} #{tool}; echo done",
            "echo ready && #{bare} #{tool}",
            "HUB_NAME=work #{bare} #{tool}"
          ] do
        assert Hooks.literal_paths(text(command), kind) == []
      end
    end
  end

  test "Claude exec rearm paths are still checked without shell interpretation", ctx do
    path = Path.join(ctx.tmp_dir, "old tools/bin/hub")

    settings =
      Jason.encode!(%{
        "hooks" => %{"PostToolUse" => [Hooks.entry_for("PostToolUse", path)]}
      })

    assert Hooks.literal_paths(settings) == [{"PostToolUse", path}]
  end
end
