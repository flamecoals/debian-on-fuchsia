# Development

How debian-on-fuchsia works and how to change and build it. For running it, see
[README.md](README.md).

## What's in this repo

This repo has the Fuchsia changes that make it work, the recipe for the Debian
image, Packer templates that build everything on Google Cloud, and zips anyone
with QEMU can boot: one for x64 and one for arm64.

| Folder | What |
|---|---|
| `patches/` | Fuchsia changes, as `git format-patch` files against the pinned revision |
| `rootfs/` | Builds the Debian root filesystem of the container (`build-rootfs.sh`), plus the files it adds on top of Debian (`overlay/`) and the script that configures it (`hooks/configure.sh`) |
| `packer/source/` | `fuchsia-source` image: Debian plus a Fuchsia checkout (c3-standard-8, Spot) |
| `packer/build-x64/` | `fuchsia-build-x64` image: the checkout with the patches applied and a finished build in `out/workbench_eng.x64-release` (c3-standard-88, Spot). Also downloads the QEMU zip, `output/fuchsia-qemu-x64.zip`, and the emulator bundle, `output/fuchsia-emulator-x64.tar.zst` |
| `packer/local-x64/` | The same pipeline in a local container, to test the automation (see [Run the Packer pipeline locally](#run-the-packer-pipeline-locally)) |
| `packer/build-arm64/` | `fuchsia-build-arm64` image: like `packer/build-x64/`, from the same source image, for `workbench_eng.arm64` (see [arm64](#arm64)). Downloads `output/fuchsia-qemu-arm64.zip` |
| `packer/local-arm64/` | The arm64 pipeline in a local container |
| `emulator/` | `run-qemu.sh` and `README-qemu.txt`, shipped in the QEMU zip; `run-emulator.sh`, shipped in the emulator bundle |
| `scripts/` | `export-qemu-zip.sh` and `export-emulator.sh` (make the zip and the bundle from a build; `-d out/...` picks the build directory) and `opaque-png.py` |

## More ways to run

There are three ways to run it:

1. [With your own QEMU and the prebuilt image](#1-with-qemu-and-the-prebuilt-image):
   the smallest download (about 330 MB), no Fuchsia tools needed. For x64 and
   [arm64](#on-arm64).
2. [With the prebuilt `ffx` emulator bundle](#2-with-the-prebuilt-ffx-emulator-bundle):
   the way Fuchsia developers run it, with logs, screenshots and a shell in the
   container (1.2 GB).
3. [Building it from scratch](#3-building-it-from-scratch): Fuchsia source,
   patches and the Debian image, on your machine or on Google Cloud.

The x64 image needs Linux x64. KVM (`/dev/kvm` readable and writable by you)
is optional but much faster: without it, the desktop takes 2 to 5 minutes to
come up instead of about a minute. The arm64 image runs on any Linux machine
with `qemu-system-aarch64`; on an x64 machine QEMU emulates the CPU, and the
desktop takes 4 to 5 minutes. Ways 2 and 3 need Linux x64.

The prebuilt files are attached to the
[latest release](https://github.com/flamecoals/debian-on-fuchsia/releases/latest).
Download them from that page, or with the
[GitHub CLI](https://cli.github.com/):

```bash
gh release download --repo flamecoals/debian-on-fuchsia --pattern fuchsia-qemu-x64.zip
gh release download --repo flamecoals/debian-on-fuchsia --pattern fuchsia-qemu-arm64.zip
gh release download --repo flamecoals/debian-on-fuchsia --pattern fuchsia-emulator-x64.tar.zst
```

### 1. With QEMU and the prebuilt image

`fuchsia-qemu-x64.zip` has just the boot images: the boot shim, the Fuchsia ZBI and
the Fxfs disk.

1. Install QEMU 7.2 or newer (tested with 7.2.22, 10.0.13, 11.0.2 and 11.1.3)
   and make sure you have about 9 GB of free memory. On Debian or Ubuntu:

   ```bash
   sudo apt install qemu-system-x86 qemu-system-gui unzip
   ```

2. Unzip it:

   ```bash
   unzip fuchsia-qemu-x64.zip
   cd fuchsia-qemu-x64
   ```

3. Start QEMU:

   ```bash
   ./run-qemu.sh
   ```

   It uses `qemu-system-x86_64` from your `PATH`, picks KVM when it can, and
   opens an SDL window, which you can resize to fit your screen.
   `QEMU=...` selects another binary, `RES=1920x1080` another display size,
   `DISPLAY_BACKEND=gtk` another window type, `MEM=5120` less guest memory
   (default 8192 MiB), and `--headless` drops the window.
   - Sound goes to your PulseAudio or PipeWire server, or to Core Audio on a
     Mac. `AUDIO=none` removes the sound card, `AUDIO=wav:out.wav` records to
     a file, and `AUDIO=alsa` (or any other QEMU audio backend) picks another
     one.
   - Port 2222 on localhost goes to the container's SSH server (see
     [Logging in and SSH](README.md#logging-in-and-ssh)). `SSH_PORT=...`
     picks another host port.

   The command it runs, with KVM and PulseAudio:

   ```bash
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
   ```

   Without KVM, use `-accel tcg -cpu max` instead of `-accel kvm -cpu host`.

4. Use the desktop, logged in as `debian` (see
   [Logging in and SSH](README.md#logging-in-and-ssh)).

5. To quit, close the window or press Ctrl-C in the terminal, which shows the
   boot log.

`fxfs.qcow2` keeps Fuchsia's data between runs; unzip again for a fresh disk.
`README.txt` in the zip has the same instructions.

#### On arm64

`fuchsia-qemu-arm64.zip` is the same for arm64: the same desktop, built for
arm64 Fuchsia and arm64 Debian
([screenshot](demo/v0.0.4-arm64-desktop.png), from Debian's QEMU 10.0.13;
[Firefox on arm64](demo/v0.0.6-arm64-firefox-wikipedia.png)).

1. Install `qemu-system-aarch64` (tested with 10.0.13 and 11.0.2). On Debian or
   Ubuntu:

   ```bash
   sudo apt install qemu-system-arm qemu-system-gui unzip
   ```

2. Unzip and start it:

   ```bash
   unzip fuchsia-qemu-arm64.zip
   cd fuchsia-qemu-arm64
   ./run-qemu.sh
   ```

   `run-qemu.sh` sees the arm64 boot shim and runs `qemu-system-aarch64`.
   - On an Apple Silicon Mac it uses macOS's Hypervisor.framework
     (`-accel hvf -cpu host`), so the guest runs at native speed, in QEMU's
     Cocoa window. Install QEMU with `brew install qemu`. On a Mac with 8 GB,
     give the guest less memory, e.g. `MEM=5120 ./run-qemu.sh`. If QEMU refuses
     to start, `ACCEL=tcg ./run-qemu.sh` emulates the CPU instead.
   - On an arm64 Linux machine with `/dev/kvm` it uses KVM (untested).
   - Anywhere else, such as an x64 machine, it emulates the CPU with all host
     cores: the desktop took 3.5 minutes on 64 cores and 4.5 minutes on 8.

   The command it runs when emulating:

   ```bash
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
   ```

   With Hypervisor.framework or KVM it uses `-machine virt,gic-version=3,highmem-ecam=off
   -accel hvf -cpu host` (or `-accel kvm`) instead.

There's no arm64 emulator bundle. Everything else works the same, slowly in
emulation.

### 2. With the prebuilt `ffx` emulator bundle

`fuchsia-emulator-x64.tar.zst` has the product bundle, `ffx` and the host tools it
needs, AEMU, QEMU and its UEFI firmware (2.5 GB unpacked). `ffx` runs isolated,
with its state in `fuchsia-emulator-x64/.ffx`, so it doesn't touch an existing
Fuchsia setup.

1. Unpack it and start the emulator:

   ```bash
   tar --zstd -xf fuchsia-emulator-x64.tar.zst
   cd fuchsia-emulator-x64
   ./run-emulator.sh start
   ```

   - With KVM, it starts AEMU, which opens a window. Add `--headless` to run
     without one.
   - Without KVM, it starts QEMU with software emulation, headless.

2. Use the desktop, logged in as `debian` (see
   [Logging in and SSH](README.md#logging-in-and-ssh)). Without a window,
   look at it with `./run-emulator.sh screenshot desktop.png`.

3. Other commands:

   ```bash
   ./run-emulator.sh console            # bash in the Debian container
   ./run-emulator.sh ffx log            # Fuchsia logs, Xorg's and systemd's included
   ./run-emulator.sh stop
   ```

   To log in over SSH, start it with `SSH_PORT=2222 ./run-emulator.sh start`.
   It's off by default because `ffx` forwards the port on all of your
   machine's network interfaces, not just localhost.

`BUILD_INFO.txt` in the bundle records what it was built from.

### 3. Building it from scratch

You need a Fuchsia checkout at the pinned revision, the patches in
[`patches/`](patches/), and the Debian image from [`rootfs/`](rootfs/). The
outputs are the same `fuchsia-qemu-x64.zip` and `fuchsia-emulator-x64.tar.zst` as above
(or `fuchsia-qemu-arm64.zip` for arm64).

**With Packer**, which does everything (checkout, patches, Debian image, build,
both outputs):

- In a local Docker or Podman container (about 250 GB of disk; 1 hour 12
  minutes on 64 cores):

  ```bash
  cd packer/local-x64
  packer init .
  packer build . 2>&1 | tee build.log    # outputs in packer/local-x64/output/
  ```

- On Google Cloud, in two steps (a source image, then the build on an 88-core
  Spot VM; about $1.10 per x64 build):

  ```bash
  cd packer/source && packer init . && \
    packer build -var project_id=<your-project> . 2>&1 | tee build.log
  cd ../build-x64 && packer init . && \
    packer build -var project_id=<your-project> . 2>&1 | tee build.log   # outputs in packer/build-x64/output/
  ```

  Prerequisites, costs, IAP and the development VM are in
  [Build it](#build-it).

- For arm64, use `packer/local-arm64` instead of `packer/local-x64` (1 hour 20
  minutes on 64 cores), or `packer/build-arm64` instead of `packer/build-x64`
  (after the same `packer/source` step). They build `workbench_eng.arm64` and
  output `fuchsia-qemu-arm64.zip`. See [arm64](#arm64).

**By hand**, on a Linux x64 machine with a Fuchsia checkout:

1. Check out the pinned revision: integration
   `48cc2dc852c34f38258ef2a58d2e9420d6c53e26`, which pins fuchsia.git at
   `2c3544d98fe`.

   ```bash
   cd ~/fuchsia
   git -C integration fetch origin
   git -C integration checkout --detach 48cc2dc852c34f38258ef2a58d2e9420d6c53e26
   jiri update -local-manifest-project=integration
   ```

2. Apply the patches:

   ```bash
   git checkout -b debian-gui
   git am --3way /path/to/debian-on-fuchsia/patches/*.patch
   ```

3. Build the Debian image (as root, or as a user with `mmdebstrap`, `uidmap`
   and subordinate IDs:
   `sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 $USER`):

   ```bash
   /path/to/debian-on-fuchsia/rootfs/build-rootfs.sh ~/fuchsia/local/debian_x64.tar
   ```

4. Put the container in the base image and build:

   ```bash
   cat > local/BUILD.gn <<'EOF'
   import("//build/assembly/developer_overrides.gni")

   assembly_developer_overrides("debian_gui") {
     base_packages = [ "//src/starnix/containers/stardev:pkg" ]
     # Mesa's CPU Vulkan driver, which Scenic needs under QEMU (the default on
     # x64 eng builds; needed for arm64).
     platform = {
       graphics = {
         vulkan_icd = {
           allow_lavapipe = true
         }
       }
     }
   }
   EOF
   fx set workbench_eng.x64 --release \
     --with //src/starnix/containers/stardev \
     --args 'stardev_path = "//local/debian_x64.tar"' \
     --args 'workbench_session_autostart_stardev = true' \
     --args 'starnix_enable_console_tool = true' \
     --assembly-override //local:debian_gui
   fx build
   ```

5. Make the zip and the bundle, and run them as in ways 1 and 2:

   ```bash
   /path/to/debian-on-fuchsia/scripts/export-qemu-zip.sh /tmp/fuchsia-qemu-x64.zip
   /path/to/debian-on-fuchsia/scripts/export-emulator.sh /tmp/fuchsia-emulator-x64.tar.zst
   ```

For arm64 by hand, build the Debian image with `ARCH=arm64` (needs
`qemu-user-static`) and use `workbench_eng.arm64`; the commands are in
[Without Google Cloud](#without-google-cloud).

## How it works

```
Debian userspace: Xorg (fbdev + evdev drivers), fluxbox, xterm
        | /dev/fb0 (mmap, FBIOGET/PUT_*SCREENINFO)    | /dev/input/event*
Starnix framebuffer module                            Starnix input module
        | Flatland view                               ^ emulator keyboard/touch
fuchsia.element.GraphicalPresenter (tiling_wm, workbench session) --> Scenic --> display
```

Input comes from the emulator's virtio keyboard and mouse: Fuchsia's virtio
input driver turns them into input reports, Starnix passes them to the
container as evdev devices, and Xorg's evdev driver reads them. The
workbench emulator profile has a touchscreen rather than a mouse, so
`run-emulator.sh` starts the emulator with a copy of the profile whose
`pointing_device` is `mouse`.

The container is the in-tree `stardev` container
(`//src/starnix/containers/stardev`), built from a `docker save`-style archive
of the Debian root filesystem. Its init is Debian's systemd (`/sbin/init`),
which boots to `graphical.target`. Two services from the overlay start the
desktop:

- `starnix-xorg.service` writes the Xorg input configuration for the input
  devices Starnix exposes (`starnix-xorg-input-conf`; there is no udev) and
  runs Xorg on `/dev/fb0`.
- `starnix-desktop.service` runs `starnix-session`, which loads the HiDPI X
  resources (`/etc/X11/Xresources/starnix-hidpi`: `Xft.dpi: 192`, DejaVu Sans
  Mono in xterm, a 48-pixel DMZ cursor), starts an xterm and runs Fluxbox
  (`~/.fluxbox`, from `/etc/skel`: DejaVu fonts and bars sized for 2x), as the
  user `debian`.

Two more come up with them:

- `starnix-pulseaudio.service` runs PulseAudio system-wide (see
  [Sound](#sound)).
- `ssh.service`, Debian's OpenSSH server, listens on port 2222
  (`/etc/ssh/sshd_config.d/starnix.conf`): Fuchsia's own SSH server, which
  `ffx` uses, has port 22 in the network stack the container shares. Its only
  host key is the ed25519 key in `rootfs/overlay/etc/ssh`, the same in every
  build, so clients can keep it in `known_hosts` although the container's root
  filesystem is recreated at every start. `run-qemu.sh` forwards
  `127.0.0.1:2222` on the host to it; `run-emulator.sh` does with `SSH_PORT`
  set, through `ffx emu start --port-map` and a `debian-ssh` port added to the
  virtual device. Privilege separation, PAM and pseudo-terminals work on
  Starnix as they are.

`rootfs/hooks/configure.sh` runs in the image at build time: it sets the
hostname (`debian`) and `/etc/resolv.conf` (QEMU's user-network DNS server
`10.0.2.3`, then `8.8.8.8`), creates the user `debian` (password `debian`, in
the `sudo`, `audio` and `video` groups), drops the SSH host keys Debian
generated in favor of the fixed one, enables the services, and masks the systemd
units that can't work in a container whose hardware, clock and network belong
to Fuchsia (udev, kernel modules, sysctl, fsck and remount of the root
filesystem, gettys, timesyncd, ifupdown, and so on). Starnix shares Fuchsia's
network stack, so the interface, address and default route are Fuchsia's
(`ip addr`, `ip route` show them). Everything else is stock Debian bookworm.

### Sound

```
Debian apps (SDL, Firefox, Chromium, ALSA via libasound2-plugins)
        | libpulse, tcp:127.0.0.1:4713
PulseAudio (system mode): null sink "fuchsia"
        | its monitor as raw PCM (s16le, 2 ch, 48 kHz), module-simple-protocol-tcp on 127.0.0.1:4714
stardev audio_bridge (Fuchsia component, started by the workbench session)
        | ring buffer of /dev/class/audio-output (fuchsia.hardware.audio.StreamConfig)
intel-hda driver + QEMU codec driver --> emulated Intel HD Audio --> QEMU -audiodev --> host
```

Starnix has no ALSA devices (`/dev/snd`), so sound leaves the container over
the network stack it shares with Fuchsia. PulseAudio runs system-wide
(`/etc/pulse/system.pa`, `/etc/pulse/client.conf.d/starnix.conf`) with a null
sink as the default, and serves the sink's monitor on a loopback TCP port. The
audio bridge (patch `0014`, in the `stardev` package) connects to that port,
and copies what it reads into the ring buffer of the first audio output that
isn't a virtual-audio device, about 60 ms ahead of the hardware's read
position. It writes silence when nothing arrives, and restarts after a 40 ms
prebuffer, so pauses in PulseAudio's stream don't loop stale sound.

The workbench product uses the audio device registry rather than
`audio_core`, and the registry only handles Composite devices, while the
intel-hda codec drivers are StreamConfig devices; so the bridge talks to the
driver directly, through the `dev-audio-output` directory that `session_manager`
offers the session. On QEMU, the device is an Intel HD Audio controller with
QEMU's `hda-duplex` codec; the codec driver didn't load before patch `0011`,
and arm64 didn't include the drivers before patch `0013`. Only playback is
supported.

Two workarounds keep long-running sound alive:

- Clients connect to PulseAudio over loopback TCP (`tcp:127.0.0.1:4713`)
  rather than its Unix socket. Over the Unix socket, Chocolate Doom's
  connection broke a few seconds to a minute after it started, in some runs:
  both ends got `EPIPE` on their next write although neither had closed the
  socket, which points at Starnix's Unix sockets. It hasn't been tracked down.
- SDL 2 programs play through ALSA (`SDL_AUDIODRIVER=alsa`, set in
  `/etc/profile.d/starnix-sdl-audio.sh` and for the desktop service), which
  `/etc/asound.conf` sends to PulseAudio. SDL's own PulseAudio backend still
  lost its stream in about one run in four over TCP.

With both, Chocolate Doom kept its sound in 32 of 32 launches (against about
one failure in four before).

### The patches

Applied in order with `git am` on top of fuchsia.git `2c3544d98fe`:

| Patch | What it does |
|---|---|
| `0001` [starnix] Support systemd init and console boot | Kernel features unmodified Debian and systemd use: `cgroup.events` notifications (`IN_MODIFY`, `POLLPRI`), `CLONE_NEWNS`, `STATX_MNT_ID` and `mnt_id` in `/proc/<pid>/fdinfo`, a `/dev/console` device, more TTY ioctls (`TIOCGETD`, `TIOCEXCL`, `TIOCNXCL`, `TIOCVHANGUP`), and netlink `SO_PASSCRED` credentials and `SOL_NETLINK` options |
| `0002` [starnix] Fix LockDep inversion and fb writeback | `/dev/fb0` reports the real buffer stride and writes back the active mode on `FBIOPUT_VSCREENINFO`, both needed by Xorg's fbdev driver; adds `flags` to `/proc/cpuinfo` |
| `0003` [starnix] Enable graphical container session | Routes `fuchsia.element.GraphicalPresenter` to Starnix containers, enables the `framebuffer` (plus `enable_suid`, `ping_group_range`) features on `stardev`, and lets a docker image's command be the container init when it is an init system or the GUI wrapper |
| `0004` [starnix] Document graphical container build | `stardev/README.md`: building a graphical image and running it |
| `0005` [workbench] Optionally start the stardev container with the session | `workbench_session_autostart_stardev` GN arg: the session starts the container and offers it the window manager's GraphicalPresenter |
| `0006` [virtio-input] Reset mouse motion after each report | The virtio mouse driver repeated the last movement and wheel values in every report, so after one wheel tick every mouse movement also scrolled |
| `0007` [starnix] Let systemd mount /run and start journald | `mode=` mount options are octal with or without a leading `0` (systemd mounts `/run` with `mode=755`), and Unix sockets accept `SO_TIMESTAMP` (systemd-journald exits without it) |
| `0008` [netlink] Answer RTM_GETROUTE route lookups | A non-dump `RTM_GETROUTE` with `RTA_DST` (`ip route get ADDRESS`) got no reply. Firefox's HTTP/3 stack sends one for every QUIC connection and waits for the answer with a blocking read, which hung its socket thread after the first page. Netlink now looks the route up in its copy of the routing table |
| `0009` [starnix] Add an XRGB8888 (BGRA) framebuffer pixel format | The framebuffer was `R8G8B8A8` (red in the low byte). Xorg's default visual follows it, but its GLX visuals assume XRGB8888, so anything drawn through OpenGL (SDL's default renderer, e.g. Chocolate Doom) had red and blue swapped. New `framebuffer:pixel_format=bgra` feature argument, used by `stardev` |
| `0010` [starnix][procfs] Count threads in /proc/<pid>/task's link count | Linux reports 2 plus the number of threads; Starnix reported 2. Chromium's zygote checks it is single-threaded from that count and aborted, so Chromium couldn't start its GPU process and exited |
| `0011` [intel-hda] Name the QEMU codec's component qemu-audio-codec | The `intel_hda` bundle loads `meta/qemu-audio-codec.cm`, but the driver's manifest was generated as `meta/qemu.cm`, so QEMU's HDA codec had no driver (`ManifestNotFound`) |
| `0012` [starnix] Report missing paths when connecting Unix sockets | `connect()` to a missing socket path returned `ECONNREFUSED` instead of `ENOENT`. PulseAudio then took the path for a stale socket, failed to remove it, and didn't start its native protocol |
| `0013` [boards] Provide Intel HD Audio on the arm64 board | Includes the intel-hda drivers in arm64 eng builds; QEMU's `virt` machine takes `-device intel-hda` on its PCI bus |
| `0014` [starnix][stardev] Play the container's sound through Fuchsia | The audio bridge (see [Sound](#sound)), and the `dev-audio-output` route from `session_manager` to the session |
| `0015` [starnix] Show SECCOMP_RET_TRAP handlers the syscall's arguments | For a seccomp `SECCOMP_RET_TRAP`, Linux shows the `SIGSYS` handler the registers from syscall entry; Starnix put the syscall number in the return register, which on arm64 is also the first argument (`x0`). Firefox's sandboxed content processes trap file opens and forward them, with the arguments from the signal frame, to a broker; on arm64 they couldn't open fonts and never drew pages. x64 wasn't affected |
| `0016` [intel-hda] Don't memset or memcpy uncached DMA buffers | The stream's buffer descriptor list and the CORB/RIRB page are mapped uncached, which on arm64 is Device memory, where `memset`'s `DC ZVA` always raises an alignment fault. Configuring a stream crashed the driver host, and the system rebooted in a loop under Hypervisor.framework ([#1](https://github.com/flamecoals/debian-on-fuchsia/issues/1)); QEMU's TCG doesn't model the fault. The driver now uses 32-bit volatile accesses there |

Patches `0001` to `0004` are based on earlier Fuchsia work, ported to the
pinned revision; each commit message says what changed. `0005` to
`0016` were written for this repo.

### arm64

The arm64 image is the same product for the `arm64` board, `workbench_eng.arm64`,
with an arm64 Debian image (`ARCH=arm64 rootfs/build-rootfs.sh`). Two things
differ from x64:

- Scenic needs a Vulkan driver to draw anything. x64 eng builds include
  lavapipe, Mesa's CPU Vulkan driver, which works on QEMU's virtio-gpu; arm64
  builds only allow GPU (Magma) drivers, so Scenic waited for Vulkan forever and
  the display stayed on the boot console. The `//local:debian_gui` assembly
  override enables lavapipe (`platform.graphics.vulkan_icd.allow_lavapipe`), on
  both architectures.
- QEMU boots `linux-arm64-boot-shim.bin` on its `virt` machine with a GICv3
  (`run-qemu.sh` picks this when the zip has the arm64 shim). Without an arm64
  host, it runs in multi-threaded software emulation (`-accel tcg,thread=multi
  -cpu max`): the desktop came up in about 3.5 minutes on a 64-core x64 host.
  Running it with KVM on an arm64 host is untested.

Fuchsia cross-compiles for arm64 on the x64 build machine. Building the arm64
Debian image runs arm64 binaries (package scripts and `rootfs/hooks`), so it
needs `qemu-user-static` registered with `binfmt_misc`; `build.sh` installs and
registers it. There's no arm64 emulator bundle: `run-emulator.sh` and AEMU are
x64 only.

## Build it

### Pinned source revision

The templates check out Fuchsia at a fixed
[integration](https://fuchsia.googlesource.com/integration) commit, so a build
can be reproduced later and the patches apply. The `integration_revision`
variable defaults to `48cc2dc852c34f38258ef2a58d2e9420d6c53e26`, which pins
fuchsia.git at `2c3544d98fe` (2026-11-25).

The scripts check out that commit in `integration/` and run
`jiri update -local-manifest-project=integration`, which syncs every project to
the revisions that manifest pins instead of fetching the latest. Each build log
prints the fuchsia.git revision it ended up at. (The integration revision it
prints can differ, because `jiri` also moves the `integration` project itself;
the other projects stay pinned.)

To move to a newer Fuchsia, pass a different commit to the templates, or an
empty string to follow the latest, and refresh the patches (see
[Updating the patches](#updating-the-patches)):

```bash
packer build -on-error=cleanup -var project_id=<your-project> \
  -var integration_revision=<commit> . 2>&1 | tee build.log
```

Then update the default in all the `.pkr.hcl` files (`source`, `build-x64`,
`build-arm64`, `local-x64` and `local-arm64`). Use the same value in all of them,
or a build image re-syncs the source image to a different revision.

Some things still aren't pinned: the `jiri` tool itself, Debian packages, and
the bootstrap script, which comes from fuchsia.git `HEAD`.

### Prerequisites

- [`gcloud`](https://cloud.google.com/sdk/docs/install) and
  [`packer`](https://developer.hashicorp.com/packer/install) installed.
- The Compute Engine API enabled on the project.
- Enough CPU quota for the 88-core build VM: `C3_CPUS` in `us-central1` and
  `CPUS_ALL_REGIONS` both at least 88.
- Application Default Credentials, which Packer uses:

  ```bash
  gcloud auth login
  gcloud auth application-default login
  gcloud config set project <your-project>
  ```

The commands below use `<your-project>` as the project and `us-central1-a`; change
them if needed. If the project's firewall only lets SSH in through
[IAP](https://cloud.google.com/iap/docs/using-tcp-forwarding) (a rule allowing
`35.235.240.0/20` on port 22), add `-var use_iap=true` to each `packer build`
command.

### Costs

Measured run times, priced with the Cloud Billing catalog for `us-central1` as
of 2026-11-01. Spot prices change; re-check them before relying on these.

| Item | Resources | Time | Cost |
|---|---|---|---|
| 1. Source image build | c3-standard-8 Spot (8 vCPU, 32 GiB) + 200 GiB pd-balanced | 17 min 23 s | **$0.050** ($0.042 VM + $0.008 disk) |
| 2. x64 build image | c3-standard-88 Spot (88 vCPU, 352 GiB) + 300 GiB pd-ssd | 38 min 12 s | **$1.050** ($1.005 VM + $0.044 disk) |
| Source image storage | 21.10 GiB stored | per month, or about $0.10 for its 3 days | **$1.06** |
| x64 build image storage | 63.58 GiB stored | per month, or about $0.31 for its 3 days | **$3.18** |
| 4. Development VM, running | c3-standard-22 Spot (22 vCPU, 88 GiB) + 300 GiB pd-balanced | per hour | **$0.436** ($0.395 VM + $0.041 disk) |
| Development VM, stopped | 300 GiB pd-balanced | per month | **$30.00** |

Unit prices used:

- C3 Spot: $0.012340 per vCPU-hour, $0.001401 per GiB-hour of memory.
- Disks, prorated per second over a 730-hour month: pd-balanced $0.10 and
  pd-ssd $0.17 per GiB-month.
- Image storage: $0.05 per GiB-month of compressed size.

The build times are Packer's totals, which include creating the image after the
VM shuts down; they were measured before the patches, the Debian image and the
emulator bundle were added to step 2, which now takes longer. The VM isn't
billed while stopped, so the actual VM cost is slightly lower. Downloading
Fuchsia's source into the VM is free (inbound traffic isn't billed), but the
QEMU zip and the emulator bundle that step 2 downloads to your machine are about
1.5 GB of egress.

### 1. Build the source image

Creates a temporary VM, checks out Fuchsia with `jiri`, and saves the disk as an
image in the `fuchsia-source` family. Took 17 min 23 s and cost $0.05.

```bash
cd packer/source
packer init .
packer build -on-error=cleanup -var project_id=<your-project> . 2>&1 | tee build.log
```

### 2. Build the x64 image, QEMU zip and emulator bundle

Starts from the newest `fuchsia-source` image and runs
[`packer/scripts/build.sh`](packer/scripts/build.sh) on it:

1. Builds the Debian root filesystem with `rootfs/build-rootfs.sh`.
2. Runs a pinned `jiri update` and applies `patches/` on a `debian-gui` branch.
3. Puts the Debian image at `//local/debian_x64.tar`, with an assembly
   override (`//local:debian_gui`) that adds the container to the base image.
4. Runs `fx set` and `fx build` (`out/workbench_eng.x64-release`).
5. Packs the emulator bundle with `scripts/export-emulator.sh` and the QEMU
   zip with `scripts/export-qemu-zip.sh`.

Packer then downloads them to `output/fuchsia-emulator-x64.tar.zst` and
`output/fuchsia-qemu-x64.zip` and saves the disk in the `fuchsia-build-x64` family.

```bash
cd packer/build-x64
packer init .
packer build -on-error=cleanup -var project_id=<your-project> . 2>&1 | tee build.log
```

Packer never runs the emulator; boot the zip or the bundle on your own machine
as in [More ways to run](#more-ways-to-run). To build a different
product, pass `-var 'fx_set_args=...'`; `-var export_dir=...` changes where the
zip and the bundle go.

`-on-error=cleanup` (also Packer's default) deletes the VM and its disk as soon
as anything fails, so a failed build stops costing money right away. No image is
saved; `build.log` is the only record of what went wrong.

If Packer itself can't clean up, for example because your computer went to
sleep mid-build, the VM deletes itself and its disk after 2 hours of running
([`packer/scripts/vm-ttl.sh`](packer/scripts/vm-ttl.sh)). This applies to
the source, build and arm64 build VMs. A build that needs longer fails at that
point; raise the limit with `-var max_run_hours=3`, or turn it off with
`-var max_run_hours=0`.

`build.log` also records how long `fx build` took and the VM's peak memory use
during it, for example `fx build: 41 min 7 s on 88 vCPUs; peak memory used
63.2 GiB of 345.6 GiB`. Memory use grows with the number of parallel jobs,
which `fx build` sets from the vCPU count, so a machine with fewer cores needs
less.

### 2b. Build the arm64 image and QEMU zip

Starts from the same `fuchsia-source` image and runs the same
[`packer/scripts/build.sh`](packer/scripts/build.sh) with `ARCH=arm64` and
`workbench_eng.arm64`. Packer downloads `output/fuchsia-qemu-arm64.zip` (no
emulator bundle) and saves the disk in the `fuchsia-build-arm64` family. It
uses the same machine as step 2; its time and cost haven't been measured on
Google Cloud (see [the local run](#run-the-packer-pipeline-locally)).

```bash
cd packer/build-arm64
packer init .
packer build -on-error=cleanup -var project_id=<your-project> . 2>&1 | tee build.log
```

### 3. Delete old images

Every image the Packer templates make expires 3 days after it's built: it gets
an `expires-at` label (UTC, `YYYYMMDD-hhmm`), and
[`packer/scripts/delete-expired-images.sh`](packer/scripts/delete-expired-images.sh)
deletes images whose label has passed. Compute Engine has no time limit for
images of its own, so run the script on a schedule, for example hourly from
cron on a machine where `gcloud` is logged in:

```bash
# crontab -e
17 * * * * /path/to/debian-on-fuchsia/packer/scripts/delete-expired-images.sh <your-project> >> ~/.local/state/delete-expired-images.log 2>&1
```

`-n` lists what it would delete without deleting anything. Images without the
label are left alone. Change the limit with `-var image_ttl_hours=168`, or
build an image that never expires with `-var image_ttl_hours=0`.

Steps 2 and 2b need the source image, so once it has expired, run step 1 again
before rebuilding (17 minutes, $0.05). A development VM keeps working after
its image is deleted: its disk is a copy.

To delete an image sooner, for example the source image once the build images
exist (it costs $1.06 a month):

```bash
gcloud compute images list --no-standard-images --format="table(name,family,labels)"
gcloud compute images delete \
  "$(gcloud compute images describe-from-family fuchsia-source --format='value(name)')"
```

### 4. Create an x64 development VM

A 22-core Spot VM booted from the newest x64 build image, to change Fuchsia or the
Debian image and rebuild incrementally. Nested virtualization is on so the
Fuchsia emulator can run on it. Costs $0.44 an hour while running ($0.40 VM +
$0.04 disk).

```bash
gcloud compute instances create fuchsia-dev-x64 \
  --zone=us-central1-a \
  --machine-type=c3-standard-22 \
  --image-family=fuchsia-build-x64 \
  --image-project=<your-project> \
  --boot-disk-size=300GB \
  --boot-disk-type=pd-balanced \
  --provisioning-model=SPOT \
  --max-run-duration=2h \
  --instance-termination-action=STOP \
  --enable-nested-virtualization
```

`--max-run-duration=2h` makes Google stop the VM after 2 hours of running, so
a forgotten VM can't run up a bill. Stopping keeps the disk and your work;
start the VM again to get another 2 hours (see below). Pick a different limit
when creating the VM, or change it while the VM is stopped:

```bash
gcloud compute instances set-scheduling fuchsia-dev-x64 --zone=us-central1-a \
  --max-run-duration=4h
```

Log in and switch to the user that owns the checkout:

```bash
gcloud compute ssh fuchsia-dev-x64 --zone=us-central1-a
sudo -iu fuchsia
cd ~/fuchsia
```

The checkout is on the `debian-gui` branch with the patches applied, and
`fx set` is already done. Make changes and rebuild with `fx build`. To rebuild
the Debian image, copy `rootfs/` to the VM, run `sudo rootfs/build-rootfs.sh
~/fuchsia/local/debian_x64.tar` (as root it needs neither Docker nor
user namespaces), and `fx build` again.

Don't run `jiri update` here. It pulls the latest source instead of the
pinned revision and rebuilds most of the tree.

The first build after creating the VM is slower than later ones, because the
disk loads data from the image in the background.

Google can stop a Spot VM at any time, and stops this one after 2 hours of
running. The disk is kept; start it again with
`gcloud compute instances start fuchsia-dev-x64 --zone=us-central1-a`.

To try a change in the emulator on your own computer, make a new zip (or
bundle) on the VM and copy it over:

```bash
# On the VM, as the fuchsia user, with this repo's scripts/ and emulator/ copied over:
scripts/export-qemu-zip.sh /tmp/fuchsia-qemu-x64.zip
scripts/export-emulator.sh /tmp/fuchsia-emulator-x64.tar.zst
# On your computer:
gcloud compute scp fuchsia-dev-x64:/tmp/fuchsia-qemu-x64.zip . --zone=us-central1-a
```

### 5. Delete the development VM

Deleting the VM also deletes its disk. Anything not pushed somewhere else (a
git branch, Gerrit, or copied off with `gcloud compute scp`) is lost.

```bash
gcloud compute instances delete fuchsia-dev-x64 --zone=us-central1-a
```

To keep your work between sessions instead, stop the VM rather than deleting
it. A stopped VM isn't billed for CPU, but its 300 GB disk costs $30 a
month.

```bash
gcloud compute instances stop fuchsia-dev-x64 --zone=us-central1-a
```

## Without Google Cloud

On any Linux x64 machine with a Fuchsia checkout at the pinned revision (for
arm64, see the end of this section):

```bash
# Debian image. As a regular user, mmdebstrap's unshare mode needs:
#   sudo apt install mmdebstrap uidmap
#   sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 $USER
rootfs/build-rootfs.sh ~/fuchsia/local/debian_x64.tar

cd ~/fuchsia
git checkout -b debian-gui
git am --3way /path/to/debian-on-fuchsia/patches/*.patch
cat > local/BUILD.gn <<'EOF'
import("//build/assembly/developer_overrides.gni")

assembly_developer_overrides("debian_gui") {
  base_packages = [ "//src/starnix/containers/stardev:pkg" ]
  platform = {
    graphics = {
      vulkan_icd = {
        allow_lavapipe = true
      }
    }
  }
}
EOF
fx set workbench_eng.x64 --release \
  --with //src/starnix/containers/stardev \
  --args 'stardev_path = "//local/debian_x64.tar"' \
  --args 'workbench_session_autostart_stardev = true' \
  --args 'starnix_enable_console_tool = true' \
  --assembly-override //local:debian_gui
fx build
sed 's/"pointing_device":"touch"/"pointing_device":"mouse"/' \
  out/workbench_eng.x64-release/obj/products/workbench/workbench_eng.x64/product_bundle/virtual_devices/workbench_emu.json \
  > /tmp/workbench_emu_mouse.json
fx ffx emu start --net user --device /tmp/workbench_emu_mouse.json
```

Without KVM, start the emulator with
`--engine qemu --accel none --headless --dev-config <file with {"args": ["-cpu", "max"]}>`
instead; QEMU's software emulation hangs in the boot shim with the default
Haswell CPU model.

For arm64, build the Debian image for arm64 (as root, or as a user with
`mmdebstrap` set up as above; both need `qemu-user-static`, which registers
itself with `binfmt_misc`), use the `workbench_eng.arm64` product in its own
build directory, and export the zip from it (the `//local:debian_gui`
override above already enables lavapipe, which arm64 needs):

```bash
sudo apt install qemu-user-static
ARCH=arm64 rootfs/build-rootfs.sh ~/fuchsia/local/debian_arm64.tar
cd ~/fuchsia
fx --dir out/workbench_eng.arm64-release set workbench_eng.arm64 --release \
  --with //src/starnix/containers/stardev \
  --args 'stardev_path = "//local/debian_arm64.tar"' \
  --args 'workbench_session_autostart_stardev = true' \
  --args 'starnix_enable_console_tool = true' \
  --assembly-override //local:debian_gui
fx --dir out/workbench_eng.arm64-release build
/path/to/debian-on-fuchsia/scripts/export-qemu-zip.sh -d out/workbench_eng.arm64-release /tmp/fuchsia-qemu-arm64.zip
```

`fx set` makes the new directory the default one; `fx use
out/workbench_eng.x64-release` switches back. In the emulator under `ffx`
(`fx --dir out/workbench_eng.arm64-release ffx emu start --engine qemu --accel
none --headless ...`), `ffx log` works as on x64.

## Run the Packer pipeline locally

`packer/local-x64/` runs the same two provisioning scripts as the Google Cloud
templates (`packer/source/scripts/provision.sh`, then
`packer/scripts/build.sh`) in a local Docker or Podman container, and
copies `fuchsia-qemu-x64.zip` and `fuchsia-emulator-x64.tar.zst` to
`packer/local-x64/output/`. Use it to test changes to the automation without a
cloud project. It needs Docker, or Podman with `podman-docker`, about 250 GB
of free disk, and a lot of CPU: the build runs without remote execution. On
a 64-core machine the whole run took 1 hour 12 minutes.

```bash
cd packer/local-x64
packer init .
packer build . 2>&1 | tee build.log
```

The container is privileged, because mmdebstrap mounts `/proc`, `/sys` and
`/dev` in the Debian chroot it builds, and is discarded at the end.

### The arm64 pipeline

`packer/local-arm64/` does the same for arm64 and copies
`fuchsia-qemu-arm64.zip` to `packer/local-arm64/output/`. On the same 64-core
machine, in rootless Podman on Linux 7.1, the whole run took 1 hour 20 minutes:

```bash
cd packer/local-arm64
packer init .
packer build . 2>&1 | tee build.log
```

`build.sh` registers `qemu-user-static` with `binfmt_misc` in the container. A
privileged Docker container shares the host's `binfmt_misc`. A rootless Podman
container on Linux 6.7 or newer gets its own instance, so the host isn't
touched; with older kernels, register `qemu-user-static` on the host first.

## Updating the patches

The patches are `git format-patch` output of the `debian-gui` branch:

```bash
cd ~/fuchsia
git rebase origin/main   # or the new pinned revision; fix conflicts
git format-patch -o /path/to/debian-on-fuchsia/patches "$(git merge-base HEAD origin/main)"
```

## Known issues

- `ffx target screenshot` keeps the zero alpha byte that Xorg writes into XRGB
  pixels, so the PNG looks blank in most viewers. `run-emulator.sh screenshot`
  makes the alpha opaque with `scripts/opaque-png.py`.
- Changes inside the container (files, packages) don't survive a restart: the
  root filesystem is a writable overlay recreated each time the container
  starts.
- apt runs its download and verification methods as root
  (`/etc/apt/apt.conf.d/90starnix-sandbox`): in apt's `_apt` sandbox, signature
  checks fail under Starnix ("At least one invalid signature was encountered").
- `/etc/resolv.conf` is static: `10.0.2.3` is the DNS server of QEMU's (and
  `ffx emu --net user`'s) user-mode network. On other networks the fallback,
  `8.8.8.8`, answers after a 2-second timeout; edit the file if neither works.
- systemd logs errors about attaching BPF firewall programs to service cgroups
  (Starnix only supports that on the root cgroup); the services still start.
  systemd also logs to `/dev/kmsg`, so `ffx log` shows it.
- `systemctl status` on the desktop services may warn that their unit files
  changed on disk and suggest `systemctl daemon-reload`; they didn't, and the
  warning is harmless.
- The 2560x1440 desktop may not fit on the screen:
  - In QEMU's GTK window (QEMU's default display), the window doesn't fit on
    screens smaller than 2560x1440, and part of the desktop is cut off.
    `run-qemu.sh` therefore opens an SDL window (`-display sdl`), which can be
    resized and scales the desktop to fit. Pass `-display sdl` when running
    QEMU by hand, or use a smaller `RES`.
  - In the emulator bundle (AEMU), the desktop appeared scaled up by about a
    quarter in `run-emulator.sh screenshot`, with the bottom, including
    Fluxbox's toolbar, cut off.
- Chromium (`apt install chromium`) runs with `--no-sandbox`, set in
  `/etc/chromium.d/starnix` from the overlay: its sandbox needs user
  namespaces or a setuid helper. It shows a bar about the flag, and logs
  harmless D-Bus and netlink errors.
- Firefox (`apt install firefox-esr`) works, but its sandbox can't create user
  namespaces (`clone()` with `CLONE_NEWUSER` fails with `ENOSYS`), so it runs
  with a weaker sandbox and says so in a bar. It also logs that `dbus-launch`
  is missing, which is harmless, and renders in software, since the container
  has no GPU.
- `strace` can attach to a running process, but programs started under it can
  hang (Firefox did); use logs (`MOZ_LOG`, `ffx log`) instead.
- arm64 has been run in software emulation on x64 hosts and with
  Hypervisor.framework on an Apple Silicon Mac (v0.0.5 by the maintainer;
  v0.0.6 boot-looped there, see patch `0016`). KVM on arm64 Linux hosts is
  untested. There is no arm64 emulator bundle. Software emulation doesn't
  catch faults that only hardware raises, such as alignment faults on Device
  memory.
- On macOS, QEMU prints `audio: Can not open 'adc'` when Core Audio's input
  can't be opened (no microphone permission). Playback still works.
- Chocolate Doom (`apt install chocolate-doom freedoom`) can abort right after
  `ST_Init` with `LLVM ERROR: 64-bit code requested on a subtarget that doesn't
  support it!`, which comes from Mesa's llvmpipe OpenGL renderer. Seen with
  v0.0.5 under KVM (QEMU 10.0.13, Intel Core i5-9300H host); the same command
  ran on v0.0.2 on that host. The guest's `/proc/cpuinfo` does list `lm`. The
  cause hasn't been found. Mesa's non-LLVM renderer works, with correct colors,
  but is slow:
  `GALLIUM_DRIVER=softpipe /usr/games/chocolate-doom -iwad /usr/share/games/doom/freedoom1.wad -window -nosound`
  (the [Doom demo](demo/v0.0.5-doom.mp4) runs it this way).
- systemd can't detect that it runs in a container (Starnix starts init with
  an empty environment), so units that would be skipped in a container are
  masked by name instead.
