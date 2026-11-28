#!/bin/bash
# Safely format an unused NVMe block device as XFS (with reflink=1 for CoW clones)
# and mount it at /srv/ci (or --mount DIR) with an /etc/fstab UUID entry.
#
# Defaults to dry-run mode. Pass --apply to actually format and mount.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./runners/mount-nvme.sh --device /dev/nvme1n1 [--mount /srv/ci] [--apply] [--force]

Options:
  --device DEV    Target block device (e.g. /dev/nvme1n1). Inspect available disks with `lsblk`.
  --mount DIR     Mount point (default: /srv/ci).
  --apply         Execute mkfs.xfs, mount, and append UUID entry to /etc/fstab (default is dry-run).
  --force         Allow formatting a device that already has a filesystem signature (still refuses mounted disks).
  -h, --help      Show this help message.
EOF
}

DEVICE=
MOUNT_DIR=/srv/ci
APPLY=0
FORCE=0

while (( $# )); do
  case $1 in
    --device) shift; DEVICE=${1:-} ;;
    --device=*) DEVICE=${1#--device=} ;;
    --mount) shift; MOUNT_DIR=${1:-} ;;
    --mount=*) MOUNT_DIR=${1#--mount=} ;;
    --apply) APPLY=1 ;;
    --force) FORCE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 64 ;;
  esac
  shift
done

if [[ -z $DEVICE || $DEVICE != /dev/* ]]; then
  printf 'Error: --device must be a block device path like /dev/nvme1n1.\n' >&2
  exit 64
fi
if [[ $MOUNT_DIR != /* ]]; then
  printf 'Error: --mount must be an absolute path.\n' >&2
  exit 64
fi

if (( ! APPLY )); then
  printf 'Dry run (pass --apply to execute):\n'
  printf '  1. Verify %s is an unmounted block device with no existing filesystem%s.\n' \
    "$DEVICE" "$( (( FORCE )) && printf ' (--force will overwrite existing unmounted signatures)' )"
  printf '  2. mkfs.xfs -m reflink=1,crc=1%s %s\n' "$( (( FORCE )) && printf ' -f' )" "$DEVICE"
  printf '  3. mkdir -p %s && mount -o noatime,discard %s %s\n' "$MOUNT_DIR" "$DEVICE" "$MOUNT_DIR"
  printf '  4. Add UUID=<uuid> %s xfs defaults,noatime,discard,nofail 0 2 to /etc/fstab.\n' "$MOUNT_DIR"
  exit 0
fi

if [[ $(uname -s) != Linux ]]; then
  printf 'Error: mount-nvme.sh only runs on Linux.\n' >&2
  exit 1
fi

run_root() {
  if (( EUID == 0 )); then "$@"; else sudo "$@"; fi
}

[[ -b $DEVICE ]] || { printf 'Error: %s is not a block device.\n' "$DEVICE" >&2; exit 1; }
command -v mkfs.xfs >/dev/null 2>&1 || {
  printf 'Error: mkfs.xfs not found. Install it first: sudo apt-get update && sudo apt-get install -y xfsprogs\n' >&2
  exit 1
}

if lsblk -nr -o MOUNTPOINT "$DEVICE" | grep -q '[^[:space:]]'; then
  printf 'Refusing to format %s: device or one of its partitions is currently mounted.\n' "$DEVICE" >&2
  exit 1
fi

if (( ! FORCE )) && run_root blkid "$DEVICE" >/dev/null 2>&1; then
  printf 'Refusing to format %s: existing filesystem or partition table detected (pass --force to overwrite).\n' "$DEVICE" >&2
  exit 1
fi

mkfs_args=(-m 'reflink=1,crc=1')
(( FORCE )) && mkfs_args+=(-f)

printf 'Formatting %s as XFS (reflink=1)...\n' "$DEVICE"
run_root mkfs.xfs "${mkfs_args[@]}" "$DEVICE"

uuid=$(run_root blkid -s UUID -o value "$DEVICE")
[[ -n $uuid ]] || { printf 'Error: could not read UUID for %s.\n' "$DEVICE" >&2; exit 1; }

run_root mkdir -p "$MOUNT_DIR"
if ! grep -Fq "UUID=$uuid " /etc/fstab; then
  printf 'UUID=%s %s xfs defaults,noatime,discard,nofail 0 2\n' "$uuid" "$MOUNT_DIR" |
    run_root tee -a /etc/fstab >/dev/null
fi
run_root mount "$MOUNT_DIR"

printf 'Mounted %s (UUID=%s) at %s with XFS reflinks enabled.\n' "$DEVICE" "$uuid" "$MOUNT_DIR"
df -h "$MOUNT_DIR"
