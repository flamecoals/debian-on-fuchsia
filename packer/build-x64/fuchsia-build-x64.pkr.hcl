// Builds Fuchsia with `fx build` on top of the image produced by ../source,
// following https://fuchsia.dev/fuchsia-src/get-started/build_fuchsia
//
// Authenticates with Application Default Credentials:
//
//   gcloud auth application-default login
//   packer init . && packer build -var project_id=MY_PROJECT .

packer {
  required_plugins {
    googlecompute = {
      version = ">= 1.1.0"
      source  = "github.com/hashicorp/googlecompute"
    }
  }
}

variable "project_id" {
  type = string
}

variable "zone" {
  type    = string
  default = "us-central1-a"
}

variable "machine_type" {
  type    = string
  default = "c3-standard-88"
}

// Image family produced by ../source.
variable "source_image_family" {
  type    = string
  default = "fuchsia-source"
}

// Must be at least the source image's disk size.
variable "disk_size_gb" {
  type    = number
  default = 300
}

variable "image_family" {
  type    = string
  default = "fuchsia-build-x64"
}

variable "user" {
  type    = string
  default = "fuchsia"
}

// Arguments to `fx set`. workbench_eng enables Starnix (core doesn't). Adds
// the `stardev` container built from rootfs/ (scripts/build.sh writes
// //local/debian_x64.tar and the //local:debian_gui assembly override
// that puts it in the base image) and starts it with the workbench session.
variable "fx_set_args" {
  type    = string
  default = "workbench_eng.x64 --release --with //src/starnix/containers/stardev --args stardev_path=\"//local/debian_x64.tar\" --args workbench_session_autostart_stardev=true --args starnix_enable_console_tool=true --assembly-override //local:debian_gui"
}

// Integration commit to check out, for reproducible builds. Empty follows the
// latest commit. The patches in ../../patches are made against this one:
// 48cc2dc8 pins fuchsia.git at 2c3544d98fe (2026-11-25).
variable "integration_revision" {
  type    = string
  default = "48cc2dc852c34f38258ef2a58d2e9420d6c53e26"
}

// Debian suite of the container's root filesystem.
variable "rootfs_suite" {
  type    = string
  default = "bookworm"
}

// Local directory the emulator bundle (fuchsia-emulator-x64.tar.zst) and the
// plain QEMU zip (fuchsia-qemu-x64.zip) are downloaded to.
variable "export_dir" {
  type    = string
  default = "output"
}

// Connect over an IAP TCP tunnel instead of the VM's external IP. Needed in
// projects whose firewall only allows SSH from IAP (35.235.240.0/20).
variable "use_iap" {
  type    = bool
  default = false
}

// Hours after which the VM deletes itself, with its disk, in case Packer
// can't clean up (say the machine running it sleeps or loses its connection
// mid-build). See ../scripts/vm-ttl.sh. 0 turns it off.
variable "max_run_hours" {
  type    = number
  default = 2
}

// Hours after which the image may be deleted. Images get an expires-at label
// (UTC, YYYYMMDD-hhmm); ../scripts/delete-expired-images.sh, run on a
// schedule, deletes them once it has passed. 0 leaves the label off.
variable "image_ttl_hours" {
  type    = number
  default = 72
}

source "googlecompute" "fuchsia-x64" {
  project_id              = var.project_id
  zone                    = var.zone
  machine_type            = var.machine_type
  source_image_family     = var.source_image_family
  source_image_project_id = [var.project_id]
  // The build is I/O heavy; C3 doesn't support pd-standard anyway.
  disk_type    = "pd-ssd"
  disk_size    = var.disk_size_gb
  // Creating a 200+ GB image takes longer than the 5 minute default.
  state_timeout = "30m"
  ssh_username = "packer"
  use_iap      = var.use_iap

  // Billed at Spot prices. The plugin has no Spot provisioning model, so this
  // is a legacy preemptible VM: same price, but capped at 24 hours. Google's
  // max_run_duration needs Spot, so the max_run_hours limit is enforced by a
  // startup script instead.
  preemptible         = true
  on_host_maintenance = "TERMINATE"
  startup_script_file = "${path.root}/../scripts/vm-ttl.sh"
  metadata = {
    vm-ttl-minutes = floor(var.max_run_hours * 60)
  }

  image_name   = "${var.image_family}-${formatdate("YYYYMMDDhhmmss", timestamp())}"
  image_family = var.image_family
  image_labels = var.image_ttl_hours > 0 ? {
    expires-at = lower(formatdate("YYYYMMDD-hhmm", timeadd(timestamp(), "${var.image_ttl_hours}h")))
  } : {}
}

build {
  sources = ["source.googlecompute.fuchsia-x64"]

  // The patches, rootfs recipe and export scripts from this repo.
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
      "ARCH=x64",
      "FUCHSIA_USER=${var.user}",
      "FX_SET_ARGS=${var.fx_set_args}",
      "INTEGRATION_REVISION=${var.integration_revision}",
      "ROOTFS_SUITE=${var.rootfs_suite}",
      "REPO_DIR=/tmp/debian-on-fuchsia",
      "EXPORT_PATH=/tmp/fuchsia-emulator-x64.tar.zst",
      "EXPORT_QEMU_ZIP_PATH=/tmp/fuchsia-qemu-x64.zip",
    ]
    execute_command = "chmod +x {{ .Path }}; sudo {{ .Vars }} {{ .Path }}"
    script          = "${path.root}/../scripts/build.sh"
  }

  // Copy the emulator bundle and the QEMU zip to the machine running Packer,
  // then drop them and the repo files from the image.
  provisioner "shell-local" {
    inline = ["mkdir -p '${var.export_dir}'"]
  }
  provisioner "file" {
    direction   = "download"
    source      = "/tmp/fuchsia-emulator-x64.tar.zst"
    destination = "${var.export_dir}/fuchsia-emulator-x64.tar.zst"
  }
  provisioner "file" {
    direction   = "download"
    source      = "/tmp/fuchsia-qemu-x64.zip"
    destination = "${var.export_dir}/fuchsia-qemu-x64.zip"
  }
  provisioner "shell" {
    inline = ["sudo rm -rf /tmp/fuchsia-emulator-x64.tar.zst /tmp/fuchsia-qemu-x64.zip /tmp/debian-on-fuchsia"]
  }
}
