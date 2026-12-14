# Run by test_helper.exs in a VM of its own: compiles the client (priv/hub/hub.exs and the part
# files it lists, the way the release does: rel/hub_client_compile.exs) into EBIN, and writes
# STUB, a script that runs them with the client's own last line. Compiling the client takes
# about 2 s, and the suite starts it hundreds of times. The files are compiled under their own
# folder, so __DIR__ and __ENV__.file are the script's. A warning fails the build: in the
# script, it would land in every client's output.
[script, ebin, stub] = System.argv()
Code.require_file("../../rel/hub_client_compile.exs", __DIR__)

case HubClientCompile.compile(script) do
  {:ok, modules} ->
    for {module, beam} <- modules, do: File.write!(Path.join(ebin, "#{module}.beam"), beam)
    File.write!(stub, "Code.prepend_path(#{inspect(ebin)})\n#{HubClientCompile.run_line()}\n")

  {:error, why} ->
    IO.puts(:stderr, why)
    System.halt(1)
end
