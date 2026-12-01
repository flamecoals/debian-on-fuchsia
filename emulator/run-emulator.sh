#!/usr/bin/env bash
# Runs the exported Fuchsia emulator bundle (see BUILD_INFO.txt) on Linux x64.
#
#   ./run-emulator.sh start [ffx emu start flags]   boot (window with KVM)
#   ./run-emulator.sh stop
#   ./run-emulator.sh screenshot [FILE.png]
#   ./run-emulator.sh console [CMD...]   shell in the Debian container
#   ./run-emulator.sh ffx ARGS...        any other ffx command
#
# ffx runs isolated (state in ./.ffx), so it doesn't touch an existing ffx
# setup. With a usable /dev/kvm the default engine (AEMU) is used; without it,
# QEMU with software emulation, which is much slower but works.
#
# Environment:
#   SSH_PORT  forward this host port to the container's SSH server (port
#             2222), e.g. SSH_PORT=2222, then: ssh -p 2222 debian@localhost.
#             Off by default: ffx forwards ports on all of the host's network
#             interfaces, and the user's password is the well-known "debian".
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
name="${EMU_NAME:-fuchsia-debian}"
isolate="$here/.ffx"
mkdir -p "$isolate"

ffx() {
  "$here/host-tools/ffx" --isolate-dir "$isolate" "$@"
}

configure() {
  ffx config set ffx.subtool-search-paths "[\"$here/host-tools\"]" >/dev/null
  ffx config set sdk.overrides.qemu_internal "$here/qemu/bin/qemu-system-x86_64" >/dev/null
  ffx config set sdk.overrides.aemu_internal "$here/aemu/emulator" >/dev/null
  ffx config set sdk.overrides.uefi_internal_x64 "$here/edk2/OVMF_CODE.fd" >/dev/null
  ffx config set sdk.overrides.zbi "$here/host-tools/zbi" >/dev/null
  ffx config set sdk.overrides.fvm "$here/host-tools/fvm" >/dev/null
}

has_kvm() {
  [[ -r /dev/kvm && -w /dev/kvm ]] && grep -qE '\b(vmx|svm)\b' /proc/cpuinfo
}

# The product's virtual device has a touchscreen as its pointing device and a
# portrait 720x1200 display. Derive one with a mouse instead (QEMU:
# virtio-mouse-pci, AEMU: VirtioMouse), which Starnix exposes to the container
# as an evdev mouse that Xorg uses, and a 2560x1440 display (the desktop is
# set up for 2x HiDPI scaling).
mouse_device() {
  local vd="$here/product_bundle/virtual_devices"
  local src
  src="$vd/$(sed -n 's/.*"recommended":"\([^"]*\)".*/\1/p' "$vd/manifest.json").json"
  sed -e 's/"pointing_device":"[a-z]*"/"pointing_device":"mouse"/' \
    -e 's/"window_size":{[^}]*}/"window_size":{"height":1440,"width":2560,"units":"pixels"}/' \
    "$src" > "$isolate/mouse_device.json"
  # A port name for the container's SSH server, for --port-map.
  if [[ -n "${SSH_PORT:-}" ]]; then
    sed -i 's/"ports":{/"ports":{"debian-ssh":2222,/' "$isolate/mouse_device.json"
  fi
  echo "$isolate/mouse_device.json"
}

cmd="${1:-start}"
shift || true
case "$cmd" in
  start)
    configure
    set -- --device "$(mouse_device)" "$@"
    if [[ -n "${SSH_PORT:-}" ]]; then
      set -- --port-map "debian-ssh:$SSH_PORT" "$@"
    fi
    if has_kvm; then
      echo "KVM available: starting AEMU."
      ffx emu start "$here/product_bundle" --name "$name" --net user "$@"
    else
      echo "No usable /dev/kvm: starting QEMU with software emulation (slow)."
      # QEMU's TCG cannot run the default Haswell CPU model through the boot
      # shim; the `max` model works.
      echo '{"args": ["-cpu", "max"]}' > "$isolate/tcg.json"
      ffx emu start "$here/product_bundle" --name "$name" --net user \
        --engine qemu --accel none --headless --dev-config "$isolate/tcg.json" \
        --startup-timeout 1800 "$@"
      echo "Headless: use './run-emulator.sh screenshot' to see the display."
    fi
    ;;
  stop)
    ffx emu stop "$name"
    ;;
  screenshot)
    file="$(realpath -m "${1:-screenshot.png}")"
    tmp="$(mktemp -d)"
    ffx -t "$name" target screenshot -d "$tmp" --format png >/dev/null
    # Xorg writes XRGB pixels with a zero X byte; make alpha opaque so viewers
    # don't show the screenshot as blank.
    "$here/opaque-png.py" "$tmp/screenshot.png" "$file"
    rm -rf "$tmp"
    echo "Wrote $file"
    ;;
  console)
    ffx -t "$name" starnix console -m core/session-manager/session:session/container \
      "${@:-/bin/bash}"
    ;;
  ffx)
    ffx "$@"
    ;;
  *)
    sed -n '2,13p' "$0"
    exit 1
    ;;
esac
