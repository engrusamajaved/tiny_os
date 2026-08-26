#!/usr/bin/env bash
#
# flash_all.sh - Flashes the GPT and all real (non-placeholder) partitions
# to the MSM8909 device via edl.py, in the correct order:
#   1. GPT (primary + backup) - small, fast, written first so the device
#      can find partitions by name for everything after
#   2. Each fixed partition individually (sbl1, rpm, tz, aboot, boot, system)
#      - never a monolithic combined disk image, and never userdata (huge, not
#        needed to boot-test).
#
# Run from anywhere - resolves its own directory to find BUILD_DIR
# (containing gpt_main0.bin, gpt_backup0.bin, sbl1.mbn, rpm.mbn, tz.mbn,
# aboot.mbn, boot.img, system.img), and separately cd's into edl.py's own
# directory (and activates its venv) to invoke it, since edl.py resolves
# relative paths like logs/log.txt from wherever it's invoked FROM - not
# from where its files live. All BUILD_DIR file paths are made absolute
# before that cd happens, so they stay valid regardless.
#
# Usage:
#   ./flash_all.sh --loader=/path/to/prog_emmc_firehose_8909_generic.mbn \
#                   --edl-dir=/mnt/sda7/Code/edl_loader/edl \
#                   --venv=/mnt/sda7/Code/edl_loader/env
#   ... --dry-run       # simulate only, no writes
#   ... --yes           # skip confirmation prompts
#
set -euo pipefail

# Directory this script itself lives in - used to resolve BUILD_DIR to an
# absolute path BEFORE we cd into edl.py's directory.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="$SCRIPT_DIR/build"

# =============================================================================
# Config - must match partition_plan.py exactly. If you change sizes/offsets
# there, update this table too (or better: keep this the only place you edit
# manually, and treat partition_plan.py as documentation of the same values).
# =============================================================================
TOTAL_DISK_SECTORS=30535680
BACKUP_GPT_START_SECTOR=$((TOTAL_DISK_SECTORS - 33))

# name:filename pairs, in the order they should be flashed. Filenames are
# bare basenames here - resolved against BUILD_DIR below, matching how
# partition_plan.py's build_path() works for the Python scripts.
# userdata is deliberately excluded - huge, empty, not needed to boot-test.
PARTITIONS=(
    "sbl1:sbl1.mbn"
    "rpm:rpm.mbn"
    "tz:tz.mbn"
    "aboot:aboot.mbn"
    "boot:boot.img"
    "system:system.img"
)

# =============================================================================
# Args
# =============================================================================
LOADER=""
MEMORY="eMMC"
DRY_RUN=0
SKIP_CONFIRM=0
EDL_DIR=""
VENV_DIR=""
DO_RESET=0

for arg in "$@"; do
    case "$arg" in
        --loader=*)  LOADER="${arg#*=}" ;;
        --memory=*)  MEMORY="${arg#*=}" ;;
        --dry-run)   DRY_RUN=1 ;;
        --yes|-y)    SKIP_CONFIRM=1 ;;
        --edl-dir=*) EDL_DIR="${arg#*=}" ;;
        --venv=*)    VENV_DIR="${arg#*=}" ;;
        --reset)     DO_RESET=1 ;;
        --help|-h)
            echo "Usage: $0 --loader=<path> [--memory=eMMC] [--edl-dir=<path>] [--venv=<path>] [--dry-run] [--yes] [--reset]"
            exit 0
            ;;
        *)
            echo "[!] Unknown argument: $arg" >&2
            exit 1
            ;;
    esac
done

if [[ -z "$LOADER" ]]; then
    echo "[!] --loader=<path to prog_emmc_firehose_8909_generic.mbn> is required." >&2
    exit 1
fi

# Resolve LOADER to an absolute path NOW, before any cd - a relative path
# given on the command line would otherwise break once we cd into EDL_DIR.
if [[ "$LOADER" != /* ]]; then
    LOADER="$(cd "$(dirname "$LOADER")" && pwd)/$(basename "$LOADER")"
fi

if [[ ! -f "$LOADER" ]]; then
    echo "[!] Loader file not found: $LOADER" >&2
    exit 1
fi

# If --edl-dir wasn't given, assume edl.py lives in the current directory
# (old behavior). Resolve to absolute path either way.
if [[ -n "$EDL_DIR" ]]; then
    EDL_DIR="$(cd "$EDL_DIR" && pwd)"
else
    EDL_DIR="$(pwd)"
fi

if [[ ! -f "$EDL_DIR/edl.py" ]]; then
    echo "[!] edl.py not found in $EDL_DIR" >&2
    echo "    Pass --edl-dir=/path/to/dir/containing/edl.py" >&2
    exit 1
fi

# Build the python invocation: activate the venv (if given) and cd into
# EDL_DIR first, since edl.py resolves its own relative paths (logs/log.txt
# etc.) from the invocation directory, not its own script location.
EDL_PYTHON="python"
VENV_ACTIVATE=""
if [[ -n "$VENV_DIR" ]]; then
    VENV_DIR="$(cd "$VENV_DIR" && pwd)"
    if [[ -f "$VENV_DIR/bin/activate" ]]; then
        VENV_ACTIVATE="$VENV_DIR/bin/activate"
    else
        echo "[!] --venv=$VENV_DIR given but $VENV_DIR/bin/activate not found." >&2
        exit 1
    fi
fi

run_edl() {
    # Runs `python edl.py "$@"` from inside EDL_DIR, with the venv active
    # if one was given. Wrapped in a subshell so cd/activate don't leak
    # into the rest of this script.
    (
        cd "$EDL_DIR"
        if [[ -n "$VENV_ACTIVATE" ]]; then
            # shellcheck source=/dev/null
            source "$VENV_ACTIVATE"
        fi
        python edl.py "$@"
    )
}

EDL_ARGS=(--loader="$LOADER" --memory="$MEMORY")
if [[ "$DRY_RUN" -eq 1 ]]; then
    EDL_ARGS+=(--skipwrite)
    echo "[*] DRY RUN MODE: --skipwrite is set, no real writes will occur."
fi

# =============================================================================
# Pre-flight checks
# =============================================================================
echo "[*] Build directory: $BUILD_DIR"
echo "[*] edl.py directory: $EDL_DIR"
[[ -n "$VENV_ACTIVATE" ]] && echo "[*] Using venv: $VENV_DIR"
echo "[*] Pre-flight checks..."

missing=()
for f in gpt_main0.bin gpt_backup0.bin; do
    [[ -f "$BUILD_DIR/$f" ]] || missing+=("$f")
done
for entry in "${PARTITIONS[@]}"; do
    fname="${entry#*:}"
    [[ -f "$BUILD_DIR/$fname" ]] || missing+=("$fname")
done

if [[ ${#missing[@]} -gt 0 ]]; then
    echo "[!] Missing required files in $BUILD_DIR: ${missing[*]}"
    echo "    Run build_gpt.py, then build_alpine_rootfs.sh or extract_loaders.py, first."
    exit 1
fi

# Warn (don't block) on files that look like all-zero placeholders, since
# flashing those to sbl1/aboot/etc. would leave the device unable to boot.
# A quick heuristic: sample the first 4KB and see if it's entirely zero.
placeholder_warnings=()
for entry in "${PARTITIONS[@]}"; do
    fname="${entry#*:}"
    sample=$(head -c 4096 "$BUILD_DIR/$fname" | tr -d '\0' | wc -c)
    if [[ "$sample" -eq 0 ]]; then
        placeholder_warnings+=("$fname")
    fi
done

if [[ ${#placeholder_warnings[@]} -gt 0 ]]; then
    echo ""
    echo "[!] WARNING: these files look like all-zero placeholders (first 4KB is empty):"
    for f in "${placeholder_warnings[@]}"; do
        echo "      - $f"
    done
    echo "    Flashing zero placeholders to boot-critical partitions will leave the"
    echo "    device unable to boot. Make sure this is intentional (e.g. you're only"
    echo "    testing the GPT step) before continuing."
    echo ""
fi

echo "[+] All required files present."
echo ""
echo "[*] Plan:"
echo "    1. Flash gpt_main0.bin  -> sector 0"
echo "    2. Flash gpt_backup0.bin -> sector $BACKUP_GPT_START_SECTOR"
for entry in "${PARTITIONS[@]}"; do
    name="${entry%%:*}"
    fname="${entry#*:}"
    size=$(stat -c%s "$BUILD_DIR/$fname" 2>/dev/null || stat -f%z "$BUILD_DIR/$fname")
    echo "    - Flash $fname -> partition '$name' ($size bytes)"
done
echo ""

if [[ "$SKIP_CONFIRM" -eq 0 && "$DRY_RUN" -eq 0 ]]; then
    read -r -p "Proceed with flashing to the real device? [y/N] " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "Aborted."
        exit 1
    fi
fi

# =============================================================================
# Step 1: GPT
# =============================================================================
echo ""
echo "[*] Flashing GPT..."
run_edl ws 0 "$BUILD_DIR/gpt_main0.bin" "${EDL_ARGS[@]}"
run_edl ws "$BACKUP_GPT_START_SECTOR" "$BUILD_DIR/gpt_backup0.bin" "${EDL_ARGS[@]}"

echo "[*] Verifying GPT on device..."
run_edl printgpt "${EDL_ARGS[@]}"

if [[ "$DRY_RUN" -eq 0 && "$SKIP_CONFIRM" -eq 0 ]]; then
    read -r -p "GPT looks correct above? Continue to partition writes? [y/N] " confirm2
    if [[ ! "$confirm2" =~ ^[Yy]$ ]]; then
        echo "Stopped after GPT write. Nothing else was flashed."
        exit 0
    fi
fi

# =============================================================================
# Step 2: Individual partitions
# =============================================================================
echo ""
echo "[*] Flashing individual partitions..."
for entry in "${PARTITIONS[@]}"; do
    name="${entry%%:*}"
    fname="${entry#*:}"
    echo ""
    echo "[*] Writing $fname -> partition '$name'"
    run_edl w "$name" "$BUILD_DIR/$fname" "${EDL_ARGS[@]}"
done

echo ""
echo "[+] Done. userdata was NOT flashed (large, not needed to boot-test)."

if [[ "$DO_RESET" -eq 1 ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[*] --reset given but this is a dry run - not actually resetting."
    else
        echo "[*] Resetting device (--resetmode=reset) to attempt normal boot..."
        run_edl reset --resetmode=reset "${EDL_ARGS[@]}"
    fi
else
    echo "[+] Reset the device to attempt boot: (cd \"$EDL_DIR\" && python edl.py reset --resetmode=reset ${EDL_ARGS[*]})"
    echo "[+] Or re-run this script with --reset to do it automatically."
fi