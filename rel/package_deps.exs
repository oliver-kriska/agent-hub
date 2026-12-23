# Only rel/package.sh uses this copy. Map.keys/1 can follow atom creation order, so
# deterministic compiler options alone cannot stabilize the list in Oban.Testing.
[dest] = System.argv()
version = "2.24.3"
file = "oban/lib/oban/testing.ex"
sha = "48b4ae6373423b59d314ac799770329af33102d499ffc48c75701cf87b099320"

refuse = fn reason ->
  IO.puts(:stderr, """
  package.sh: cannot apply the Oban #{version} reproducibility patch: #{reason}.
  Check whether upstream sorted @conf_keys. If so, remove the patch and its notice;
  otherwise review the source and renew the version and SHA-256 in rel/package_deps.exs.
  """)

  System.halt(1)
end

unless match?({:hex, :oban, ^version, _, _, _, _, _}, Mix.Dep.Lock.read("mix.lock")[:oban]) do
  refuse.("unexpected Oban version in mix.lock")
end

with {:ok, source} <- File.read(Path.join("deps", file)),
     ^sha <- Base.encode16(:crypto.hash(:sha256, source), case: :lower),
     [before, after_keys] <- String.split(source, "             |> Map.keys()\n") do
  File.mkdir!(dest)
  File.cp_r!("deps", dest, dereference_symlinks: true)

  File.write!(Path.join(dest, file), [
    before,
    "             |> Map.keys()\n",
    "             |> Enum.sort() # Modified by agent-hub for reproducible releases.\n",
    after_keys
  ])

  IO.puts("package.sh: patched Oban #{version} #{file} in the release copy: sorted @conf_keys")
else
  _ -> refuse.("expected deps/#{file} with SHA-256 #{sha} and one Map.keys() step")
end
