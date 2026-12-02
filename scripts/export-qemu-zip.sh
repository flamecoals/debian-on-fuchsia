#!/usr/bin/env bash
# Packages the minimum needed to boot a built Fuchsia product with a plain
# QEMU, without ffx or a Fuchsia checkout, as a zip (the top directory is
# fuchsia-qemu-arm64/ instead of fuchsia-qemu-x64/ for an arm64 product):
#
#   fuchsia-qemu-x64/linux-x86-boot-shim.bin    kernel QEMU loads (-kernel); for an
#                                               arm64 product, linux-arm64-boot-shim.bin
#   fuchsia-qemu-x64/fuchsia.zbi                Zircon boot image (-initrd)
#   fuchsia-qemu-x64/fxfs.qcow2                 system disk (Fxfs), 10 GiB virtual
#   fuchsia-qemu-x64/run-qemu.sh                the QEMU command line
#   fuchsia-qemu-x64/README.txt                 requirements and how to run it
#   fuchsia-qemu-x64/BUILD_INFO.txt             what it was built from
#
#   scripts/export-qemu-zip.sh [-C FUCHSIA_DIR] [-d BUILD_DIR] OUTPUT.zip
#
# FUCHSIA_DIR defaults to ~/fuchsia; BUILD_DIR (relative to FUCHSIA_DIR, e.g.
# out/workbench_eng.arm64-release) defaults to the one `fx set` selected. The
# ZBI is the product bundle's own, without the SSH keys that `ffx emu` adds.
# The disk is the product bundle's Fxfs image (Android sparse format),
# expanded and grown to the virtual device's storage size like `ffx emu` does,
# then stored as qcow2 so only the used blocks are shipped.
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
out="$(realpath -m "${1:?usage: export-qemu-zip.sh [-C FUCHSIA_DIR] [-d BUILD_DIR] OUTPUT.zip}")"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

cd "$fuchsia_dir"
build_dir="$(realpath "${build_dir:-$(.jiri_root/bin/fx get-build-dir)}")"
pb_rel="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[0]["path"])' \
  "$build_dir/product_bundles.json")"
pb_name="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[0]["name"])' \
  "$build_dir/product_bundles.json")"
pb="$build_dir/$pb_rel"
qemu_img="$fuchsia_dir/prebuilt/third_party/qemu/linux-x64/bin/qemu-img"
echo "Product bundle: $pb_name ($pb)"

# Paths of the slot A images, and the recommended virtual device's storage
# size in bytes.
read -r shim zbi fxfs disk_size < <(python3 - "$pb" <<'PY'
import json, os, sys
pb = sys.argv[1]
images = {i["type"]: i["path"] for i in json.load(open(os.path.join(pb, "product_bundle.json")))["system_a"]}
vd = os.path.join(pb, "virtual_devices")
rec = json.load(open(os.path.join(vd, "manifest.json")))["recommended"]
dev = json.load(open(os.path.join(vd, rec + ".json")))["data"]["hardware"]["storage"]
units = {"bytes": 0, "kilobytes": 1, "megabytes": 2, "gigabytes": 3, "terabytes": 4}
print(images["kernel"], images["zbi"], images["blk"], dev["quantity"] * 1024 ** units[dev["units"]])
PY
)

# The zip's top directory: fuchsia-qemu-x64 for x64, fuchsia-qemu-arm64 for arm64.
case "$(basename "$shim")" in
  *arm64*) top=fuchsia-qemu-arm64; shim_name=linux-arm64-boot-shim.bin ;;
  *) top=fuchsia-qemu-x64; shim_name=linux-x86-boot-shim.bin ;;
esac

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
root="$stage/$top"
mkdir -p "$root"

# linux-x86-boot-shim.bin or linux-arm64-boot-shim.bin; run-qemu.sh picks the
# QEMU command by which one is there.
cp -L "$pb/$shim" "$root/$shim_name"
cp -L "$pb/$zbi" "$root/fuchsia.zbi"

# Expand the Android sparse image into a raw one (holes for "don't care" and
# zero-fill chunks), grow it to the device's storage size, convert to qcow2.
python3 - "$pb/$fxfs" "$stage/fxfs.raw" <<'PY'
import struct, sys
src, dst = open(sys.argv[1], "rb"), open(sys.argv[2], "wb")
hdr = src.read(28)
magic, major, _, hdr_sz, chunk_hdr_sz, blk_sz, total_blks, chunks, _ = struct.unpack("<IHHHHIIII", hdr)
if magic != 0xED26FF3A:
    # Not sparse: plain copy.
    src.seek(0)
    while buf := src.read(1 << 20):
        dst.write(buf)
    sys.exit(0)
assert major == 1, "unsupported sparse image version"
src.seek(hdr_sz)
for _ in range(chunks):
    ctype, _, nblk, total = struct.unpack("<HHII", src.read(12))
    src.seek(chunk_hdr_sz - 12, 1)
    data = total - chunk_hdr_sz
    size = nblk * blk_sz
    if ctype == 0xCAC1:  # raw
        while size:
            buf = src.read(min(size, 1 << 20))
            dst.write(buf)
            size -= len(buf)
    elif ctype == 0xCAC2:  # fill
        fill = src.read(4)
        if fill == b"\0\0\0\0":
            dst.seek(size, 1)
        else:
            dst.write(fill * (size // 4))
    elif ctype == 0xCAC3:  # don't care
        dst.seek(size, 1)
    elif ctype == 0xCAC4:  # crc32
        src.seek(data, 1)
    else:
        sys.exit(f"unknown sparse chunk type {ctype:#x}")
dst.truncate(total_blks * blk_sz)
PY
if (( $(stat -c %s "$stage/fxfs.raw") < disk_size )); then
  truncate -s "$disk_size" "$stage/fxfs.raw"
fi
"$qemu_img" convert -f raw -O qcow2 "$stage/fxfs.raw" "$root/fxfs.qcow2"
rm "$stage/fxfs.raw"

cp "$here/../emulator/run-qemu.sh" "$root/run-qemu.sh"
cp "$here/../emulator/README-qemu.txt" "$root/README.txt"
chmod +x "$root/run-qemu.sh"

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

echo "Zipping to $out..."
rm -f "$out"
if command -v zip >/dev/null; then
  (cd "$stage" && zip -q -r -9 "$out" "$top")
else
  python3 - "$stage" "$out" "$top" <<'PY'
import os, sys, zipfile
stage, out, top = sys.argv[1:]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
    for name in sorted(os.listdir(os.path.join(stage, top))):
        z.write(os.path.join(stage, top, name), f"{top}/{name}")
PY
fi
echo "Wrote $out ($(du -h "$out" | cut -f1))"
