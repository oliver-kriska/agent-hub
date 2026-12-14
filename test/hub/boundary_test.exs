defmodule Hub.BoundaryTest do
  # The hub is its own project: nothing under lib/ names a module of chief, the application
  # it was taken out of. A name is a dotted module name with a part `Chief` in it, also as
  # an atom (`:"Elixir.Chief.X"`), a multi-alias (`Chief.{A, B}`) and `Module.concat(Chief, …)`; the
  # word in prose is not. The mix task `hub.stop`
  # keeps its module until the release and its tasks are renamed.
  use ExUnit.Case, async: true

  @lib Path.expand("../../lib", __DIR__)
  @kept ~w()

  test "nothing under lib/ names a module of chief" do
    hits =
      for path <- Path.wildcard(Path.join(@lib, "**/*.{ex,exs}")),
          {line, n} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          [name] <-
            Regex.scan(
              ~r/(?<![A-Za-z0-9_])(?:[A-Z][A-Za-z0-9_]*\.)*Chief(?:\.(?:[A-Z][A-Za-z0-9_]*|\{))+|Module\.concat\(\[?Chief\b/,
              line
            ),
          name not in @kept,
          do: "lib/#{Path.relative_to(path, @lib)}:#{n}: #{name}"

    assert hits == [], "lib/ names chief's modules:\n" <> Enum.join(hits, "\n")
  end
end
