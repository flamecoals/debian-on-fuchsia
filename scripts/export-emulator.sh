#!/usr/bin/env bash
# Packages everything needed to boot a built Fuchsia product in the emulator on
# another Linux x64 machine, without a Fuchsia checkout:
#
#   product_bundle/   the product bundle (kernel, ZBI, disk images, blobs)
#   host-tools/       ffx and the subtools used to run and inspect the emulator
#   qemu/             QEMU, for --engine qemu (works without KVM)
#   aemu/             AEMU/FEMU, the default engine (needs KVM)
#   edk2/             UEFI firmware for QEMU
#   run-emulator.sh   wrapper that drives the above with an isolated ffx
#
#   scripts/export-emulator.sh [-C FUCHSIA_DIR] [-d BUILD_DIR] OUTPUT.tar.zst
#
# FUCHSIA_DIR defaults to ~/fuchsia; BUILD_DIR (relative to FUCHSIA_DIR, e.g.
# out/workbench_eng.x64-release) defaults to the one `fx set` selected. The
# bundle is for x64 products only: run-emulator.sh and AEMU are x64 only.
set -euo pipefail

fuchsia_dir="$HOME/fuchsia"
build_dir=""
while [[ "${1:-}" == -* ]]; do
  case "$1" in
    -C) fuchsia_dir="$2"; shift 2 ;;
    -d) build_dir="$2"; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 1 ;;
  esac
done
out="$(realpath -m "${1:?usage: export-emulator.sh [-C FUCHSIA_DIR] [-d BUILD_DIR] OUTPUT.tar.zst}")"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

cd "$fuchsia_dir"
build_dir="$(realpath "${build_dir:-$(.jiri_root/bin/fx get-build-dir)}")"
pb_rel="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[0]["path"])' \
  "$build_dir/product_bundles.json")"
pb_name="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[0]["name"])' \
  "$build_dir/product_bundles.json")"

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
root="$stage/fuchsia-emulator-x64"
mkdir -p "$root/host-tools"

echo "Product bundle: $pb_name ($build_dir/$pb_rel)"
cp -rL "$build_dir/$pb_rel" "$root/product_bundle"

for tool in ffx ffx-emu ffx-starnix ffx-log ffx-component; do
  cp -L "$build_dir/host-tools/$tool" "$root/host-tools/"
  if [[ -f "$build_dir/host-tools/$tool.json" ]]; then
    cp -L "$build_dir/host-tools/$tool.json" "$root/host-tools/"
  fi
done

# Host tools ffx emu runs on the images (zbi to embed boot data, fvm for FVM
# disks).
for tool in zbi fvm; do
  cp -L "$build_dir/host_x64/$tool" "$root/host-tools/"
done

cp -rL prebuilt/third_party/qemu/linux-x64 "$root/qemu"
cp -rL prebuilt/third_party/android/aemu/release-gfxstream/linux-x64 "$root/aemu"
# ffx looks up the UEFI firmware even for non-UEFI boots.
cp -rL prebuilt/third_party/edk2/qemu-x64 "$root/edk2"

cp "$here/../emulator/run-emulator.sh" "$here/opaque-png.py" "$root/"
chmod +x "$root/run-emulator.sh" "$root/opaque-png.py"

{
  echo "product: $pb_name"
  echo "fuchsia revision: $(git rev-parse HEAD)"
  echo "fuchsia base: $(git merge-base HEAD origin/main 2>/dev/null || echo unknown)"
  echo "integration revision: $(git -C integration rev-parse HEAD 2>/dev/null || echo unknown)"
  echo "local commits:"
  git log --format='  %h %s' "$(git merge-base HEAD origin/main 2>/dev/null || echo HEAD)..HEAD" || true
  echo "build args:"
  sed 's/^/  /' "$build_dir/args.gn"
} > "$root/BUILD_INFO.txt"

echo "Compressing to $out..."
tar -C "$stage" -cf - fuchsia-emulator-x64 | zstd -T0 -10 -q -f -o "$out"
echo "Wrote $out ($(du -h "$out" | cut -f1))"
