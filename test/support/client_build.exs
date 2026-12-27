# Run by test_helper.exs in a VM of its own: compiles the client (priv/hub/hub.exs and the part
# files it lists, the way the release does: rel/hub_client_compile.exs) into EBIN, and writes
# STUB, a script that runs them with the client's own last line. Compiling the client takes
# about 2 s, and the suite starts it hundreds of times. The files are compiled under their own
# folder, so __DIR__ and __ENV__.file are the script's. A warning fails the build: in the
# script, it would land in every client's output.
# A client the suite starts gets a config folder of Claude Code's of its own (`HubIdle` reads a
# file there), unless its test names one: never that of whoever runs the suite.
[script, ebin, stub] = System.argv()
Code.require_file("../../rel/hub_client_compile.exs", __DIR__)

case HubClientCompile.compile(script) do
  {:ok, modules} ->
    for {module, beam} <- modules, do: File.write!(Path.join(ebin, "#{module}.beam"), beam)
    config = Path.join(Path.dirname(stub), "claude-config")

    File.write!(stub, """
    Code.prepend_path(#{inspect(ebin)})
    if System.get_env("CLAUDE_CONFIG_DIR") in [nil, ""], do: System.put_env("CLAUDE_CONFIG_DIR", #{inspect(config)})
    #{HubClientCompile.run_line()}
    """)

  {:error, why} ->
    IO.puts(:stderr, why)
    System.halt(1)
end
