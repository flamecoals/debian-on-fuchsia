> [!WARNING]
> This is a personal project and not an official Google product. It is not
> affiliated with or endorsed by Google. All opinions are my own and do not
> reflect the views or policies of Google.

# debian-on-fuchsia

Run an unmodified Debian userspace graphically on [Fuchsia](https://fuchsia.dev):
Xorg, a window manager and a terminal from stock Debian packages, running in a
[Starnix](https://fuchsia.dev/fuchsia-src/concepts/starnix) container and shown
in the workbench session of the Fuchsia emulator. Debian boots with systemd,
`apt install` works, and Firefox or Chromium installed with apt browse the web.
Sound plays through Fuchsia's audio driver to your speakers, and you can log in
over SSH. There are x64 and arm64 builds.

![Debian 12 booting on Starnix in the Fuchsia emulator, installing Chocolate Doom and Freedoom with apt and starting Doom to its main menu, with correct colors](demo/v0.0.5-doom.gif)

[Watch the full-quality MP4](demo/v0.0.5-doom.mp4). More demos are in [`demo/`](demo/).

![Firefox ESR, installed with apt in the Debian container, showing the Wikipedia article on Fuchsia](demo/v0.0.3-firefox-wikipedia.png)

![Chromium, installed with apt in the Debian container, showing the Wikipedia article on Chromium](demo/v0.0.5-chromium-wikipedia.png)

How it works, the Fuchsia patches, the build automation and known issues are in
[DEVELOPMENT.md](DEVELOPMENT.md).

## How to run

1. Download `fuchsia-qemu-x64.zip` for x64 or `fuchsia-qemu-arm64.zip` for arm64
   from the
   [latest release](https://github.com/flamecoals/debian-on-fuchsia/releases/latest).

2. Install QEMU. On Debian or Ubuntu:

   ```bash
   sudo apt install qemu-system-x86 qemu-system-gui unzip    # x64
   sudo apt install qemu-system-arm qemu-system-gui unzip    # arm64
   ```

3. Unzip it and start it:

   ```bash
   unzip fuchsia-qemu-x64.zip && ./fuchsia-qemu-x64/run-qemu.sh
   ```

   For arm64, use `fuchsia-qemu-arm64.zip` and `./fuchsia-qemu-arm64/run-qemu.sh`.

Other ways to run it, including the `ffx` emulator bundle and building it from
scratch, are in [DEVELOPMENT.md](DEVELOPMENT.md#more-ways-to-run).

## Logging in and SSH

The desktop's xterm is logged in as the user **`debian`**, password
**`debian`**. It's an administrator: `sudo` asks for that password (for
example `sudo apt install firefox-esr`).

The container runs an OpenSSH server on port 2222 (Fuchsia's own SSH server
has port 22). `run-qemu.sh` forwards port 2222 on your machine's localhost to
it, so once the desktop is up:

```bash
ssh -p 2222 debian@localhost        # password: debian
```

The host key is the same in every copy of the image, so `ssh` remembers it
after the first login and doesn't warn when the container restarts:
`ED25519 SHA256:5BSM50cVRK4YinI5Z92Dx59I2Hs0XGzfiA1HQAzoQwE`. With the
emulator bundle, start it with `SSH_PORT=2222` (see
[DEVELOPMENT.md](DEVELOPMENT.md#2-with-the-prebuilt-ffx-emulator-bundle)).

> [!WARNING]
> That key's private half is in this repository and the password is well
> known, so this is only safe on localhost. Don't forward the port to a
> network others can reach.

## Self-hosted build performance

`debian-on-fuchsia` can check out and build itself (`workbench_eng.x64-release`
plus the Debian rootfs) from source inside the VM. Click the chart below for the
full [Nested Virtualization & Self-Hosted Fuchsia Build Report](docs/nested-and-self-hosted-report.md):

[![Self-hosted clean fx build time by version compared to native Linux](docs/self-hosted-build-times.svg)](docs/nested-and-self-hosted-report.md)
