# Releasing

Follow this checklist for every release. Copy it into the release's tracking
issue (or a scratch file), tick items as you go, and write down anything you
skipped and why. A release is the GitHub release page with four files:
`fuchsia-qemu-x64.zip`, `fuchsia-qemu-arm64.zip`,
`fuchsia-emulator-x64.tar.zst` and `SHA256SUMS`.

Versions are `vMAJOR.MINOR.PATCH`. Bump PATCH for fixes, MINOR for new
features or renamed files. Name demos for the version that was recorded,
e.g. `demo/v0.1.1-firefox.mp4`.

## Changes and releases are built differently

**Changes** (new patches, fixes, a new Debian image, moving the pinned
integration revision) are made and tested locally, in a Fuchsia checkout you
keep between builds. After the first full build, `fx build` only rebuilds
what changed and takes minutes, so you can edit, build and run in a loop:

1. Check out the pinned revision, or the new one when moving the pin, and
   apply `patches/` on a `debian-gui` branch (see
   [Develop locally](DEVELOPMENT.md#develop-locally)).
   When moving the pin, rebase `debian-gui` onto the new revision and fix the
   conflicts.
2. Change, `fx build`, make a zip with `scripts/export-qemu-zip.sh`, run it,
   and repeat. Rebuild the Debian image with `rootfs/build-rootfs.sh` when
   `rootfs/` changes.
3. Export the branch back to the repo with `git format-patch` (see
   [Updating the patches](DEVELOPMENT.md#updating-the-patches)) and commit
   the patches together with the other changes. When the pin moved, commit
   the new value in all five `.pkr.hcl` templates in the same change.

**Releases** are built with Packer, locally (`packer/local-x64` and
`packer/local-arm64`), from the commit being released. Packer starts from an
empty container, checks out Fuchsia at the pin, applies `patches/`, builds
the Debian image and does a clean build. That proves the repo alone produces
the release, with nothing left over from the development checkout. It takes
hours, not minutes, because nothing is reused between runs.

## 1. Before building

- [ ] `main` is clean and pushed. Everything the release needs is in it.
- [ ] List the changes since the last tag (`git log --oneline <last-tag>..main`)
      and start the release notes from them (see [Release notes](#release-notes)).
- [ ] The pinned `integration_revision` has the same value in all five
      templates: `packer/source`, `packer/build-x64`, `packer/build-arm64`,
      `packer/local-x64` and `packer/local-arm64`.
- [ ] If the pin or the patches changed, `patches/` was exported from the
      branch you tested, so the repo has exactly what you ran.
- [ ] If the pin moved, the "Pinned source revision" section of DEVELOPMENT.md
      names the new integration and fuchsia.git revisions and their date, and
      the "By hand" steps use the new commit.
- [ ] The DEVELOPMENT.md patch table lists every file in `patches/`, with the
      right count ("`0005` to `00NN`").
- [ ] README.md and DEVELOPMENT.md match what's being released: file names,
      tested QEMU versions, timings, Known issues.
- [ ] Nothing secret is committed. The only private key should be the
      container's SSH host key, `rootfs/overlay/etc/ssh/ssh_host_ed25519_key`,
      which is public on purpose.

## 2. Build

Run the two builds one after the other, from a clean checkout of the commit
being released. Each needs about 250 GB of free disk and Docker, or Podman
with `podman-docker`.

```bash
git status                       # clean, at the release commit
cd packer/local-x64 && packer init . && packer build . 2>&1 | tee build.log
cd ../local-arm64 && packer init . && packer build . 2>&1 | tee build.log
```

- [ ] `packer/local-x64` finished. `output/` has `fuchsia-qemu-x64.zip` and
      `fuchsia-emulator-x64.tar.zst`.
- [ ] `packer/local-arm64` finished. `output/` has `fuchsia-qemu-arm64.zip`.
- [ ] From each `build.log`, note the fuchsia.git revision, the `fx build`
      time and the peak memory for the release notes. Compare them with the
      last release.
- [ ] Note the commit the files were built from (`git rev-parse HEAD`). It's
      the commit to tag.

A patch that doesn't apply, or any other failure, stops the build. Fix it in
the development checkout, commit, and start both builds again.

## 3. Check the files

- [ ] `SHA256SUMS` covers the three files:
      `sha256sum fuchsia-qemu-x64.zip fuchsia-qemu-arm64.zip fuchsia-emulator-x64.tar.zst > SHA256SUMS`.
- [ ] Each zip unpacks to `fuchsia-qemu-<arch>/` with the boot shim,
      `fuchsia.zbi`, `fxfs.qcow2`, `run-qemu.sh`, `README.txt` and
      `BUILD_INFO.txt`.
- [ ] `BUILD_INFO.txt` names the expected fuchsia.git revision, the
      debian-on-fuchsia commit, the local patches and the GN args, in both
      zips and in the bundle.
- [ ] Sizes are close to the last release's. A big jump means something
      was added or dropped by accident.

## 4. Test

Test the exact files that will be uploaded: either the files you'll attach,
or, after a draft upload, the files downloaded back from GitHub.

### Where

| Target | How | Required |
|---|---|---|
| x64 zip, KVM | `./run-qemu.sh` on a Linux x64 host | Yes |
| x64 zip, no KVM | `ACCEL=tcg ./run-qemu.sh`, or a host without `/dev/kvm` | Boot and desktop only |
| arm64 zip, emulated | `./run-qemu.sh` on a Linux x64 host | Yes |
| arm64 zip, Apple Silicon | `./run-qemu.sh` on a Mac (Hypervisor.framework), by hand | No, but run it when a Mac is available: TCG doesn't catch alignment faults ([#1](https://github.com/flamecoals/debian-on-fuchsia/issues/1)). Say in the notes whether it was run |
| arm64 zip, KVM on arm64 Linux | | Untested; say so in the notes |
| x64 emulator bundle | `./run-emulator.sh start`, with KVM (AEMU window) and with `--headless` | Yes |

Also run the x64 zip on the oldest QEMU the README lists (7.2) and the newest
one you have, and update the tested versions in the README.

### What

Run all of these on every required target, unless the line says otherwise.
Record timings next to the previous release's.

**Boot and desktop**

- [ ] The desktop comes up: Fluxbox's toolbar and an xterm logged in as
      `debian`. Note the time (x64 with KVM about 1 minute; arm64 emulated
      3.5 to 5 minutes).
- [ ] The serial log in the terminal shows no kernel panic, and no reboot loop.
- [ ] Text and the cursor are HiDPI-sized (192 dpi, 48-pixel cursor).
- [ ] The SDL window can be resized and scales the desktop. `RES=1920x1080`
      gives a desktop of that size.
- [ ] `MEM=5120` boots.

**Input**

- [ ] Typing in the xterm works, including Shift, Ctrl-C and arrow keys.
- [ ] The mouse moves the pointer and clicks focus windows and open the
      Fluxbox menu.
- [ ] The mouse wheel scrolls, and moving the mouse after scrolling doesn't
      keep scrolling (patch `0006`).

**System**

- [ ] `systemctl --failed` lists no units that weren't failing in the last
      release.
- [ ] `journalctl -b` works (journald running, patch `0007`).
- [ ] `sudo true` asks for the password `debian` and succeeds.
- [ ] `hostname` prints `debian`. `ip addr` and `ip route` show Fuchsia's
      interface.

**Network**

- [ ] `ip route get 1.1.1.1` answers right away (patch `0008`).
- [ ] `getent hosts deb.debian.org` resolves.
- [ ] `sudo apt update` finishes with no signature errors.
- [ ] `sudo apt install chromium firefox-esr chocolate-doom freedoom` finishes.
      Note the time (x64 under a minute; arm64 emulated about 10 minutes).

**SSH**

- [ ] `ssh -p 2222 debian@localhost` logs in with password `debian`.
- [ ] The host key is
      `ED25519 SHA256:5BSM50cVRK4YinI5Z92Dx59I2Hs0XGzfiA1HQAzoQwE`.
- [ ] `SSH_PORT=2223 ./run-qemu.sh` forwards the other port instead
      (one target is enough).

**Browsers**

- [ ] Chromium opens and shows Wikipedia. The `--no-sandbox`
      bar is expected.
- [ ] Firefox ESR opens Wikipedia and then at least two more pages, so its
      network stack doesn't hang after the first one (patch `0008`). Text is
      drawn on arm64 (patch `0013`). The weaker-sandbox bar is expected.

**Sound**

- [ ] With `AUDIO=wav:out.wav`, a 3-second 440 Hz tone played in the guest
      (`speaker-test -t sine -f 440 -l 1`, or `sox`/`ffmpeg`) shows up in
      `out.wav` at 440 Hz and a sensible level.
- [ ] By ear, on at least one x64 and one arm64 target, sound plays without
      stutter or loops.
- [ ] Chocolate Doom with Freedoom plays its demo with sound and music, and
      keeps the sound for a few minutes. Launch it at least 5 times on x64.
      Sound must not drop out.
- [ ] Doom's colors are right (red is red, not blue; patch `0009`). If
      llvmpipe aborts with `LLVM ERROR: 64-bit code requested`, use
      `GALLIUM_DRIVER=softpipe`. That's a known issue, not a regression.
- [ ] `AUDIO=none ./run-qemu.sh` boots, with no sound card.
- [ ] If tested on a Mac: sound plays through Core Audio and the system
      doesn't reboot when the stream starts (patch `0014`).

**Emulator bundle (x64 only)**

- [ ] `./run-emulator.sh start` boots to the desktop.
- [ ] `./run-emulator.sh screenshot desktop.png` gives a visible (not blank)
      PNG.
- [ ] `./run-emulator.sh console` gives a bash shell in the container.
- [ ] `./run-emulator.sh ffx log --symbolize off` shows Xorg's and systemd's messages.
- [ ] `SSH_PORT=2222 ./run-emulator.sh start` then `ssh -p 2222 debian@localhost`
      works.
- [ ] `./run-emulator.sh stop` stops it.

**Shutdown and state**

- [ ] Closing the window, or Ctrl-C in the terminal, quits QEMU.
- [ ] Starting again boots normally. Packages installed in the container are
      gone after the restart, as expected.

**Self-hosted build benchmark (x64, when kernel/Starnix/Bazel/build perf changed)**

Run against `fuchsia-qemu-x64.zip` on a Linux x64 KVM host with >= 60 GiB RAM
and >= 500 GiB free disk (the same host used for the native Linux baseline):

1. Unpack `fuchsia-qemu-x64.zip`, resize the persistent Fxfs disk to 500 GiB,
   and boot the outer VM with 48 GiB RAM and 16 vCPUs:

   ```bash
   unzip fuchsia-qemu-x64.zip -d selfhost-vm && cd selfhost-vm/fuchsia-qemu-x64
   qemu-img resize fxfs.qcow2 500G
   MEM=49152 SMP=16 SSH_PORT=2222 AUDIO=none ./run-qemu.sh --headless
   ```

2. Copy this repo into `/mnt/debian-on-fuchsia` and install guest build tools
   (ephemeral across reboots):

   ```bash
   scp -P 2222 -r /path/to/debian-on-fuchsia debian@127.0.0.1:/mnt/debian-on-fuchsia
   ssh -p 2222 debian@127.0.0.1 \
     "sudo apt-get update && sudo apt-get install -y git curl unzip zip sshpass qemu-system-x86 ca-certificates python3 mmdebstrap jq"
   ```

3. Inside the VM, run the full clean self-hosted build under `/mnt` (recording
   wall-clock seconds for each stage, peak RAM/swap from `/proc/meminfo`, and
   peak `/mnt/fuchsia` disk usage):

   - Bootstrap `jiri` into `/mnt/fuchsia`, symlink `ln -sfn /mnt/fuchsia ~/fuchsia`,
     import the pinned `integration_revision`, and run
     `jiri -j=6 update -fetch-packages-timeout=120 -hook-timeout=24`.
   - `git checkout -b debian-gui && git am --3way /mnt/debian-on-fuchsia/patches/*.patch`.
   - Build the rootfs:
     `sudo /mnt/debian-on-fuchsia/rootfs/build-rootfs.sh /mnt/fuchsia/local/debian_x64.tar`.
   - Create `/mnt/fuchsia/local/BUILD.gn` (`assembly_developer_overrides("debian_gui")`)
     and run `fx set workbench_eng.x64 --release` with the standard args.
   - Time a full clean `fx build` at default concurrency.
   - Time a warm incremental `product_bundle_eng.x64` Bazel rebuild:
     `touch /mnt/fuchsia/local/debian_x64.tar && fx build //products/workbench:workbench_eng.x64_bazel_action`
     (run a second time if Bazel reports `--platforms` changed so the analysis cache is warm).
   - Export `/mnt/selfhost-x64.zip` with `scripts/export-qemu-zip.sh -d out/workbench_eng.x64-release /mnt/selfhost-x64.zip`.
   - Unzip `/mnt/selfhost-x64.zip` and boot it inside the outer VM
     (`MEM=4096 SMP=4 SSH_PORT=2223 AUDIO=none ./run-qemu.sh --headless`),
     time SSH readiness, and verify `chocolate-doom` + `freedoom` under `GALLIUM_DRIVER=softpipe`.

- [ ] Clean self-hosted `fx build`, warm incremental Bazel time, peak RAM/swap,
      peak disk, and nested TCG boot + Doom results recorded.
- [ ] Added the new version's column and section to
      [docs/nested-and-self-hosted-report.md](docs/nested-and-self-hosted-report.md)
      without removing previous versions' measurements, and added the new bar to
      [docs/self-hosted-build-times.svg](docs/self-hosted-build-times.svg).

### When something fails

Fix it and rebuild, or list it as a known issue in DEVELOPMENT.md and the
release notes. Never ship a regression without saying so. Anything that worked
in the previous release and doesn't now is a regression.

## 5. Publish

- [ ] Tag the commit the files were built from:
      `git tag -a vX.Y.Z <commit> -m vX.Y.Z && git push origin vX.Y.Z`. If you
      tag a later commit, the notes must name the build commit and say what's
      different.
- [ ] Create the release with the notes and the four files:
      `gh release create vX.Y.Z --notes-file notes.md fuchsia-qemu-x64.zip fuchsia-qemu-arm64.zip fuchsia-emulator-x64.tar.zst SHA256SUMS`.
- [ ] Download the zips and `SHA256SUMS` back from the release page and check
      them with `sha256sum -c SHA256SUMS --ignore-missing`. Check that the
      bundle on GitHub is the same size as the local file.
- [ ] The release is marked Latest, so the README's
      `releases/latest` links point to it.
- [ ] Don't change the repository's visibility as part of a release.

## 6. After the release

- [ ] Update README.md and DEVELOPMENT.md with what the tests found: timings,
      QEMU versions, known issues.
- [ ] Commit new demos as `demo/vX.Y.Z-<what>.mp4` (or `.png`/`.gif`). If the
      README's main demo changes, update its link and alt text.
- [ ] Close the issues the release fixes, with a link to the release.
- [ ] Delete local test copies and VM disks.

## Release notes

Use this structure (see
[v0.1.0](https://github.com/flamecoals/debian-on-fuchsia/releases/tag/v0.1.0)):

```markdown
One or two sentences: what this release is.

## Downloads

| File | What |
|---|---|
| `fuchsia-qemu-x64.zip` | Boot images for a plain QEMU on x64 (Intel/AMD), with `run-qemu.sh`. Uses KVM when available |
| `fuchsia-qemu-arm64.zip` | The same for arm64 (`qemu-system-aarch64`): software emulation on any host, hvf on Apple Silicon |
| `fuchsia-emulator-x64.tar.zst` | `ffx` emulator bundle for Linux x64: product bundle, `ffx`, AEMU and QEMU |
| `SHA256SUMS` | Checksums of the files above |

Quick start (x64, Debian or Ubuntu):

    sudo apt install qemu-system-x86 qemu-system-gui unzip
    unzip fuchsia-qemu-x64.zip && ./fuchsia-qemu-x64/run-qemu.sh

The desktop's xterm is logged in as `debian` (password `debian`). See the README for arm64, SSH and the other ways to run it.

## Changes since vX.Y.Z

- User-visible changes first, then build and automation changes.
- Renamed files or changed defaults, said plainly.

## Tested on

- Which targets from RELEASE.md were run, and which weren't.

## Known issues

- New ones, and links to the full list in DEVELOPMENT.md.

## Built from

- Fuchsia base: `<fuchsia.git revision>` (integration `<x64>` for x64, `<arm64>` for arm64)
- Products: `workbench_eng.x64` and `workbench_eng.arm64`, `compilation_mode = "release"`
- debian-on-fuchsia: `<build commit>`
- Debian 12 (bookworm) root filesystem

Fuchsia changes: the NN patches in `patches/`, described in DEVELOPMENT.md.

This is a personal project and not an official Google product.
```
