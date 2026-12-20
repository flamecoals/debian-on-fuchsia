#!/usr/bin/env bash
# Boots the Fuchsia image in this directory with a plain QEMU (no ffx), with a
# virtio-gpu display, virtio keyboard and virtio mouse. See README.txt.
#
#   ./run-qemu.sh [--headless] [--qmp SOCKET] [EXTRA QEMU ARGS...]
#
#   --headless     no window (-display none); look at the screen over QMP
#   --qmp SOCKET   QMP control socket at SOCKET (screendump, sendkey, quit)
#
# Environment:
#   QEMU    QEMU binary (default: qemu-system-x86_64 for the x64 image,
#           qemu-system-aarch64 for the arm64 image, from PATH)
#   ACCEL   kvm, hvf or tcg (default: kvm if /dev/kvm is usable and the
#           host has the image's architecture; hvf for the arm64 image on an
#           Apple Silicon Mac; else tcg, software emulation)
#   RES     display size, WIDTHxHEIGHT (default: 2560x1440; the desktop
#           draws at 2x scale, so smaller sizes show less of it)
#   DISPLAY_BACKEND  QEMU window backend (default: sdl, whose window can be
#           resized and scales the desktop to fit; gtk doesn't fit a 2560x1440
#           display on smaller screens). Ignored with --headless.
#   SMP     number of virtual CPUs (default: 4)
#   MEM     guest memory in MiB (default: 8192). On a host with 8 GB, use
#           less (e.g. 5120), leaving less room for browsers in the guest.
#   SSH_PORT  host port forwarded to the container's SSH server (default:
#           2222; listens on localhost only): ssh -p 2222 debian@localhost
#   AUDIO   QEMU audio backend for the emulated sound card: pa (PulseAudio
#           or PipeWire), pipewire, alsa, coreaudio, sdl, wav:FILE to record
#           to a file, or none for no sound card (default: coreaudio on
#           macOS; pa if a PulseAudio or PipeWire server is running; else
#           none)
#
# The boot log goes to the terminal; Ctrl-C there (or closing the window)
# stops the emulator. The disk image, fxfs.qcow2, keeps its changes between
# runs; unzip it again for a fresh one.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The boot shim in this directory says which architecture the image is for.
if [[ -f "$here/linux-arm64-boot-shim.bin" ]]; then
  arch=arm64
  shim="$here/linux-arm64-boot-shim.bin"
  qemu="${QEMU:-qemu-system-aarch64}"
  host_arch=aarch64
else
  arch=x64
  shim="$here/linux-x86-boot-shim.bin"
  qemu="${QEMU:-qemu-system-x86_64}"
  host_arch=x86_64
fi
res="${RES:-2560x1440}"
smp="${SMP:-4}"
mem="${MEM:-8192}"

display=()
backend="${DISPLAY_BACKEND:-sdl}"
# Fall back to QEMU's default window if this build lacks the backend.
if "$qemu" -display help 2>/dev/null | grep -qx "$backend"; then
  display=(-display "$backend")
elif [[ "$(uname -s)" == Darwin ]] && "$qemu" -display help 2>/dev/null | grep -qx cocoa; then
  # Homebrew's QEMU has no SDL; its Cocoa window can scale the desktop too.
  display=(-display cocoa,zoom-to-fit=on)
else
  echo "QEMU has no '$backend' display; using its default window." >&2
fi
qmp=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --headless) display=(-display none); shift ;;
    --qmp) qmp=(-qmp "unix:$2,server,nowait"); shift 2 ;;
    --help|-h) sed -n '2,31p' "$0"; exit 0 ;;
    *) break ;;
  esac
done

if [[ -z "${ACCEL:-}" ]]; then
  if [[ "$(uname -m)" == "$host_arch" && -r /dev/kvm && -w /dev/kvm ]]; then
    ACCEL=kvm
  elif [[ "$arch" == arm64 && "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]]; then
    # Apple Silicon: macOS's Hypervisor.framework runs the arm64 guest natively.
    ACCEL=hvf
  else
    ACCEL=tcg
  fi
fi

if [[ "$arch" == x64 ]]; then
  case "$ACCEL" in
    kvm) accel=(-accel kvm -cpu host) ;;
    # Software emulation. QEMU's default and Haswell CPU models hang in the
    # boot shim under TCG. `max` boots, but reports AuthenticAMD family 6
    # model 6 (qemu64), which Debian 12's LLVM 15 (Mesa llvmpipe) misidentifies
    # as 32-bit Athlon and aborts OpenGL/SDL apps with "64-bit code requested
    # on a subtarget that doesn't support it!". Family 15 (K8) fixes CPUID
    # without losing any features. QEMU 7.x's multi-threaded TCG also segfaults
    # in memory_region_dispatch_read when Zircon's bus-pci binds; single-thread
    # TCG avoids it.
    tcg) qemu_major="$("$qemu" --version 2>/dev/null | sed -n 's/.*version \([0-9]*\)\..*/\1/p' | head -n1)"
         if [[ -n "$qemu_major" && "$qemu_major" -lt 8 ]]; then
           tcg_opts="tcg,thread=single"
         else
           tcg_opts="tcg"
         fi
         accel=(-accel "$tcg_opts" -cpu max,family=15)
         echo "No KVM: using software emulation; the desktop takes about 5 minutes." >&2 ;;
    *) echo "ACCEL must be kvm or tcg" >&2; exit 1 ;;
  esac
  machine=(-machine q35,smbios-entry-point-type=32,i8042=off)
  extra=(-device isa-debug-exit,iobase=0xf4,iosize=0x04)
  cmdline="TERM=dumb kernel.halt-on-panic=true zircon.nodename=fuchsia-debian kernel.x86.disable_spec_mitigations=true"
else
  # The arm64 `virt` machine as `ffx emu` sets it up: GICv3, and no
  # high-memory PCI ECAM, which Zircon's PCI driver doesn't use.
  case "$ACCEL" in
    kvm|hvf) accel=(-accel "$ACCEL" -cpu host)
         machine=(-machine virt,gic-version=3,highmem-ecam=off) ;;
    # Multi-threaded TCG, one host thread per virtual CPU: much faster than
    # QEMU's single-threaded default on a multi-core host.
    tcg) accel=(-accel tcg,thread=multi -cpu max)
         machine=(-machine virt,virtualization=true,gic-version=3,highmem-ecam=off)
         echo "Emulating arm64 in software: the desktop takes about 5 minutes." >&2 ;;
    *) echo "ACCEL must be kvm, hvf or tcg" >&2; exit 1 ;;
  esac
  extra=()
  cmdline="TERM=dumb kernel.halt-on-panic=true zircon.nodename=fuchsia-debian"
fi

# Dedicated IOThread + 64 MiB qcow2 L2 cache (plus io_uring on Linux QEMU >= 8)
# to avoid main-loop stalls and qcow2 metadata cache thrashing on large disks.
drive_opts="file=$here/fxfs.qcow2,format=qcow2,if=none,id=vdisk,l2-cache-size=64M"
if [[ "$(uname -s)" == Linux ]]; then
  qemu_ver_major="$("$qemu" --version 2>/dev/null | sed -n 's/.*version \([0-9]*\)\..*/\1/p' | head -n1)"
  if [[ -n "$qemu_ver_major" && "$qemu_ver_major" -ge 8 ]]; then
    drive_opts+=",aio=io_uring"
  fi
fi

# Sound: an Intel HD Audio controller with QEMU's duplex codec, which
# Fuchsia's intel-hda drivers support, on the host backend chosen by AUDIO.
audio="${AUDIO:-}"
if [[ -z "$audio" ]]; then
  if [[ "$(uname -s)" == Darwin ]]; then
    audio=coreaudio
  elif [[ -n "${PULSE_SERVER:-}" || -S "${XDG_RUNTIME_DIR:-/nonexistent}/pulse/native" ]] &&
       "$qemu" -audiodev help 2>/dev/null | grep -qx pa; then
    # A PulseAudio server (or PipeWire's) is running for this user.
    audio=pa
  else
    audio=none
  fi
fi
case "$audio" in
  none) sound=() ;;  # no sound card at all
  wav:*) sound=(-audiodev "wav,id=snd0,path=${audio#wav:}") ;;
  *) sound=(-audiodev "$audio,id=snd0") ;;
esac
if [[ "$audio" != none ]]; then
  sound+=(-device intel-hda -device hda-duplex,audiodev=snd0)
fi

# The display is RES; no EDID, so the guest doesn't pick up the window's size
# instead (QEMU's Cocoa window started it at 640x480).

# The container's SSH server listens on 2222 (Fuchsia's own has port 22).
# If SSH_PORT wasn't set and 2222 is already taken (e.g. when running inside
# another debian-on-fuchsia container), pick the next free port.
if [[ -z "${SSH_PORT:-}" ]]; then
  ssh_port=2222
  while (exec 3<>/dev/tcp/127.0.0.1/"$ssh_port") 2>/dev/null; do
    ssh_port=$((ssh_port + 1))
    if [[ "$ssh_port" -ge 2232 ]]; then break; fi
  done
  if [[ "$ssh_port" != 2222 ]]; then
    echo "Port 2222 is in use; forwarding guest SSH to localhost:${ssh_port} (ssh -p ${ssh_port} debian@localhost)." >&2
  fi
else
  ssh_port="$SSH_PORT"
fi

exec "$qemu" \
  "${machine[@]}" \
  "${accel[@]}" \
  -smp "$smp" -m "$mem" \
  -kernel "$shim" \
  -initrd "$here/fuchsia.zbi" \
  -append "$cmdline" \
  -object iothread,id=io0 \
  -drive "$drive_opts" \
  -device virtio-blk-pci,drive=vdisk,iothread=io0 \
  -netdev user,id=net0,hostfwd=tcp:127.0.0.1:${ssh_port}-:2222 \
  -device virtio-net-pci,netdev=net0 \
  -vga none -device virtio-gpu-pci,xres=${res%x*},yres=${res#*x},edid=off \
  -device virtio-keyboard-pci -device virtio-mouse-pci \
  ${sound[@]+"${sound[@]}"} \
  ${extra[@]+"${extra[@]}"} \
  -serial stdio -parallel none \
  ${display[@]+"${display[@]}"} ${qmp[@]+"${qmp[@]}"} "$@"
