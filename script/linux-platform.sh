# shellcheck shell=sh
# Sourced by the three Docker entry points. Archive names use x86_64, Docker uses amd64.
arch=${LINUX_ARCH:-arm64}
vm_flags=
# shellcheck disable=SC2034
case $arch in
  arm64) platform=linux/arm64 ;;
  x86_64)
    platform=linux/amd64
    # A translated BEAM can fail before user_drv starts with two JIT mappings.
    # Only the builder and disposable containers need this, never a release.
    host=$(docker version --format '{{.Server.Arch}}')
    if [ "$host" = arm64 ]; then vm_flags='+JMsingle true'; fi
    ;;
  *) echo 'LINUX_ARCH must be arm64 or x86_64' >&2; exit 2 ;;
esac
