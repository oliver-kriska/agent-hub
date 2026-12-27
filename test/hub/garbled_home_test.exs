defmodule Hub.GarbledHomeTest do
  # The folder a hub before 0.1.13 used on Linux without a UTF-8 locale. Real folders; the
  # printed command is run by sh, as a person would.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  @moduletag :tmp_dir
  @linux [os: {:unix, :linux}]

  # what such a hub made of a path: each byte read as a character of its own
  defp garbled(path), do: :unicode.characters_to_binary(path, :latin1, :utf8)

  defp ledger!(dir, text) do
    File.mkdir_p!(Path.join(dir, "hub/names"))
    File.write!(Path.join(dir, "hub.db"), text)
    File.write!(Path.join(dir, "hub/names/alice"), "secret of #{text}")
    dir
  end

  defp both!(tmp, name) do
    dir = ledger!(Path.join(tmp, name), "new")
    {dir, ledger!(garbled(dir), "old")}
  end

  defp say(dir, opts \\ @linux),
    do: capture_log(fn -> assert Hub.GarbledHome.say(dir, opts) == :ok end)

  # "á" garbled can be seen and copied; "č", "í" and "à" garbled hold a control character, a
  # soft hyphen and a no-break space. The path is garbled in every folder of it.
  for name <- ["dáta", "it's dáta", "č/í à 100%/agent-hub"] do
    test "#{name}: one line names both folders, and its command brings the ledger back", ctx do
      {dir, old} = both!(ctx.tmp_dir, unquote(name))
      assert Hub.GarbledHome.find(dir, @linux) == old

      log = say(dir)
      assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ "hubd: "))
      assert line =~ "it read the name of #{dir} wrongly"
      refute line =~ ~r/[\p{Cc}\p{Cf}]/u

      assert [_, command] = Regex.run(~r/stop the hub, run `(.+?)`, then start it again/, line)
      assert {"", 0} = System.cmd("sh", ["-c", command], stderr_to_stdout: true)

      assert File.read!(Path.join(dir, "hub.db")) == "old"
      assert File.read!(Path.join(dir, "hub/names/alice")) == "secret of old"
      # what the new hub wrote is kept beside it
      assert File.read!(Path.join(dir <> ".aside", "hub.db")) == "new"
      refute File.exists?(old)
      refute say(dir) =~ "hubd: "
    end
  end

  test "a visible name is in the line and the command as it is", ctx do
    {dir, _old} = both!(ctx.tmp_dir, "dáta")
    {found, fix} = Hub.GarbledHome.words(dir, garbled(dir), ctx.tmp_dir)
    assert found =~ "calls and names in #{ctx.tmp_dir}/dÃ¡ta: "
    assert fix =~ "`mv ~/'dáta' ~/'dáta.aside' && mv ~/'dÃ¡ta' ~/'dáta'`"
  end

  test "a data folder that is a link: the folder it leads to is renamed, the link stays", ctx do
    real = ledger!(Path.join(ctx.tmp_dir, "disk"), "new")
    dir = Path.join(ctx.tmp_dir, "dáta")
    File.ln_s!(real, dir)
    ledger!(garbled(dir), "old")

    [_, command] = Regex.run(~r/run `(.+?)`/, say(dir))
    assert {"", 0} = System.cmd("sh", ["-c", command], stderr_to_stdout: true)
    assert File.read_link!(dir) == real
    assert File.read!(Path.join(dir, "hub.db")) == "old"
  end

  test "nothing is said where no such folder can be, or it is not one of ours", ctx do
    {dir, old} = both!(ctx.tmp_dir, "dáta")

    # macOS never garbled a name
    assert Hub.GarbledHome.find(dir, os: {:unix, :darwin}) == nil

    # another account's folder of that name, in a shared place
    stat = fn path ->
      with {:ok, stat} <- File.stat(path),
           do: {:ok, if(path == old, do: %{stat | uid: stat.uid + 1}, else: stat)}
    end

    assert Hub.GarbledHome.find(dir, [stat: stat] ++ @linux) == nil

    # no ledger in it
    File.rm!(Path.join(old, "hub.db"))
    assert Hub.GarbledHome.find(dir, @linux) == nil

    # a link to the data folder, made to help an older hub find it
    File.rm_rf!(old)
    File.ln_s!(dir, old)
    assert Hub.GarbledHome.find(dir, @linux) == nil
    refute say(dir) =~ "hubd: "

    # a path in ASCII reads the same either way
    plain = ledger!(Path.join(ctx.tmp_dir, "data"), "new")
    assert Hub.GarbledHome.find(plain, @linux) == nil
  end
end
