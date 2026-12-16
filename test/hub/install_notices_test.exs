defmodule Hub.InstallNoticesTest do
  # rel/install-notices.sh: whether a release may ship, by its list of apps, its native files
  # and the notices rel/notices names. The script reads rel/notices beside itself, so it runs
  # as a copy in a made-up checkout against a made-up release; no build needed. The native
  # files are a time-zone dataset (priv/release_ets/*.ets) and one Mach-O or ELF file copied from
  # /usr/bin/true.
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @script Path.expand("../../rel/install-notices.sh", __DIR__)
  @linux :os.type() == {:unix, :linux}
  @target if match?(~c"x86_64" ++ _, :erlang.system_info(:system_architecture)),
            do: "linux-x86_64",
            else: "linux-arm64"

  setup %{tmp_dir: tmp} do
    checkout = Path.join(tmp, "checkout")
    notices = Path.join(checkout, "rel/notices")
    File.mkdir_p!(notices)
    File.cp!(@script, Path.join(checkout, "rel/install-notices.sh"))

    write!(Path.join(notices, "components.tsv"), """
    # Release directory\tDistributed text(s)\tSource\tAttribution
    erts-1.0\totp/LICENSE.txt\tOTP\tthe runtime
    lib/kernel-2.0\totp/LICENSE.txt\tOTP\tkernel
    lib/tz-3.0\ttz/LICENSE deps/tz/LICENSE.md\ttz\tthe time zones
    """)

    inventory =
      if @linux do
        File.write!(
          Path.join(notices, "components.tsv"),
          "lib/crypto-1.0\topenssl/LICENSE.txt openssl/AUTHORS.md\tMac\tOpenSSL\n",
          [:append]
        )

        linux = Path.join(notices, @target)

        write!(Path.join(linux, "runtime.tsv"), """
        erts-1.0\t#{@target}/zlib.txt\tOTP\tzlib
        lib/crypto-1.0\t#{@target}/libssl3-copyright\tDebian\tlibcrypto
        """)

        write!(Path.join(linux, "zlib.txt"), "zlib\n")
        write!(Path.join(linux, "libssl3-copyright"), "libcrypto\n")
        linux
      else
        notices
      end

    write!(Path.join(inventory, "README.md"), "notices\n")
    write!(Path.join(notices, "otp/LICENSE.txt"), "otp text\n")
    write!(Path.join(notices, "tz/LICENSE"), "tz text\n")
    write!(Path.join(checkout, "deps/tz/LICENSE.md"), "tz from hex\n")

    rel = Path.join(tmp, "release")
    if @linux, do: File.mkdir_p!(Path.join(rel, "lib/crypto-1.0"))
    File.mkdir_p!(Path.join(rel, "erts-1.0/bin"))
    File.cp!("/usr/bin/true", Path.join(rel, "erts-1.0/bin/beam"))
    write!(Path.join(rel, "lib/kernel-2.0/ebin/kernel.app"), "{application, kernel, []}.\n")
    write!(Path.join(rel, "lib/tz-3.0/priv/release_ets/2026a.ets"), "zones\n")
    # the hub's own app needs no row
    write!(Path.join(rel, "lib/hub-0.1.0/ebin/hub.app"), "{application, hub, []}.\n")

    sums =
      for path <- ["erts-1.0/bin/beam", "lib/tz-3.0/priv/release_ets/2026a.ets"] do
        hex = Base.encode16(:crypto.hash(:sha256, File.read!(Path.join(rel, path))), case: :lower)
        "#{hex}  #{path}\n"
      end

    write!(Path.join(inventory, "native.sha256"), Enum.join(sums))
    %{checkout: checkout, notices: notices, inventory: inventory, rel: rel, tmp: tmp}
  end

  defp write!(path, text) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  # {status, stdout, stderr}. Its scratch folder is mktemp's, outside the test's folder (macOS
  # mktemp -d does not follow TMPDIR); the script's trap removes it.
  defp install(ctx) do
    err = Path.join(ctx.tmp, "stderr")
    script = Path.join(ctx.checkout, "rel/install-notices.sh")

    {out, status} =
      System.cmd("sh", ["-c", ~s(exec sh "$0" "$@" 2>"$ERR"), script, ctx.rel],
        env: [{"ERR", err}]
      )

    {status, out, File.read!(err)}
  end

  defp refused(ctx, line) do
    assert {1, out, err} = install(ctx)
    assert err == "notices: #{line}\n"
    refute File.exists?(Path.join(ctx.rel, "THIRD-PARTY-NOTICES"))
    out
  end

  test "the good case: the texts, the README and the lists installed; one line", ctx do
    count = if @linux, do: 5, else: 3

    assert install(ctx) ==
             {0, "notices: installed THIRD-PARTY-NOTICES/README.md and #{count} upstream texts\n",
              ""}

    dest = Path.join(ctx.rel, "THIRD-PARTY-NOTICES")
    assert File.read!(Path.join(dest, "otp/LICENSE.txt")) == "otp text\n"
    assert File.read!(Path.join(dest, "tz/LICENSE")) == "tz text\n"
    # a deps/ text comes from the checkout's Hex package
    assert File.read!(Path.join(dest, "deps/tz/LICENSE.md")) == "tz from hex\n"

    for f <- ["README.md", "native.sha256"],
        do: assert(File.read!(Path.join(dest, f)) == File.read!(Path.join(ctx.inventory, f)))

    index = File.read!(Path.join(dest, "components.tsv"))

    if @linux do
      refute index =~ "openssl/"
      assert index =~ File.read!(Path.join(ctx.inventory, "runtime.tsv"))
      assert File.read!(Path.join(dest, "#{@target}/libssl3-copyright")) == "libcrypto\n"
      assert File.read!(Path.join(dest, "#{@target}/zlib.txt")) == "zlib\n"
    else
      assert index == File.read!(Path.join(ctx.notices, "components.tsv"))
    end

    # a second run refuses: the release is no longer fresh
    assert {1, "", "notices: THIRD-PARTY-NOTICES already exists; use a fresh release\n"} =
             install(ctx)
  end

  if @linux do
    test "a missing embedded zlib row fails even though ERTS still has its own row", ctx do
      file = Path.join(ctx.inventory, "runtime.tsv")
      File.write!(file, File.stream!(file) |> Enum.reject(&String.contains?(&1, "zlib")))
      assert refused(ctx, "missing Linux notice entry: #{@target}/zlib.txt") == ""
    end
  end

  test "a notice named by components.tsv that is missing, or empty", ctx do
    File.rm!(Path.join(ctx.notices, "tz/LICENSE"))
    assert refused(ctx, "missing or empty notice: tz/LICENSE") == ""

    write!(Path.join(ctx.notices, "tz/LICENSE"), "")
    assert refused(ctx, "missing or empty notice: tz/LICENSE") == ""

    File.rm!(Path.join(ctx.checkout, "deps/tz/LICENSE.md"))
    write!(Path.join(ctx.notices, "tz/LICENSE"), "tz text\n")
    assert refused(ctx, "missing or empty notice: deps/tz/LICENSE.md") == ""
  end

  test "a native file that differs from native.sha256, or a new one", ctx do
    write!(Path.join(ctx.rel, "lib/tz-3.0/priv/release_ets/2026a.ets"), "other zones\n")
    out = refused(ctx, "native code or data changed; review rel/notices")
    # the difference itself is on stdout
    assert out =~ ~r|^\+[0-9a-f]{64}  lib/tz-3.0/priv/release_ets/2026a\.ets$|m

    write!(Path.join(ctx.rel, "lib/tz-3.0/priv/release_ets/2026a.ets"), "zones\n")
    File.mkdir_p!(Path.join(ctx.rel, "lib/kernel-2.0/priv"))
    File.cp!("/usr/bin/true", Path.join(ctx.rel, "lib/kernel-2.0/priv/lib.so"))
    out = refused(ctx, "native code or data changed; review rel/notices")
    assert out =~ ~r|^\+[0-9a-f]{64}  lib/kernel-2.0/priv/lib\.so$|m

    File.rm!(Path.join(ctx.rel, "lib/kernel-2.0/priv/lib.so"))
    write!(Path.join(ctx.rel, "lib/tz-3.0/priv/release_ets/2026b.ets"), "new zones\n")
    out = refused(ctx, "native code or data changed; review rel/notices")
    assert out =~ ~r|^\+[0-9a-f]{64}  lib/tz-3.0/priv/release_ets/2026b\.ets$|m

    File.rm!(Path.join(ctx.rel, "lib/tz-3.0/priv/release_ets/2026b.ets"))
    File.rm!(Path.join(ctx.rel, "erts-1.0/bin/beam"))
    out = refused(ctx, "native code or data changed; review rel/notices")
    assert out =~ ~r|^-[0-9a-f]{64}  erts-1\.0/bin/beam$|m
  end

  test "an app added to or missing from the release", ctx do
    write!(Path.join(ctx.rel, "lib/newdep-1.0/ebin/newdep.app"), "{application, newdep, []}.\n")
    assert refused(ctx, "release inventory changed; review rel/notices") =~ "+lib/newdep-1.0"

    File.rm_rf!(Path.join(ctx.rel, "lib/newdep-1.0"))
    # a hub- folder without hub.app is not the hub's own app
    File.rm!(Path.join(ctx.rel, "lib/hub-0.1.0/ebin/hub.app"))
    assert refused(ctx, "release inventory changed; review rel/notices") =~ "+lib/hub-0.1.0"

    write!(Path.join(ctx.rel, "lib/hub-0.1.0/ebin/hub.app"), "{application, hub, []}.\n")
    File.rm_rf!(Path.join(ctx.rel, "lib/kernel-2.0"))
    assert refused(ctx, "release inventory changed; review rel/notices") =~ "-lib/kernel-2.0"
  end

  test "no RELEASE_DIR: the usage, nothing done", ctx do
    script = Path.join(ctx.checkout, "rel/install-notices.sh")
    {out, status} = System.cmd("sh", [script], stderr_to_stdout: true)
    assert status != 0
    assert out =~ "usage: rel/install-notices.sh RELEASE_DIR"
  end
end
