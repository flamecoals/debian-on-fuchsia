#!/usr/bin/env bash
# Deletes the project's images whose `expires-at` label is in the past.
#
# Compute Engine images have no time limit of their own, so the Packer
# templates label each image they make with
# expires-at=YYYYMMDD-hhmm (UTC), image_ttl_hours after the build, and this
# script deletes the expired ones. Run it on a schedule, for example hourly
# from cron on a machine with gcloud logged in:
#
#   17 * * * * /path/to/debian-on-fuchsia/packer/scripts/delete-expired-images.sh <your-project>
#
#   packer/scripts/delete-expired-images.sh [-n] [PROJECT]
#
# -n lists what would be deleted without deleting it. PROJECT defaults to
# gcloud's configured project. Images without the label are never touched.
set -euo pipefail

dry_run=false
if [[ "${1:-}" == -n ]]; then
  dry_run=true
  shift
fi
project="${1:-$(gcloud config get-value project 2>/dev/null)}"
[[ -n "$project" ]] || { echo "no project given or configured" >&2; exit 1; }

now="$(date -u +%Y%m%d-%H%M)"
# Labels sort as text in the same order as the times they hold.
expired="$(gcloud compute images list --project="$project" --no-standard-images \
  --filter="labels.expires-at:* AND labels.expires-at<=$now" \
  --format="value(name)" --verbosity=error)"

if [[ -z "$expired" ]]; then
  echo "$(date -u +%FT%TZ) no expired images in $project"
  exit 0
fi
for image in $expired; do
  if $dry_run; then
    echo "would delete $image"
  else
    echo "$(date -u +%FT%TZ) deleting $image"
    gcloud compute images delete "$image" --project="$project" --quiet
  fi
done
