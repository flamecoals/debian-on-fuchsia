#!/bin/sh
# Runs inside the new root filesystem (chroot) at the end of build-rootfs.sh:
# configures stock Debian for a Starnix container booted by systemd.
set -eu

# mmdebstrap copies the build host's /etc/hostname and /etc/resolv.conf; use
# the container's own. The resolvers: QEMU's user-mode network (also what
# `ffx emu --net user` uses) answers DNS at 10.0.2.3; a public resolver is the
# fallback on other networks. Starnix shares Fuchsia's network stack, so the
# interface, address and default route come from Fuchsia.
echo debian > /etc/hostname
cat > /etc/hosts <<'HOSTS'
127.0.0.1	localhost
127.0.1.1	debian
::1		localhost ip6-localhost ip6-loopback
ff02::1		ip6-allnodes
ff02::2		ip6-allrouters
HOSTS
cat > /etc/resolv.conf <<'RESOLV'
nameserver 10.0.2.3
nameserver 8.8.8.8
options timeout:2 attempts:2
RESOLV

# The desktop's user: debian, password debian, an administrator (sudo). Its
# home starts from /etc/skel (the Fluxbox configuration in the overlay).
useradd --create-home --shell /bin/bash --groups sudo,audio,video debian
echo debian:debian | chpasswd

# The SSH server listens on 2222 (sshd_config.d/starnix.conf) with the fixed
# host key from the overlay. Package installation generated other host keys;
# drop them, and make the private key readable by root only (the overlay is
# added world-readable).
rm -f /etc/ssh/ssh_host_rsa_key* /etc/ssh/ssh_host_ecdsa_key*
chmod 600 /etc/ssh/ssh_host_ed25519_key

# Boot to the desktop: Xorg and Fluxbox are systemd services. PulseAudio runs
# system-wide; sshd is enabled by its package.
systemctl set-default graphical.target
systemctl enable starnix-xorg.service starnix-desktop.service starnix-pulseaudio.service ssh.service

# Units that can't work in a Starnix container: no udev or kernel modules,
# Fuchsia owns the hardware, the clock and the network configuration, the
# root filesystem is set up by Starnix, and there are no virtual consoles or
# kernel audit.
systemctl mask \
  systemd-udevd.service systemd-udevd-control.socket systemd-udevd-kernel.socket \
  systemd-udev-trigger.service systemd-udev-settle.service systemd-hwdb-update.service \
  systemd-modules-load.service kmod-static-nodes.service \
  systemd-sysctl.service systemd-remount-fs.service systemd-fsck-root.service \
  systemd-random-seed.service systemd-pstore.service systemd-binfmt.service \
  systemd-firstboot.service systemd-machine-id-commit.service systemd-journald-audit.socket \
  systemd-timesyncd.service systemd-networkd.service systemd-networkd.socket \
  networking.service ifupdown-pre.service \
  sys-kernel-config.mount sys-kernel-debug.mount sys-kernel-tracing.mount \
  sys-fs-fuse-connections.mount dev-hugepages.mount dev-mqueue.mount \
  proc-sys-fs-binfmt_misc.automount \
  getty@tty1.service getty-static.service serial-getty@.service console-getty.service \
  keyboard-setup.service console-setup.service setvtrgb.service \
  apt-daily.timer apt-daily-upgrade.timer e2scrub_all.timer e2scrub_reap.service \
  fstrim.timer man-db.timer
