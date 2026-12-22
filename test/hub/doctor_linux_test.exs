defmodule Hub.DoctorLinuxTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  test "a missing system perl is a warning", %{tmp_dir: dir} do
    assert %{id: "linux.perl", status: :warn, fix: "install perl"} =
             Hub.Doctor.linux_perl(Path.join(dir, "missing"))
  end

  test "hubd stop needs both pidfd constants from syscall.ph, not just a perl executable", %{
    tmp_dir: dir
  } do
    # Run the actual probe with a local syscall.ph, independent of the host's headers.
    perl = Path.join(dir, "perl")

    File.write!(perl, """
    #!/bin/sh
    exec #{Hub.AgentProc.system_tool("perl")} -I"${0%/*}" "$@"
    """)

    File.chmod!(perl, 0o700)

    header = Path.join(dir, "syscall.ph")
    open = "sub SYS_pidfd_open { 1 }"
    signal = "sub SYS_pidfd_send_signal { 2 }"

    for body <- ["die 'private diagnostic';", open, signal] do
      File.write!(header, body <> "\n1;\n")

      assert %{id: "linux.perl", status: :warn, found: found, fix: fix} =
               Hub.Doctor.linux_perl(perl)

      assert found =~ "syscall.ph"
      refute found =~ "private diagnostic"
      assert fix =~ "install perl"
    end

    File.write!(header, "#{open}\n#{signal}\ndie unless ${^TAINT};\n1;\n")
    assert %{status: :ok, found: ^perl, fix: nil} = Hub.Doctor.linux_perl(perl)
  end
end
