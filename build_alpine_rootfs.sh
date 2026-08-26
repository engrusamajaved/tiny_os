#!/usr/bin/env bash
#
# build_alpine_rootfs.sh - Downloads Alpine Linux's official armv7 (32-bit,
# MSM8909-compatible) minirootfs and packs it into system.img, sized to the
# 'system' partition slot from partition_plan.py.
#
# Run this instead of building an empty rootfs skeleton - it
# replaces the empty directory-skeleton rootfs with a real, working Alpine
# base (busybox, apk package manager, musl libc, OpenRC init) - all
# genuinely armv7/32-bit, matching this hardware.
#
# Usage:
#   ./build_alpine_rootfs.sh
#
set -euo pipefail

# Resolve this script's own directory so it works no matter what cwd it's
# invoked from - same pattern flash_all.sh uses.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="$SCRIPT_DIR/build"
mkdir -p "$BUILD_DIR"

ALPINE_VERSION="3.20.3"
ALPINE_BRANCH="v3.20"
ARCH="armv7"   # MSM8909 = Cortex-A7 = ARMv7, 32-bit only. Do NOT use aarch64/x86_64.
ROOTFS_TARBALL="$BUILD_DIR/alpine-minirootfs-${ALPINE_VERSION}-${ARCH}.tar.gz"
ALPINE_URL="https://dl-cdn.alpinelinux.org/alpine/${ALPINE_BRANCH}/releases/${ARCH}/$(basename "$ROOTFS_TARBALL")"

ROOTFS_DIR="$BUILD_DIR/rootfs_root"
OUT_IMAGE="$BUILD_DIR/system.img"

echo "[*] Build directory: $BUILD_DIR"
echo "[*] Target architecture: $ARCH (32-bit ARMv7 - correct for MSM8909/Cortex-A7)"
echo "[*] Downloading Alpine minirootfs: $ALPINE_URL"

if [[ -f "$ROOTFS_TARBALL" ]]; then
    echo "[*] $ROOTFS_TARBALL already present, skipping download."
else
    curl -fSL -o "$ROOTFS_TARBALL" "$ALPINE_URL"
fi

# Verify it's actually an armv7 ELF-based archive, not something silently wrong
echo "[*] Verifying downloaded tarball..."
if ! tar -tzf "$ROOTFS_TARBALL" >/dev/null 2>&1; then
    echo "[!] Downloaded file is not a valid gzip tarball. Aborting." >&2
    exit 1
fi

echo "[*] Extracting to $ROOTFS_DIR/ ..."
rm -rf "$ROOTFS_DIR"
mkdir -p "$ROOTFS_DIR"
tar -xzf "$ROOTFS_TARBALL" -C "$ROOTFS_DIR"

# Sanity check: confirm the extracted busybox is really armv7/32-bit, not
# something mismatched (e.g. if you accidentally grabbed a different arch's
# tarball by editing ARCH above).
BUSYBOX_BIN="$ROOTFS_DIR/bin/busybox"
if [[ -f "$BUSYBOX_BIN" ]]; then
    FILETYPE=$(file "$BUSYBOX_BIN")
    echo "[*] $BUSYBOX_BIN: $FILETYPE"
    if echo "$FILETYPE" | grep -qi "aarch64\|x86-64\|x86_64"; then
        echo "[!] WARNING: busybox binary does not look like 32-bit ARM!" >&2
        echo "    $FILETYPE" >&2
        echo "    This will NOT run on MSM8909. Check ARCH= above." >&2
        exit 1
    fi
    if ! echo "$FILETYPE" | grep -qi "ARM"; then
        echo "[!] WARNING: could not confirm ARM architecture in busybox binary." >&2
        echo "    Verify manually before flashing: file $BUSYBOX_BIN" >&2
    fi
else
    echo "[!] WARNING: $BUSYBOX_BIN not found after extraction - tarball layout unexpected?" >&2
fi

# Ensure critical adbd shell path symlinks and directories exist inside Alpine rootfs
echo "[*] Setting up Android adbd paths..."
mkdir -p "$ROOTFS_DIR/system/bin"
mkdir -p "$ROOTFS_DIR/data"
ln -sf /bin/busybox "$ROOTFS_DIR/system/bin/sh"

# Copy extracted donor adbd binary if present in project vendor folder
VENDOR_ADBD="$SCRIPT_DIR/vendor/adbd"
if [[ -f "$VENDOR_ADBD" ]]; then
    echo "[*] Copying Android adbd binary into /sbin/..."
    cp "$VENDOR_ADBD" "$ROOTFS_DIR/sbin/adbd"
    chmod +x "$ROOTFS_DIR/sbin/adbd"
else
    echo "[!] WARNING: $VENDOR_ADBD not found! Place donor 'adbd' at $VENDOR_ADBD to include it." >&2
fi

# Get the real 'system' partition size from partition_plan.py so this stays
# consistent with the GPT, same size source used across all scripts.
SYSTEM_SECTORS=$(cd "$SCRIPT_DIR" && python3 -c "
from partition_plan import compute_offsets, TOTAL_DISK_SECTORS
offsets = compute_offsets(TOTAL_DISK_SECTORS)
entry = next(o for o in offsets if o[4] == 'system.img')
print(entry[3])
")
SYSTEM_SIZE_BYTES=$((SYSTEM_SECTORS * 512))
echo "[*] system partition size (from partition_plan.py): $SYSTEM_SIZE_BYTES bytes ($((SYSTEM_SIZE_BYTES / 1024 / 1024)) MB)"

echo "[*] Packing $ROOTFS_DIR/ into $OUT_IMAGE (ext4)..."
mkfs.ext4 -F -b 4096 -d "$ROOTFS_DIR" -L rootfs "$OUT_IMAGE" "$((SYSTEM_SIZE_BYTES / 1024))K"

echo "[+] $OUT_IMAGE built from real Alpine armv7 rootfs."
echo "[+] Remember: this Alpine base does NOT include adbd (Android-specific,"
echo "    not in Alpine's apk repos) or android_usb gadget setup - you still"
echo "    need to drop a real armv7 adbd binary into $ROOTFS_DIR/sbin/adbd"
echo "    (from your donor boot.img) before rebuilding, and the init/OpenRC"
echo "    bring-up script from earlier still needs adapting to Alpine's"
echo "    /etc/inittab + OpenRC service model rather than a bare shell init."