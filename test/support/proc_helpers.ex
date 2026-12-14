defmodule Hub.Test.ProcHelpers do
  @moduledoc false

  @doc "Running and not a zombie (a killed child its shell has not reaped yet)."
  def alive?(pid) do
    case System.cmd("/bin/ps", ["-o", "stat=", "-p", "#{pid}"], stderr_to_stdout: true) do
      {stat, 0} -> not String.starts_with?(String.trim(stat), "Z")
      _ -> false
    end
  end
end
