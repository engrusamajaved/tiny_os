"""
build_gpt.py - Generates a real, spec-correct GPT (primary + backup) for a
custom MSM8909 Android/Linux device, using partition_plan.py as the single
source of truth for names/sizes/type GUIDs (shared with build_image.py so
the GPT and the packed image content can never drift apart).

Usage:
    python3 build_gpt.py

Outputs:
    gpt_main0.bin    - primary GPT (protective MBR + primary header + primary entries)
    gpt_backup0.bin  - backup GPT (backup entries + backup header), meant for
                       the LAST 33 sectors of the disk
"""

import struct
import uuid
import binascii

from partition_plan import (
    SECTOR_SIZE, TOTAL_DISK_SECTORS, TYPE_GUID,
    GPT_ENTRIES_COUNT, GPT_ENTRY_SIZE, GPT_ENTRIES_SECTORS,
    PRIMARY_GPT_TOTAL_SECTORS, compute_offsets,
    ensure_build_dir, build_path,
)


def guid_to_le_bytes(guid_str: str) -> bytes:
    """GPT stores GUIDs in mixed-endian form (first 3 fields little-endian)."""
    return uuid.UUID(guid_str).bytes_le


def crc32(data: bytes) -> int:
    return binascii.crc32(data) & 0xFFFFFFFF


def build_protective_mbr(total_sectors: int) -> bytes:
    mbr = bytearray(SECTOR_SIZE)
    part_entry = struct.pack(
        "<BBBBBBBBII",
        0x00,
        0x00, 0x02, 0x00,
        0xEE,  # partition type: GPT protective
        0xFF, 0xFF, 0xFF,
        1,
        min(total_sectors - 1, 0xFFFFFFFF),
    )
    mbr[446:446 + 16] = part_entry
    mbr[510:512] = b"\x55\xAA"
    return bytes(mbr)


def build_partition_entries(offsets):
    """offsets: list of (name, type_key, start_sector, sectors, filename)
    from partition_plan.compute_offsets(). Returns entries_bytes padded to
    GPT_ENTRIES_COUNT * GPT_ENTRY_SIZE."""
    entries = bytearray()
    for name, type_key, start_sector, sectors, _filename in offsets:
        type_guid = guid_to_le_bytes(TYPE_GUID[type_key])
        unique_guid = uuid.uuid4().bytes_le
        first_lba = start_sector
        last_lba = start_sector + sectors - 1
        name_utf16 = name.encode("utf-16-le")[:72].ljust(72, b"\x00")
        entry = struct.pack("<16s16sQQQ72s",
                             type_guid, unique_guid,
                             first_lba, last_lba,
                             0, name_utf16)
        entries += entry

    remaining = GPT_ENTRIES_COUNT - len(offsets)
    entries += b"\x00" * (GPT_ENTRY_SIZE * remaining)
    return bytes(entries)


def build_gpt_header(disk_guid_bytes, my_lba, alt_lba, first_usable_lba,
                      last_usable_lba, entries_start_lba, entries_crc):
    header = bytearray(92)
    struct.pack_into("<8sIIII", header, 0,
                      b"EFI PART", 0x00010000, 92, 0, 0)
    struct.pack_into("<QQQ", header, 24, my_lba, alt_lba, first_usable_lba)
    struct.pack_into("<Q", header, 48, last_usable_lba)
    struct.pack_into("<16s", header, 56, disk_guid_bytes)
    struct.pack_into("<QIII", header, 72, entries_start_lba,
                      GPT_ENTRIES_COUNT, GPT_ENTRY_SIZE, entries_crc)
    struct.pack_into("<I", header, 16, 0)
    hdr_crc = crc32(bytes(header))
    struct.pack_into("<I", header, 16, hdr_crc)
    return bytes(header).ljust(SECTOR_SIZE, b"\x00")


def main():
    ensure_build_dir()
    total_sectors = TOTAL_DISK_SECTORS
    disk_guid = uuid.uuid4().bytes_le

    offsets = compute_offsets(total_sectors)  # shared with build_image.py

    primary_entries_start = 2
    entries_bytes = build_partition_entries(offsets)
    entries_crc = crc32(entries_bytes)

    first_usable_lba = primary_entries_start + GPT_ENTRIES_SECTORS
    last_usable_lba = total_sectors - 1 - GPT_ENTRIES_SECTORS - 1

    last_partition_end = offsets[-1][2] + offsets[-1][3] - 1
    if last_partition_end > last_usable_lba:
        raise SystemExit(
            f"[!] Partition plan needs sector {last_partition_end} but disk "
            f"only has room up to sector {last_usable_lba}. Shrink partition "
            f"sizes or check TOTAL_DISK_SECTORS in partition_plan.py."
        )

    primary_header = build_gpt_header(
        disk_guid, my_lba=1, alt_lba=total_sectors - 1,
        first_usable_lba=first_usable_lba, last_usable_lba=last_usable_lba,
        entries_start_lba=primary_entries_start, entries_crc=entries_crc,
    )
    protective_mbr = build_protective_mbr(total_sectors)

    with open(build_path("gpt_main0.bin"), "wb") as f:
        f.write(protective_mbr)
        f.write(primary_header)
        f.write(entries_bytes)

    backup_entries_start = total_sectors - 1 - GPT_ENTRIES_SECTORS
    backup_header = build_gpt_header(
        disk_guid, my_lba=total_sectors - 1, alt_lba=1,
        first_usable_lba=first_usable_lba, last_usable_lba=last_usable_lba,
        entries_start_lba=backup_entries_start, entries_crc=entries_crc,
    )
    with open(build_path("gpt_backup0.bin"), "wb") as f:
        f.write(entries_bytes)
        f.write(backup_header)

    print(f"[+] Disk GUID: {uuid.UUID(bytes_le=disk_guid)}")
    print(f"[+] Total disk sectors: {total_sectors} ({total_sectors * SECTOR_SIZE / (1024**3):.2f} GiB)")
    print(f"[+] First usable LBA: {first_usable_lba}, Last usable LBA: {last_usable_lba}")
    print("\n[*] Partition layout (source of truth: partition_plan.py):")
    for name, type_key, start, sectors, filename in offsets:
        size_mb = sectors * SECTOR_SIZE / (1024 * 1024)
        print(f"    {name:12s} sectors {start:>10d} - {start + sectors - 1:<10d} "
              f"({size_mb:>9.2f} MB)  <- {filename}")
    print(f"\n[+] Wrote {build_path('gpt_main0.bin')} ({PRIMARY_GPT_TOTAL_SECTORS * SECTOR_SIZE} bytes)")
    print(f"[+] Wrote {build_path('gpt_backup0.bin')} ({(GPT_ENTRIES_SECTORS + 1) * SECTOR_SIZE} bytes) "
          f"-> flash this to the LAST {GPT_ENTRIES_SECTORS + 1} sectors of the disk "
          f"(sector {backup_entries_start} through {total_sectors - 1})")


if __name__ == "__main__":
    main()