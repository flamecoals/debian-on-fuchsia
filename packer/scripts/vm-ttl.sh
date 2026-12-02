#!/bin/bash
# Startup script for the Packer build VMs: deletes the VM and its boot disk
# once it has been running for the `vm-ttl-minutes` metadata value, so a VM
# left behind (for example, when the machine running Packer goes to sleep or
# loses its connection mid-build) stops costing money.
#
# Google's own run-time limit (max_run_duration) would be simpler, but it
# needs the Spot provisioning model, and the Packer plugin can only create
# legacy preemptible VMs. This does the same from inside the VM.
#
# Packer runs this before provisioning and waits for it, so it only arms a
# transient systemd timer and returns. The timer and the script it runs live
# in /run (tmpfs), so neither ends up in the saved image. When Packer stops
# the VM to save the image, the timer goes away with it.
set -euo pipefail

md=http://metadata.google.internal/computeMetadata/v1
minutes="$(curl -sf -H 'Metadata-Flavor: Google' "$md/instance/attributes/vm-ttl-minutes" || true)"
if [[ -z "$minutes" || "$minutes" == 0 ]]; then
  echo "vm-ttl: no vm-ttl-minutes metadata; not arming"
  exit 0
fi

cat > /run/vm-ttl-delete.sh <<'EOF'
#!/bin/bash
# Deletes this VM and its boot disk through the Compute Engine API, using the
# VM's service account. Falls back to powering off, which at least stops the
# VM from being billed for CPU and memory.
set -u
md=http://metadata.google.internal/computeMetadata/v1
get() { curl -sf -H 'Metadata-Flavor: Google' "$md/$1"; }
json() { python3 -c "import json,sys; print(json.load(sys.stdin)$1)"; }

token="$(get instance/service-accounts/default/token | json '["access_token"]')"
project="$(get project/project-id)"
zone="$(get instance/zone)"; zone="${zone##*/}"
name="$(get instance/name)"
disk="$(get instance/disks/0/device-name)"
api="https://compute.googleapis.com/compute/v1/projects/$project/zones/$zone"
auth="Authorization: Bearer $token"

logger -t vm-ttl "time limit reached; deleting $name and its boot disk $disk"
# Packer creates the boot disk with auto-delete off (it turns the disk into an
# image after the VM is gone), so turn it on first, then delete the VM.
if op="$(curl -sf -X POST -H "$auth" -H 'Content-Length: 0' \
    "$api/instances/$name/setDiskAutoDelete?autoDelete=true&deviceName=$disk" | json '["name"]')"; then
  curl -sf -X POST -H "$auth" -H 'Content-Length: 0' "$api/operations/$op/wait" > /dev/null || true
fi
curl -sf -X DELETE -H "$auth" "$api/instances/$name" > /dev/null && exit 0

logger -t vm-ttl "deleting $name failed; powering off instead"
systemctl poweroff
EOF

# /run is mounted noexec, so run the script through bash.
systemd-run --unit=vm-ttl --on-active="${minutes}min" /bin/bash /run/vm-ttl-delete.sh
echo "vm-ttl: this VM deletes itself in $minutes minutes"
