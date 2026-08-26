"""
extract_loaders.py - Parses a raw full-disk backup image's GPT and extracts
the named boot-critical partitions (sbl1, rpm, tz, aboot, boot) to individual
files, ready for flash_all.sh to write to the real device.

Output filenames are pulled from partition_plan.py's FIXED_PARTITIONS table -
NOT hardcoded per-partition - so this can never produce a filename that
doesn't match what build_gpt.py/flash_all.sh expect (e.g. writing "boot.mbn"
when everything downstream looks for "boot.img").

Usage:
    python3 extract_loaders.py [path/to/full_disk_backup.img]
    (defaults to ../full_disk_backup.img if no argument given)
"""

import struct
import sys

from partition_plan import FIXED_PARTITIONS, ensure_build_dir, build_path

SECTOR_SIZE = 512

# name -> output filename, sourced from the single shared plan (not hardcoded)
TARGET_PARTITIONS = {name: filename for name, _type, _sectors, filename in FIXED_PARTITIONS}


def extract_loaders(backup_file):
    ensure_build_dir()
    print(f"[*] Opening raw backup image: {backup_file}")
    with open(backup_file, "rb") as f:
        # 1. Read Primary GPT Header at LBA 1 (offset 512)
        f.seek(SECTOR_SIZE)
        gpt_header = f.read(SECTOR_SIZE)
        if gpt_header[0:8] != b"EFI PART":
            raise ValueError("[!] Invalid GPT header found in backup image.")

        entries_lba = struct.unpack_from("<Q", gpt_header, 72)[0]
        num_entries = struct.unpack_from("<I", gpt_header, 80)[0]
        entry_size = struct.unpack_from("<I", gpt_header, 84)[0]

        print(f"[*] Parsing GPT: Partition entries start at LBA {entries_lba}")

        # 2. Seek to Partition Entries array
        f.seek(entries_lba * SECTOR_SIZE)
        entries_data = f.read(num_entries * entry_size)

        # 3. Iterate through entries to find our targets
        found = set()
        for i in range(num_entries):
            entry_offset = i * entry_size
            entry = entries_data[entry_offset:entry_offset + entry_size]
            type_guid = entry[0:16]
            if type_guid == b"\x00" * 16:
                continue

            first_lba = struct.unpack_from("<Q", entry, 32)[0]
            last_lba = struct.unpack_from("<Q", entry, 40)[0]
            name_bytes = entry[56:128]
            name = name_bytes.decode("utf-16-le", errors="ignore").rstrip("\x00")

            if name in TARGET_PARTITIONS:
                out_filename = build_path(TARGET_PARTITIONS[name])
                sectors = (last_lba - first_lba) + 1
                size_bytes = sectors * SECTOR_SIZE
                print(f"[+] Found partition '{name}': sectors {first_lba} - {last_lba} "
                      f"({size_bytes} bytes)")

                f.seek(first_lba * SECTOR_SIZE)
                partition_data = f.read(size_bytes)

                with open(out_filename, "wb") as out:
                    out.write(partition_data)
                print(f"    -> Extracted to {out_filename}")
                found.add(name)

        missing = set(TARGET_PARTITIONS) - found
        print(f"\n[+] Extraction complete! Extracted {len(found)}/{len(TARGET_PARTITIONS)} target files.")
        if missing:
            print(f"[!] Not found in backup GPT: {', '.join(sorted(missing))}")
            print("    (Their build_image.py placeholder or an existing real file, "
                  "if any, was left untouched.)")


if __name__ == "__main__":
    backup_path = sys.argv[1] if len(sys.argv) > 1 else "../full_disk_backup.img"
    extract_loaders(backup_path)