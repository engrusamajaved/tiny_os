#!/usr/bin/env bash
#
# build_custom_boot.sh - Unpacks donor boot.img, preserves vendor adbd/USB stack,
# configures Qualcomm sysfs USB gadget, and sets up early Alpine handover.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="$SCRIPT_DIR/build"

DONOR_BOOT="$BUILD_DIR/boot.img"
OUT_BOOT="$BUILD_DIR/custom_boot.img"

UNPACK_DIR="$BUILD_DIR/donor_unpack"
DONOR_RAMDISK_DIR="$BUILD_DIR/donor_ramdisk"
RAMDISK_DIR="$BUILD_DIR/custom_ramdisk_root"
LOCAL_BUSYBOX="$BUILD_DIR/rootfs_root/bin/busybox"
LOCAL_LIB="$BUILD_DIR/rootfs_root/lib"

mkdir -p "$BUILD_DIR"
mkdir -p "$UNPACK_DIR"
mkdir -p "$DONOR_RAMDISK_DIR"
mkdir -p "$RAMDISK_DIR"

if [[ ! -f "$DONOR_BOOT" ]]; then
    echo "[!] ERROR: Backup boot image not found at $DONOR_BOOT" >&2
    exit 1
fi

if [[ ! -f "$LOCAL_BUSYBOX" ]]; then
    echo "[!] ERROR: Local busybox binary not found at $LOCAL_BUSYBOX" >&2
    echo "    Please run ./build_alpine_rootfs.sh first." >&2
    exit 1
fi

echo "[*] Step 1: Extracting donor kernel and header parameters..."
rm -rf "$UNPACK_DIR" "$DONOR_RAMDISK_DIR"
mkdir -p "$UNPACK_DIR" "$DONOR_RAMDISK_DIR"

(
    cd "$UNPACK_DIR"
    abootimg -x "$DONOR_BOOT" bootimg.cfg zImage initrd.img 2>/dev/null || \
    abootimg -x "$DONOR_BOOT" bootimg.cfg zImage 2>/dev/null || {
        echo "[!] abootimg failed to unpack $DONOR_BOOT" >&2
        exit 1
    }
)

# Unpack donor ramdisk if present to preserve adbd and property files
if [[ -f "$UNPACK_DIR/initrd.img" ]]; then
    echo "[*] Extracting donor ramdisk payload..."
    (
        cd "$DONOR_RAMDISK_DIR"
        gzip -dc "$UNPACK_DIR/initrd.img" | cpio -idmv 2>/dev/null || true
    )
fi

echo "[*] Step 2: Assembling custom initramfs structure..."
rm -rf "$RAMDISK_DIR"
mkdir -p "$RAMDISK_DIR"/{bin,sbin,dev,proc,sys,mnt,etc,lib,system/bin,data}

# Copy Alpine busybox and musl libraries
cp "$LOCAL_BUSYBOX" "$RAMDISK_DIR/bin/busybox"
chmod +x "$RAMDISK_DIR/bin/busybox"

if [[ -d "$LOCAL_LIB" ]]; then
    cp -a "$LOCAL_LIB"/* "$RAMDISK_DIR/lib/" 2>/dev/null || true
fi

# Create essential command symlinks (no host binary execution)
(
    cd "$RAMDISK_DIR/bin"
    for cmd in sh mount umount switch_root echo cat ls mkdir sleep mknod ash ps kill; do
        ln -sf busybox "$cmd"
    done
)

# Preserve donor adbd executable and android property files if present
if [[ -f "$DONOR_RAMDISK_DIR/sbin/adbd" ]]; then
    echo "[*] Preserving stock adbd binary from donor ramdisk..."
    cp "$DONOR_RAMDISK_DIR/sbin/adbd" "$RAMDISK_DIR/sbin/adbd"
    chmod +x "$RAMDISK_DIR/sbin/adbd"
elif [[ -f "$DONOR_RAMDISK_DIR/bin/adbd" ]]; then
    cp "$DONOR_RAMDISK_DIR/bin/adbd" "$RAMDISK_DIR/bin/adbd"
    chmod +x "$RAMDISK_DIR/bin/adbd"
fi

# Copy vendor default.prop if present (defines USB configuration)
if [[ -f "$DONOR_RAMDISK_DIR/default.prop" ]]; then
    cp "$DONOR_RAMDISK_DIR/default.prop" "$RAMDISK_DIR/default.prop"
fi

# Symlinks for Android /system compatibility
ln -sf "../../bin/busybox" "$RAMDISK_DIR/system/bin/sh"

echo "[*] Step 3: Generating robust /init script with Qualcomm USB Gadget setup..."
cat << 'EOF' > "$RAMDISK_DIR/init"
#!/bin/sh
# Custom early init for MSM8909 -> Alpine system.img handover with ADB support

export PATH=/bin:/sbin:/usr/bin:/usr/sbin
export LD_LIBRARY_PATH=/lib:/usr/lib

# Mount core virtual filesystems
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev

echo "================================================="
echo "[TINY_OS] Kernel boot successful. Ramdisk active."
echo "================================================="

# Enable Qualcomm Android USB Gadget Driver for ADB
if [ -d /sys/class/android_usb/android0 ]; then
    echo "[TINY_OS] Initializing Qualcomm USB Gadget (ADB)..."
    echo 0 > /sys/class/android_usb/android0/enable
    echo 05C6 > /sys/class/android_usb/android0/idVendor
    echo 901D > /sys/class/android_usb/android0/idProduct
    echo adb > /sys/class/android_usb/android0/functions
    echo 1 > /sys/class/android_usb/android0/enable
fi

# Start adbd daemon if binary exists
if [ -x /sbin/adbd ]; then
    echo "[TINY_OS] Starting adbd daemon..."
    /sbin/adbd &
elif [ -x /bin/adbd ]; then
    echo "[TINY_OS] Starting adbd daemon..."
    /bin/adbd &
fi

# Attempt to mount Alpine system partition (mmcblk0p6 on MSM8909)
mkdir -p /mnt/rootfs
echo "[TINY_OS] Mounting /dev/mmcblk0p6 to /mnt/rootfs..."

if mount -t ext4 -o ro /dev/mmcblk0p6 /mnt/rootfs 2>/dev/null; then
    echo "[TINY_OS] System partition mounted successfully."
    
    if [ -x /mnt/rootfs/sbin/init ]; then
        echo "[TINY_OS] Handing over execution to Alpine /sbin/init..."
        umount /proc
        umount /sys
        exec switch_root /mnt/rootfs /sbin/init
    fi
fi

echo "[!] FAILED to switch to Alpine rootfs!"
echo "[!] Maintaining emergency ramdisk shell with ADB active..."
while true; do
    /bin/sh
done
EOF

chmod +x "$RAMDISK_DIR/init"

echo "[*] Step 4: Packing custom ramdisk into cpio.gz format..."
RAMDISK_CPIO="$BUILD_DIR/custom_ramdisk.cpio.gz"
(
    cd "$RAMDISK_DIR"
    find . -print0 | cpio --null -ov --format=newc | gzip -9 > "$RAMDISK_CPIO"
)

echo "[*] Step 5: Repacking custom boot image..."
abootimg --create "$OUT_BOOT" \
  -f "$UNPACK_DIR/bootimg.cfg" \
  -k "$UNPACK_DIR/zImage" \
  -r "$RAMDISK_CPIO"

echo "[+] Success! Repacked custom boot image saved at: $OUT_BOOT"