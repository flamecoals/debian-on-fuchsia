#!/usr/bin/env bash
# Brings the Fuchsia checkout up to date (optionally pinned to an integration
# commit), applies this repo's patches, builds the graphical Debian Starnix
# container image, builds Fuchsia, and exports a zip for a plain QEMU and
# (optionally) an emulator bundle, following
# https://fuchsia.dev/fuchsia-src/get-started/build_fuchsia
#
# Runs as root; the Fuchsia build itself runs as the unprivileged build user.
# Expects this repo's patches/, rootfs/, scripts/ and emulator/ in $REPO_DIR.
#
# Environment:
#   ARCH                  x64 or arm64: the Debian image's architecture. It
#                         must match the board in FX_SET_ARGS, which reads the
#                         image from //local/debian_$ARCH.tar. arm64 builds the
#                         Debian image with qemu-user.
#   FX_SET_ARGS           arguments to `fx set` (PRODUCT.BOARD and flags)
#   EXPORT_PATH           emulator bundle to write (default for x64:
#                         /tmp/fuchsia-emulator-x64.tar.zst; arm64 has none);
#                         empty to skip it
#   EXPORT_QEMU_ZIP_PATH  QEMU zip to write (default:
#                         /tmp/fuchsia-qemu-$ARCH.zip)
set -eo pipefail

FUCHSIA_USER="${FUCHSIA_USER:-fuchsia}"
INTEGRATION_REVISION="${INTEGRATION_REVISION-}"
FX_SET_ARGS="${FX_SET_ARGS:?}"
ARCH="${ARCH:?ARCH must be x64 or arm64}"
REPO_DIR="${REPO_DIR:-/tmp/debian-on-fuchsia}"
ROOTFS_SUITE="${ROOTFS_SUITE:-bookworm}"

case "$ARCH" in
  x64) debian_arch=amd64 ;;
  arm64) debian_arch=arm64 ;;
  *) echo "ARCH must be x64 or arm64, not '$ARCH'" >&2; exit 1 ;;
esac
# The emulator bundle (run-emulator.sh, AEMU) is x64 only.
if [[ "$ARCH" == x64 ]]; then
  EXPORT_PATH="${EXPORT_PATH-/tmp/fuchsia-emulator-x64.tar.zst}"
else
  EXPORT_PATH="${EXPORT_PATH-}"
fi
EXPORT_QEMU_ZIP_PATH="${EXPORT_QEMU_ZIP_PATH:-/tmp/fuchsia-qemu-$ARCH.zip}"
debian_tar="debian_$ARCH.tar"

# 1. Debian root filesystem for the Starnix container. mmdebstrap runs in root
#    mode here, so it needs neither Docker nor user namespaces.
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends mmdebstrap zstd python3 zip
if [[ "$debian_arch" != "$(dpkg --print-architecture)" ]]; then
  # mmdebstrap runs the image's maintainer scripts and rootfs/hooks in a
  # chroot, so a foreign image needs qemu-user registered with binfmt_misc,
  # with the F flag so the interpreter works inside the chroot. mmdebstrap
  # checks that with arch-test.
  apt-get install -y --no-install-recommends qemu-user-static binfmt-support arch-test
  binfmt=/proc/sys/fs/binfmt_misc
  # In a container (packer/local-*), binfmt_misc may not be mounted, and
  # systemd isn't there to register the interpreters. Rootless containers on
  # Linux 6.7 or newer get their own binfmt_misc instance.
  [[ -e "$binfmt/register" ]] || mount -t binfmt_misc binfmt_misc "$binfmt"
  qemu_arch="$(case "$debian_arch" in arm64) echo aarch64 ;; esac)"
  if [[ ! -e "$binfmt/qemu-$qemu_arch" ]]; then
    update-binfmts --enable "qemu-$qemu_arch" 2>/dev/null || true
  fi
  if [[ ! -e "$binfmt/qemu-$qemu_arch" ]]; then
    conf="$(ls /usr/lib/binfmt.d/qemu-"$qemu_arch".conf 2>/dev/null || true)"
    [[ -n "$conf" ]] && grep -v '^#' "$conf" | head -1 > "$binfmt/register"
  fi
  cat "$binfmt/qemu-$qemu_arch"
fi
rm -rf /var/lib/apt/lists/*
chmod -R a+rX "$REPO_DIR"
ARCH="$ARCH" SUITE="$ROOTFS_SUITE" \
  "$REPO_DIR/rootfs/build-rootfs.sh" "/tmp/$debian_tar"
chown "$FUCHSIA_USER:" "/tmp/$debian_tar"
for f in "$EXPORT_PATH" "$EXPORT_QEMU_ZIP_PATH"; do
  [[ -n "$f" ]] || continue
  touch "$f"
  chown "$FUCHSIA_USER:" "$f"
done

# 2-4. Sync, patch, build and export as the build user.
runuser -l "$FUCHSIA_USER" -c "DEBIAN_TAR='$debian_tar' FX_SET_ARGS='$FX_SET_ARGS' INTEGRATION_REVISION='$INTEGRATION_REVISION' REPO_DIR='$REPO_DIR' EXPORT_PATH='$EXPORT_PATH' EXPORT_QEMU_ZIP_PATH='$EXPORT_QEMU_ZIP_PATH' bash -s" <<'EOF'
set -eo pipefail

cd ~/fuchsia

jiri_update_retry() {
  local attempt
  for attempt in 1 2 3 4; do
    if jiri -j=6 update -fetch-packages-timeout=120 -hook-timeout=24 "$@"; then
      return 0
    fi
    echo "jiri update attempt $attempt failed; retrying in $((attempt * 60))s..." >&2
    sleep $((attempt * 60))
  done
  return 1
}

# Pin to INTEGRATION_REVISION when set, so the checkout can be reproduced;
# otherwise follow the latest integration commit.
if [[ -n "$INTEGRATION_REVISION" ]]; then
  if [[ "$(git -C integration rev-parse HEAD)" != "$INTEGRATION_REVISION" ]]; then
    git -C integration fetch --quiet origin
    git -C integration checkout --quiet --detach "$INTEGRATION_REVISION"
    jiri_update_retry -local-manifest-project=integration
  fi
else
  jiri_update_retry
fi
echo "integration revision: $(git -C integration rev-parse HEAD)"
echo "fuchsia revision: $(git rev-parse HEAD)"

# Apply the patches on a local branch; `git am` keeps each patch's author.
git checkout --quiet -B debian-gui
git -c user.name="debian-on-fuchsia" -c user.email="debian-on-fuchsia@localhost" \
  am --3way "$REPO_DIR"/patches/*.patch
git log --oneline -n "$(ls "$REPO_DIR"/patches/*.patch | wc -l)"

# The container image and an assembly override that puts it in the base image.
mkdir -p local
mv "/tmp/$DEBIAN_TAR" "local/$DEBIAN_TAR"
cat > local/BUILD.gn <<'GN'
import("//build/assembly/developer_overrides.gni")

assembly_developer_overrides("debian_gui") {
  base_packages = [ "//src/starnix/containers/stardev:pkg" ]

  # Scenic needs a Vulkan driver, and QEMU's virtio-gpu has none: use
  # lavapipe (Mesa's CPU Vulkan). It's the default on x64 eng builds already;
  # arm64 builds default to GPU (Magma) drivers only.
  platform = {
    graphics = {
      vulkan_icd = {
        allow_lavapipe = true
      }
    }
  }
}
GN

# Word-split on purpose: FX_SET_ARGS holds PRODUCT.BOARD plus flags.
fx set $FX_SET_ARGS

# Sample the VM's memory use every 5 seconds during `fx build` and report the
# peak, to size machines with less memory. "Used" is MemTotal - MemAvailable,
# so it leaves out page cache the kernel can drop. The peak grows with the
# number of parallel jobs, which defaults to about the number of vCPUs.
mem_peak_file="$(mktemp)"
echo 0 > "$mem_peak_file"
(
  peak=0
  while sleep 5; do
    used=$(awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} END {print t-a}' /proc/meminfo)
    if (( used > peak )); then
      peak=$used
      echo "$peak" > "$mem_peak_file"
    fi
  done
) > /dev/null 2>&1 &
mem_sampler=$!
trap 'kill "$mem_sampler" 2> /dev/null || true' EXIT
build_start=$SECONDS

fx build

kill "$mem_sampler" 2> /dev/null || true
awk -v peak="$(cat "$mem_peak_file")" -v cpus="$(nproc)" -v secs="$((SECONDS - build_start))" \
  '/^MemTotal:/ {printf "fx build: %d min %d s on %d vCPUs; peak memory used %.1f GiB of %.1f GiB\n", secs/60, secs%60, cpus, peak/1048576, $2/1048576}' \
  /proc/meminfo

if [[ -n "$EXPORT_PATH" ]]; then
  "$REPO_DIR/scripts/export-emulator.sh" "$EXPORT_PATH"
fi
"$REPO_DIR/scripts/export-qemu-zip.sh" "$EXPORT_QEMU_ZIP_PATH"
EOF
