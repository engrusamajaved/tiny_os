"""
partition_plan.py - SINGLE SOURCE OF TRUTH for this device's partition layout.

Both build_gpt.py (writes the GPT headers/entries) and other build scripts
(extract_loaders.py, build_alpine_rootfs.sh) import from here. Do not
duplicate partition names/sizes anywhere else - change them here only, so
the GPT and the packed image can never drift out of sync with each other.

All generated files (GPT binaries, extracted loaders, system.img) live under
BUILD_DIR - a dedicated build/ subdirectory - so source scripts and build
artifacts stay separated instead of mixing in the same directory.
"""

import os

SECTOR_SIZE = 512

# =============================================================================
# Build output directory - everything this toolkit GENERATES goes here, never
# next to the scripts themselves. Resolved relative to this file's own
# location (not the caller's cwd), so scripts work correctly no matter which
# directory they're invoked from.
# =============================================================================
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
BUILD_DIR = os.path.join(SCRIPT_DIR, "build")


def ensure_build_dir():
    """Call at the start of any script that writes into BUILD_DIR."""
    os.makedirs(BUILD_DIR, exist_ok=True)
    return BUILD_DIR


def build_path(filename):
    """Resolve a bare filename (e.g. 'sbl1.mbn') to its real path under
    BUILD_DIR. Use this everywhere instead of opening bare filenames, so
    every script agrees on where generated files actually live."""
    return os.path.join(BUILD_DIR, filename)


# =============================================================================
# Real capacity, read directly from the device via edl.py getstorageinfo debug
# log, physical_partition_number=0 (user data area / LUN 0):
#   num_partition_sectors=30535680, SECTOR_SIZE_IN_BYTES=512
#   -> 30535680 * 512 = 15,634,268,160 bytes (~14.56 GiB), consistent with a
#      nominal 16GB eMMC part after reserved/spare area accounting.
# Device also reports num_physical_partitions=3 (LUN0=user area, LUN1/2=eMMC
# hardware boot0/boot1 partitions) - this plan targets LUN 0 only. Confirm
# with `edl.py printgpt --lun=1` / `--lun=2` whether sbl1 actually needs to
# live on a hardware boot partition instead before flashing sbl1 for real.
# =============================================================================
TOTAL_DISK_SECTORS = 30535680

# Known-good Android/Qualcomm partition type GUIDs (from Android's partition
# type registry + confirmed against a real MSM8909/8916 firehose GPT dump)
TYPE_GUID = {
    "sbl1":     "dea0ba2c-cbdd-4805-b4f9-f428251c3e98",
    "rpm":      "098df793-d712-413d-9d4e-89d711772228",
    "tz":       "a053aa7f-40b8-4b1c-ba08-2f68ac71a4f4",  # Android TZ
    "aboot":    "400ffdcd-22e0-47e7-9a23-f16ed9382388",  # APPSBL
    "boot":     "20117f86-e985-4357-b9ee-374bc1d8487d",
    "system":   "ebd0a0a2-b9e5-4433-87c0-68b6b72699c7",  # generic basic data
    "userdata": "1b81e7e6-f50d-419b-a739-2aeef8da3335",
    "misc":     "ebd0a0a2-b9e5-4433-87c0-68b6b72699c7",
}

GPT_ENTRIES_COUNT = 128
GPT_ENTRY_SIZE = 128
GPT_ENTRIES_SECTORS = (GPT_ENTRIES_COUNT * GPT_ENTRY_SIZE) // SECTOR_SIZE  # 32 sectors
PRIMARY_GPT_TOTAL_SECTORS = 1 + 1 + GPT_ENTRIES_SECTORS  # protective MBR + header + entries = 34

# Fixed-size partitions. (name, type_guid_key, sectors, source_filename)
# source_filename is the file build_image.py will look for and pack into
# this slot - keep it here too, so adding a partition only touches this file.
FIXED_PARTITIONS = [
    ("sbl1",   "sbl1",   2048,    "sbl1.mbn"),    # 1MB
    ("rpm",    "rpm",    2048,    "rpm.mbn"),     # 1MB
    ("tz",     "tz",     2048,    "tz.mbn"),      # 1MB
    ("aboot",  "aboot",  4096,    "aboot.mbn"),   # 2MB
    ("boot",   "boot",   65536,   "boot.img"),    # 32MB
    ("system", "system", 2097152, "system.img"),  # 1024MB - adjust to your rootfs/system size
]


def build_partition_plan(total_sectors=TOTAL_DISK_SECTORS):
    """Returns the full ordered partition list, including a trailing
    'userdata' entry sized to consume all remaining disk space. Both
    build_gpt.py and build_image.py call this so partition boundaries are
    always computed identically in both places."""
    fixed_sectors_used = sum(s for _, _, s, _ in FIXED_PARTITIONS)
    gpt_overhead = PRIMARY_GPT_TOTAL_SECTORS + GPT_ENTRIES_SECTORS + 1  # primary + backup GPT
    userdata_sectors = total_sectors - fixed_sectors_used - gpt_overhead
    if userdata_sectors <= 0:
        raise SystemExit("[!] Fixed partitions leave no room for userdata; shrink sizes.")
    return FIXED_PARTITIONS + [("userdata", "userdata", userdata_sectors, "userdata.img")]


def compute_offsets(total_sectors=TOTAL_DISK_SECTORS):
    """Returns list of (name, type_key, start_sector, sectors, filename) -
    the actual sector each partition starts at, computed once so build_gpt.py
    and build_image.py never calculate this independently and risk disagreeing."""
    plan = build_partition_plan(total_sectors)
    lba = PRIMARY_GPT_TOTAL_SECTORS
    result = []
    for name, type_key, sectors, filename in plan:
        result.append((name, type_key, lba, sectors, filename))
        lba += sectors
    return result