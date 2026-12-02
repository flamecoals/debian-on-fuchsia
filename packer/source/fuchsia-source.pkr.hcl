// Builds a Debian Compute Engine image containing a Fuchsia source checkout,
// following https://fuchsia.dev/fuchsia-src/get-started/get_fuchsia_source
//
// Authenticates with Application Default Credentials:
//
//   gcloud auth application-default login
//   packer init . && packer build -var project_id=MY_PROJECT .
//
// The result is the starting point for ../build-x64, which runs `fx build`.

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
  default = "c3-standard-8"
}

variable "source_image_family" {
  type    = string
  default = "debian-13"
}

variable "disk_size_gb" {
  type    = number
  default = 200
}

variable "image_family" {
  type    = string
  default = "fuchsia-source"
}

variable "user" {
  type    = string
  default = "fuchsia"
}

// Integration commit to check out, for reproducible builds. Empty follows the
// latest commit. Keep in sync with ../build-x64: 48cc2dc8 pins fuchsia.git at
// 2c3544d98fe (2026-11-25), which the patches in ../../patches apply to.
variable "integration_revision" {
  type    = string
  default = "48cc2dc852c34f38258ef2a58d2e9420d6c53e26"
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

source "googlecompute" "debian" {
  project_id              = var.project_id
  zone                    = var.zone
  machine_type            = var.machine_type
  source_image_family     = var.source_image_family
  source_image_project_id = ["debian-cloud"]
  // C3 machines don't support pd-standard.
  disk_type    = "pd-balanced"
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
  sources = ["source.googlecompute.debian"]

  provisioner "shell" {
    environment_vars = ["FUCHSIA_USER=${var.user}", "INTEGRATION_REVISION=${var.integration_revision}"]
    execute_command  = "chmod +x {{ .Path }}; sudo {{ .Vars }} {{ .Path }}"
    script           = "${path.root}/scripts/provision.sh"
  }
}
