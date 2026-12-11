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

curl -s 'https://fuchsia.googlesource.com/fuchsia/+/HEAD/scripts/bootstrap?format=TEXT' | base64 --decode > bootstrap.sh
bash bootstrap.sh

echo 'export PATH=~/fuchsia/.jiri_root/bin:$PATH' >> ~/.bash_profile
echo 'source ~/fuchsia/scripts/fx-env.sh' >> ~/.bash_profile
source ~/.bash_profile

cd ~/fuchsia
jiri help > /dev/null
fx help > /dev/null

# Pin to INTEGRATION_REVISION when set, so the checkout can be reproduced;
# otherwise follow the latest integration commit.
if [[ -n "$INTEGRATION_REVISION" ]]; then
  git -C integration fetch --quiet origin
  git -C integration checkout --quiet --detach "$INTEGRATION_REVISION"
  jiri -j=8 update -local-manifest-project=integration
else
  jiri -j=8 update
fi
echo "integration revision: $(git -C integration rev-parse HEAD)"
echo "fuchsia revision: $(git rev-parse HEAD)"
EOF
