Fuchsia with a graphical Debian container, for a plain QEMU
==========================================================

Fuchsia's workbench product with Debian's Xorg, Fluxbox and xterm running in a
Starnix container, packaged to boot with your own QEMU (no ffx, no Fuchsia
checkout). BUILD_INFO.txt says what it was built from. Source:
https://github.com/flamecoals/debian-on-fuchsia

There are two zips with the same files, one per architecture:
  fuchsia-qemu-x64.zip    x64 (Intel/AMD): unpacks to fuchsia-qemu-x64/
  fuchsia-qemu-arm64.zip  arm64: unpacks to fuchsia-qemu-arm64/

Files:
  linux-x86-boot-shim.bin     kernel QEMU loads (-kernel), x64 zip
  linux-arm64-boot-shim.bin   kernel QEMU loads (-kernel), arm64 zip
  fuchsia.zbi                 Zircon boot image (-initrd)
  fxfs.qcow2                  system disk (10 GiB virtual, grows as it's used)
  run-qemu.sh                 runs the QEMU command below

Requirements
------------
- Linux with about 9 GB of free memory (the guest gets 8 GiB).
- x64 zip: qemu-system-x86_64, tested with 7.2.22, 10.0.13, 11.0.2 and 11.1.3
  (5.2 is too old). On Debian or Ubuntu:
  sudo apt install qemu-system-x86 qemu-system-gui
- arm64 zip: qemu-system-aarch64, tested with 10.0.13 and the 11.x build that
  ships with Fuchsia. On Debian or Ubuntu:
  sudo apt install qemu-system-arm qemu-system-gui
- KVM is optional. With it (/dev/kvm readable and writable by you, on a host
  of the zip's architecture) boot is quick. On an Apple Silicon Mac,
  run-qemu.sh runs the arm64 zip with macOS's Hypervisor.framework (hvf)
  instead (brew install qemu); ACCEL=tcg falls back to emulation. Without
  either, QEMU emulates the CPU: the x64 desktop takes about 2 to 5 minutes to
  come up, the arm64 one 4 to 5 minutes on an x64 host with 8 or more cores
  (arm64 with KVM on an arm64 Linux host is untested).

Run it
------
  unzip fuchsia-qemu-x64.zip      # or fuchsia-qemu-arm64.zip
  cd fuchsia-qemu-x64             # or fuchsia-qemu-arm64
  ./run-qemu.sh

run-qemu.sh picks the QEMU binary for the zip's architecture and uses KVM (or
hvf on an Apple Silicon Mac, for the arm64 zip) when it can. Environment
variables: QEMU=/path/to/qemu-system-... for a QEMU that isn't on PATH,
ACCEL=tcg to force software emulation, RES=WIDTHxHEIGHT for another display
size (default 2560x1440), SMP=N for another number of CPUs (default 4),
MEM=MiB for the guest's memory (default 8192; use less, e.g. 5120, on a host
with 8 GB), DISPLAY_BACKEND=gtk for another window type (default sdl, falling
back to Cocoa on macOS, else QEMU's default, if the build has no SDL),
AUDIO=... for the sound backend (default: coreaudio on macOS, pa if a
PulseAudio or PipeWire server is running, else none; also alsa, pipewire, sdl,
or wav:FILE to record to a file; none means no sound card), SSH_PORT=N for the
localhost port forwarded to the container's SSH server (default 2222).
Options: --headless (no window), --qmp SOCKET (a QMP control socket, e.g. for
screendump). Anything else is passed on to QEMU.

The same by hand, x64 with KVM and PulseAudio:

  qemu-system-x86_64 -machine q35,smbios-entry-point-type=32,i8042=off \
    -accel kvm -cpu host -smp 4 -m 8192 \
    -kernel linux-x86-boot-shim.bin -initrd fuchsia.zbi \
    -append "TERM=dumb kernel.halt-on-panic=true zircon.nodename=fuchsia-debian" \
    -drive file=fxfs.qcow2,format=qcow2,if=none,id=vdisk -device virtio-blk-pci,drive=vdisk \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:2222-:2222 -device virtio-net-pci,netdev=net0 \
    -vga none -device virtio-gpu-pci,xres=2560,yres=1440,edid=off \
    -device virtio-keyboard-pci -device virtio-mouse-pci \
    -audiodev pa,id=snd0 -device intel-hda -device hda-duplex,audiodev=snd0 \
    -device isa-debug-exit,iobase=0xf4,iosize=0x04 -serial stdio -display sdl

Without KVM, replace "-accel kvm -cpu host" with "-accel tcg -cpu max" (with
QEMU's other CPU models, software emulation hangs early in boot).

arm64, emulated on any host:

  qemu-system-aarch64 -machine virt,virtualization=true,gic-version=3,highmem-ecam=off \
    -accel tcg,thread=multi -cpu max -smp 4 -m 8192 \
    -kernel linux-arm64-boot-shim.bin -initrd fuchsia.zbi \
    -append "TERM=dumb kernel.halt-on-panic=true zircon.nodename=fuchsia-debian" \
    -drive file=fxfs.qcow2,format=qcow2,if=none,id=vdisk -device virtio-blk-pci,drive=vdisk \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:2222-:2222 -device virtio-net-pci,netdev=net0 \
    -vga none -device virtio-gpu-pci,xres=2560,yres=1440,edid=off \
    -device virtio-keyboard-pci -device virtio-mouse-pci \
    -audiodev pa,id=snd0 -device intel-hda -device hda-duplex,audiodev=snd0 \
    -serial stdio -display sdl

On an arm64 host with KVM, use "-machine virt,gic-version=3,highmem-ecam=off
-accel kvm -cpu host" instead.

Use it
------
The window shows the Fluxbox desktop with an xterm, logged in as the user
"debian" with the password "debian" (sudo asks for it).
Click into the window to give it the mouse and keyboard; right-click the
desktop for Fluxbox's menu. Ctrl+Alt+G releases the mouse (GTK and SDL
displays). The boot log scrolls in the terminal QEMU was started from.

The display is 2560x1440 with everything drawn at 2x (192 dpi). The SDL
window can be resized and scales the desktop to fit. With the GTK window
(QEMU's default when -display isn't given), a 2560x1440 desktop doesn't fit
on smaller screens; use SDL or a smaller RES, which shows less of the desktop
at the same size.

Debian runs with systemd as PID 1 and has network access through QEMU's
user-mode network (DNS server 10.0.2.3), e.g. in the xterm:

  systemctl status
  sudo apt update && sudo apt install -y curl

Firefox, Chromium and Doom install with apt too:

  sudo apt update && sudo apt install -y firefox-esr
  firefox-esr https://en.wikipedia.org &

  sudo apt install -y chromium
  chromium https://en.wikipedia.org &

  sudo apt install -y chocolate-doom freedoom
  chocolate-doom

Sound: applications play to PulseAudio in the container; Fuchsia plays it on
the emulated Intel HD Audio card, and QEMU on your computer (see AUDIO above).

SSH: the container's OpenSSH server listens on port 2222, forwarded from
localhost:2222 on your machine:

  ssh -p 2222 debian@localhost        # password: debian

Every copy of the image has the same host key (ED25519
SHA256:5BSM50cVRK4YinI5Z92Dx59I2Hs0XGzfiA1HQAzoQwE), whose private half is
public, and the password is well known: don't expose the port beyond
localhost.

To quit, close the window or press Ctrl-C in that terminal. fxfs.qcow2 keeps
Fuchsia's data between runs; unzip it again for a fresh disk. Changes inside
the Debian container, installed packages included, are lost at every restart.
