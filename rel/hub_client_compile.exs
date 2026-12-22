# Compiles the hub client for the release step in mix.exs and for the tests
# (test/support/client_build.exs, Hub.Test.Helpers): priv/hub/hub.exs less its last line,
# and the part files its HubParts lists, in one parallel compile, so that calls between the
# files are checked once all of them are compiled. Each file is compiled from its text under
# the name `:as` gives its folder (the release keeps the relative "priv/hub", the tests the
# file's own folder), so __DIR__, warnings and stack traces read as they did with one file.
# Uses only what Elixir and OTP bring.
defmodule HubClientCompile do
  @run "HubCli.run_or_gone(fn -> HubCli.main(System.argv()) end)"

  @doc "The client's last line, the one bin/hub runs."
  def run_line, do: @run

  @doc """
  The part files hub.exs lists (`@parts` in its HubParts), read from its text without running
  it, relative to hub.exs's folder; [] when it lists none, or when the text does not parse (its
  compile then says why).
  """
  def parts(source) do
    case Code.string_to_quoted(source) do
      {:ok, quoted} -> listed_in(quoted)
      {:error, _} -> []
    end
  end

  defp listed_in(quoted) do
    {_, found} =
      Macro.prewalk(quoted, nil, fn
        {:defmodule, _, [{:__aliases__, _, [:HubParts]}, [do: body]]} = node, nil ->
          {node, listed(body)}

        node, acc ->
          {node, acc}
      end)

    found || []
  end

  defp listed({:__block__, _, exprs}) do
    case exprs |> Enum.map(&listed/1) |> Enum.reject(&is_nil/1) do
      [] -> nil
      [list] -> list
      _ -> raise ArgumentError, "HubParts sets @parts more than once"
    end
  end

  defp listed({:@, _, [{:parts, _, [list]}]}) do
    if is_list(list) and Enum.all?(list, &is_binary/1),
      do: list,
      else:
        raise(
          ArgumentError,
          "HubParts' @parts is not a list of file names: #{Macro.to_string(list)}"
        )
  end

  defp listed(_), do: nil

  @doc """
  Compiles `script` (priv/hub/hub.exs) and its parts. `{:ok, [{module, beam}]}`, the modules
  also loaded in this VM; or `{:error, text}`: a listed part is missing, the last line is not
  the one bin/hub runs, a compile error, any warning, or no HubCli.

  Options: `:as`, the folder name the files are compiled under (default: script's own).
  """
  def compile(script, opts \\ []) do
    dir = Path.dirname(script)
    as = Keyword.get(opts, :as, dir)
    name = Path.join(as, Path.basename(script))
    source = script |> File.read!() |> String.trim_trailing()

    with :ok <- last_line(source, name),
         {:ok, parts} <- listed_parts(source, name),
         :ok <- present(parts, dir, name) do
      files = [
        {script, name, @run} | Enum.map(parts, &{Path.join(dir, &1), Path.join(as, &1), ""})
      ]

      in_tmp(&parallel(files, &1, name))
    end
  end

  defp listed_parts(source, name) do
    {:ok, parts(source)}
  rescue
    e in ArgumentError -> {:error, "#{name}: #{Exception.message(e)}"}
  end

  defp last_line(source, name) do
    if String.ends_with?(source, @run),
      do: :ok,
      else: {:error, "#{name} does not end with the line that runs it: #{inspect(@run)}"}
  end

  defp present(parts, dir, name) do
    case Enum.reject(parts, &File.regular?(Path.join(dir, &1))) do
      [] ->
        :ok

      missing ->
        {:error,
         "#{name} lists #{Enum.join(missing, ", ")}, which #{if match?([_], missing), do: "is", else: "are"} not there"}
    end
  end

  # one small driver file per client file: it compiles that file's text under its name; the
  # drivers define no module of their own
  defp parallel(files, tmp, name) do
    drivers =
      files
      |> Enum.with_index()
      |> Enum.map(fn {{real, as_name, strip}, i} ->
        driver = Path.join(tmp, "compile-#{i}.exs")

        File.write!(driver, """
        source = #{inspect(real)} |> File.read!() |> String.trim_trailing()
        compile = fn -> Code.compile_string(String.replace_suffix(source, #{inspect(strip)}, ""), #{inspect(as_name)}) end
        {raised, found} =
          Code.with_diagnostics(fn ->
            try do
              compile.()
              nil
            rescue
              e -> Exception.format(:error, e, __STACKTRACE__)
            end
          end)

        File.write!(#{inspect(driver <> ".diagnostics")}, :erlang.term_to_binary({found, raised}))
        """)

        driver
      end)

    out = Path.join(tmp, "ebin")
    File.mkdir_p!(out)

    result = Kernel.ParallelCompiler.compile_to_path(drivers, out, return_diagnostics: true)

    # a driver's own compile keeps its diagnostics (none printed); the checks between files
    # come back from the parallel compile
    kept =
      for driver <- drivers do
        case File.read(driver <> ".diagnostics") do
          # written by the driver above, in a folder only this user can write (`in_tmp/1`);
          # :safe all the same: no new atoms or external funs from it
          {:ok, data} -> :erlang.binary_to_term(data, [:safe])
          # a driver that did not get as far as writing it: what it found is not known
          {:error, _} -> {[], "the compile of #{driver} did not finish"}
        end
      end

    found = Enum.flat_map(kept, &elem(&1, 0))
    raised = for {_, why} <- kept, why, do: why

    case result do
      {:ok, _, _} when raised != [] ->
        errors = Enum.filter(found, &(&1.severity == :error))

        {:error,
         "#{name} does not compile:\n" <>
           Enum.join(if(errors == [], do: raised, else: Enum.map(errors, &diagnostic/1)), "\n")}

      {:ok, modules, %{compile_warnings: compile, runtime_warnings: runtime}} ->
        warnings = Enum.filter(found, &(&1.severity == :warning)) ++ compile ++ runtime

        cond do
          warnings != [] ->
            {:error,
             "#{name} compiles with warnings:\n" <> Enum.map_join(warnings, "\n", &diagnostic/1)}

          HubCli not in modules ->
            {:error, "#{name} compiled without HubCli, the module bin/hub runs"}

          true ->
            beams = Enum.map(modules, &{&1, File.read!(Path.join(out, "#{&1}.beam"))})

            # a compile to a folder loads a module only when another needs it while compiling;
            # the folder goes, so the rest are loaded here, from no file (as a script's are)
            for {module, beam} <- beams,
                :code.is_loaded(module) == false,
                do: {:module, ^module} = :code.load_binary(module, ~c"", beam)

            {:ok, beams}
        end

      {:error, errors, %{compile_warnings: compile, runtime_warnings: runtime}} ->
        {:error,
         "#{name} does not compile:\n" <>
           Enum.join(
             Enum.map(found ++ errors ++ compile ++ runtime, &diagnostic/1) ++ raised,
             "\n"
           )}
    end
  end

  defp diagnostic(d), do: "#{d.file}:#{inspect(d.position)}: #{d.message}"

  # A new folder of this user's own, never one that was there: under a shared tmp (Linux's
  # /tmp) a folder another user made first at a guessable name would let that user swap the
  # driver files this build compiles. A random part, `File.mkdir/1` (which fails on a folder
  # that exists, where `mkdir_p` takes it) and 0700 before anything is written in it. Under a
  # umask that lets others write (000) they could for the moment before the chmod: anything
  # found in the folder after it stops the build.
  defp in_tmp(fun) do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "hubclient-#{System.pid()}-#{Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)}"
      )

    case File.mkdir(tmp) do
      :ok -> :ok
      {:error, why} -> raise File.Error, reason: why, action: "make directory", path: tmp
    end

    try do
      File.chmod!(tmp, 0o700)
      if File.ls!(tmp) != [], do: raise("#{tmp} was written to by someone else as it was made")
      fun.(tmp)
    after
      File.rm_rf!(tmp)
    end
  end
end
