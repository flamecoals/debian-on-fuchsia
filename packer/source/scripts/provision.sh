#!/usr/bin/env bash
# Provisions a Debian image with a Fuchsia source checkout, following
# https://fuchsia.dev/fuchsia-src/get-started/get_fuchsia_source
#
# Runs as root. Installs prerequisite packages and creates the build user,
# then, as that user: preflight check, bootstrap the source tree, set up
# environment variables, and bring the checkout up to date with `jiri update`, optionally
# pinned to an integration commit.
set -eo pipefail

FUCHSIA_USER="${FUCHSIA_USER:-fuchsia}"
INTEGRATION_REVISION="${INTEGRATION_REVISION-}"

# 1. Install prerequisite packages.
export DEBIAN_FRONTEND=noninteractive
apt-get update
# curl/file/git/unzip are the tutorial's prerequisites; the rest are tools
# `ffx platform preflight` shells out to.
apt-get install -y --no-install-recommends ca-certificates curl file git unzip iproute2 openssh-client pciutils
rm -rf /var/lib/apt/lists/*
git --version
useradd --create-home --shell /bin/bash "$FUCHSIA_USER"

# 2-4. Everything else runs as the unprivileged build user.
runuser -l "$FUCHSIA_USER" -c "INTEGRATION_REVISION='$INTEGRATION_REVISION' bash -s" <<'EOF'
set -eo pipefail

cd "$HOME"
mkdir -m 700 -p ~/.ssh

curl -sO https://storage.googleapis.com/fuchsia-ffx/ffx-linux-x64
chmod +x ffx-linux-x64
./ffx-linux-x64 platform preflight
rm ffx-linux-x64

# Bootstrap jiri and import the flower manifest without running an unthrottled
# `jiri update` (default concurrency can hit googlesource HTTP 429 rate limits).
curl -fsSL --retry 5 --retry-delay 10 \
  'https://fuchsia.googlesource.com/jiri/+/HEAD/scripts/bootstrap_jiri?format=TEXT' \
  | base64 --decode > bootstrap_jiri.sh
bash bootstrap_jiri.sh fuchsia
rm -f bootstrap_jiri.sh

echo 'export PATH=~/fuchsia/.jiri_root/bin:$PATH' >> ~/.bash_profile
echo 'source ~/fuchsia/scripts/fx-env.sh' >> ~/.bash_profile
export PATH=~/fuchsia/.jiri_root/bin:$PATH

cd ~/fuchsia
jiri import -name=integration flower https://fuchsia.googlesource.com/integration

jiri_update_retry() {
  local attempt
  for attempt in 1 2 3 4; do
    if jiri -j=6 update -fetch-packages-timeout=120 -hook-timeout=24 "$@"; then
      return 0
    fi
    echo "jiri update attempt $attempt failed; retrying in $((attempt * 60))s..." >&2
    sleep $((attempt * 60))
  done
  return 1
}

# Pin to INTEGRATION_REVISION when set, so the checkout can be reproduced;
# otherwise follow the latest integration commit.
if [[ -n "$INTEGRATION_REVISION" ]]; then
  git clone --quiet https://fuchsia.googlesource.com/integration integration
  git -C integration checkout --quiet --detach "$INTEGRATION_REVISION"
  jiri_update_retry -local-manifest-project=integration
else
  jiri_update_retry
fi
source ~/fuchsia/scripts/fx-env.sh
jiri help > /dev/null
fx help > /dev/null
echo "integration revision: $(git -C integration rev-parse HEAD)"
echo "fuchsia revision: $(git rev-parse HEAD)"
EOF
