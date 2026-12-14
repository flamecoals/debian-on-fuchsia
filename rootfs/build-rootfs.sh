#!/usr/bin/env bash
# Builds a stock Debian root filesystem for the Starnix `stardev` container and
# wraps it as a minimal `docker save` archive, which is what
# //src/starnix/containers/stardev (stardev_path) consumes.
#
# Needs no Docker. As root, mmdebstrap runs in `root` mode; otherwise in
# `unshare` mode, which needs the `uidmap` package and subordinate IDs:
#   sudo apt install mmdebstrap uidmap
#   sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 $USER
#
#   rootfs/build-rootfs.sh [OUTPUT]   # default: debian_$ARCH.tar, e.g. debian_x64.tar
#
# Environment:
#   ARCH        x64 or arm64 (default: x64; Debian calls x64 amd64, which is
#               accepted too). A foreign architecture needs qemu-user-static
#               with binfmt_misc on the build host
#               (sudo apt install qemu-user-static).
#   SUITE       Debian suite (default: bookworm)
#   MIRROR      Debian mirror (default: http://deb.debian.org/debian)
#   MMDEBSTRAP  mmdebstrap binary (default: mmdebstrap from PATH)
#   EXTRA_PACKAGES  Space-separated packages to add.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
case "${ARCH:-x64}" in
  x64|amd64) ARCH=x64; arch=amd64 ;;
  arm64) arch=arm64 ;;
  *) echo "ARCH must be x64 or arm64, not '$ARCH'" >&2; exit 1 ;;
esac
out="$(realpath -m "${1:-debian_$ARCH.tar}")"
suite="${SUITE:-bookworm}"
mirror="${MIRROR:-http://deb.debian.org/debian}"
mmdebstrap="${MMDEBSTRAP:-mmdebstrap}"

# Xorg on the Starnix framebuffer (/dev/fb0) with evdev input, a window manager
# and a terminal, with a scalable font and cursor theme for the 2x (HiDPI)
# display; an SSH server; and PulseAudio, whose sound Fuchsia plays (see
# overlay/etc/pulse/system.pa). systemd (PID 1) and everything else come from
# Debian's default package set.
packages=(
  xserver-xorg-core
  xserver-xorg-video-fbdev
  xserver-xorg-input-evdev
  x11-xserver-utils
  xinit
  fluxbox
  xterm
  fonts-dejavu-core
  dmz-cursor-theme
  ca-certificates
  iproute2
  procps
  sudo
  openssh-server
  pulseaudio
  pulseaudio-utils
  libasound2-plugins
  ${EXTRA_PACKAGES:-}
)

if [[ "$(id -u)" == 0 ]]; then mode=root; else mode=unshare; fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Files added on top of Debian, owned by root inside the image.
# Only regular files, so existing directories keep Debian's ownership and modes.
(cd "$here/overlay" && find . -type f -print0 | tar --null --files-from=- \
  --owner=0 --group=0 --numeric-owner --mode=u+rw,go+rX,go-w -cf "$work/overlay.tar")
# Configuration script run inside the image at the end (not kept in it).
tar -C "$here/hooks" --owner=0 --group=0 --numeric-owner -cf "$work/hooks.tar" configure.sh

extra_mmdebstrap_args=()
if [[ "$(uname -r)" == *starnix* ]]; then
  extra_mmdebstrap_args+=(--aptopt='APT::Sandbox::User "root"')
fi

echo "Building Debian $suite $arch rootfs (mode: $mode)..."
"$mmdebstrap" \
  --mode="$mode" \
  --variant=important \
  --architectures="$arch" \
  --skip=output/dev \
  --include="$(IFS=,; echo "${packages[*]}")" \
  "${extra_mmdebstrap_args[@]}" \
  --customize-hook="tar-in '$work/overlay.tar' /" \
  --customize-hook="tar-in '$work/hooks.tar' /tmp" \
  --customize-hook='chroot "$1" sh /tmp/configure.sh && rm "$1"/tmp/configure.sh' \
  --customize-hook='rm -f "$1"/etc/machine-id; touch "$1"/etc/machine-id' \
  --customize-hook='rm -rf "$1"/var/lib/apt/lists/* "$1"/var/cache/apt/*.bin' \
  "$suite" "$work/layer0.tar" "$mirror"

# Wrap as a `docker save` archive: manifest.json + image config + one layer.
python3 - "$work" "$arch" <<'EOF'
import json, sys
work, arch = sys.argv[1:]
config = {
    "architecture": arch,
    "os": "linux",
    "config": {
        "Cmd": ["/sbin/init", "--log-target=kmsg"],
        "Env": ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"],
    },
    "rootfs": {"type": "layers", "diff_ids": []},
}
json.dump(config, open(f"{work}/config.json", "w"))
json.dump([{"Config": "config.json", "RepoTags": ["debian-upstream-gui:latest"],
            "Layers": ["layer0.tar"]}], open(f"{work}/manifest.json", "w"))
EOF
tar -C "$work" -cf "$out" manifest.json config.json layer0.tar
echo "Wrote $out ($(du -h "$out" | cut -f1))"
