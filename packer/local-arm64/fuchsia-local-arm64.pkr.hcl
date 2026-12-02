// Runs the whole arm64 pipeline of ../source and ../build-arm64 in a local
// Docker or Podman container instead of on Google Cloud: Fuchsia checkout at
// the pinned integration commit, patches, arm64 Debian root filesystem (built
// with qemu-user), `fx build` for workbench_eng.arm64, and the QEMU zip, which
// is copied to `export_dir` as fuchsia-qemu-arm64.zip.
//
// Useful to test the automation without a cloud project. Nothing is kept but
// the exported zip: the container is discarded at the end.
//
//   packer init . && packer build . 2>&1 | tee build.log
//
// Needs about 250 GB of free disk in the container storage and, without RBE,
// a few hours of CPU on a machine with many cores. The arm64 Debian image
// needs qemu-user registered with binfmt_misc inside the container:
// scripts/build.sh does that, which works in a privileged Docker container,
// and in a rootless Podman one on Linux 6.7 or newer (where each user
// namespace gets its own binfmt_misc, so the host isn't touched).

packer {
  required_plugins {
    docker = {
      version = ">= 1.1.0"
      source  = "github.com/hashicorp/docker"
    }
  }
}

// Same base OS as the source image built in ../source.
variable "base_image" {
  type    = string
  default = "docker.io/library/debian:13"
}

variable "user" {
  type    = string
  default = "fuchsia"
}

// Keep in sync with ../source, ../build-x64 and ../build-arm64.
variable "integration_revision" {
  type    = string
  default = "48cc2dc852c34f38258ef2a58d2e9420d6c53e26"
}

variable "fx_set_args" {
  type    = string
  default = "workbench_eng.arm64 --release --with //src/starnix/containers/stardev --args stardev_path=\"//local/debian_arm64.tar\" --args workbench_session_autostart_stardev=true --args starnix_enable_console_tool=true --assembly-override //local:debian_gui"
}

variable "rootfs_suite" {
  type    = string
  default = "bookworm"
}

variable "export_dir" {
  type    = string
  default = "output"
}

source "docker" "fuchsia-arm64" {
  image   = var.base_image
  discard = true
  // mmdebstrap's root mode mounts /proc, /sys and /dev in the chroot it
  // builds, and scripts/build.sh mounts binfmt_misc for qemu-user.
  privileged = true
  // The default limit of 2048 processes per container (Podman, and Docker
  // with --pids-limit) is too low for `fx build` on many cores: forks fail
  // with EAGAIN.
  run_command = ["-d", "-i", "-t", "--pids-limit=-1", "--entrypoint=/bin/sh", "--", "{{.Image}}"]
}

build {
  sources = ["source.docker.fuchsia-arm64"]

  // Step 1, as in ../source: Debian packages, the build user and a pinned
  // Fuchsia checkout.
  provisioner "shell" {
    environment_vars = [
      "FUCHSIA_USER=${var.user}",
      "INTEGRATION_REVISION=${var.integration_revision}",
    ]
    execute_command = "chmod +x {{ .Path }}; env {{ .Vars }} {{ .Path }}"
    script          = "${path.root}/../source/scripts/provision.sh"
  }

  // Step 2, as in ../build-arm64.
  provisioner "shell" {
    inline = ["mkdir -p /tmp/debian-on-fuchsia"]
  }
  provisioner "file" {
    sources = [
      "${path.root}/../../emulator",
      "${path.root}/../../patches",
      "${path.root}/../../rootfs",
      "${path.root}/../../scripts",
    ]
    destination = "/tmp/debian-on-fuchsia/"
  }
  provisioner "shell" {
    environment_vars = [
      "ARCH=arm64",
      "FUCHSIA_USER=${var.user}",
      "FX_SET_ARGS=${var.fx_set_args}",
      "INTEGRATION_REVISION=${var.integration_revision}",
      "ROOTFS_SUITE=${var.rootfs_suite}",
      "REPO_DIR=/tmp/debian-on-fuchsia",
      "EXPORT_PATH=",
      "EXPORT_QEMU_ZIP_PATH=/tmp/fuchsia-qemu-arm64.zip",
    ]
    execute_command = "chmod +x {{ .Path }}; env {{ .Vars }} {{ .Path }}"
    script          = "${path.root}/../scripts/build.sh"
  }

  provisioner "shell-local" {
    inline = ["mkdir -p '${var.export_dir}'"]
  }
  provisioner "file" {
    direction   = "download"
    source      = "/tmp/fuchsia-qemu-arm64.zip"
    destination = "${var.export_dir}/fuchsia-qemu-arm64.zip"
  }
}
