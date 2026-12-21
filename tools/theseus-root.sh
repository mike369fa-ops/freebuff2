#!/usr/bin/env bash
# theseus-root.sh — the whole system as one writable root, and nothing copied.
#
# `lowerdir=/` is the entire host root filesystem, read-only by construction:
# every file the system runs on is there, addressed the same way it is on the
# host, with no build step, no rootfs tarball, and no 2.4 GiB of curated
# packages that will be stale next week. The writable layer is `upper/`, and it
# starts empty: every file in it is a part that has been *replaced*. That list
# is the ledger this phase is about — the chroot is the same system until a
# part changes, and after it changes the old part is still in the lower layer.
#
# The root filesystem alone is not the whole system: /mnt/data* are separate
# mounts, and they are where the code, the spool and the 40k repo corpus live.
# They are folded in read-only, so the view is of the real system and the only
# writable thing inside it is the upper layer. `/mnt/data3/kant/theseus` is
# covered by an empty tmpfs inside the view, which (a) stops the chroot from
# looking at its own upper layer and (b) stops the merged root from appearing
# inside its own /mnt.
#
#   tools/theseus-root.sh status     what is mounted, and what is replaced
#   tools/theseus-root.sh mount      mount (idempotent)
#   tools/theseus-root.sh umount     unmount everything, keep upper/
#   tools/theseus-root.sh sweep      unmount, then delete upper/ (start over)
#
# The upper layer is the state. `umount` keeps it; nothing else does.
set -euo pipefail

ROOT=${THESEUS_ROOT:-/mnt/data3/kant/theseus}
MERGED=$ROOT/root
UPPER=$ROOT/upper
WORK=$ROOT/work
HIDE=$ROOT/hide            # empty dir, tmpfs source
DATA_MOUNTS=${THESEUS_DATA_MOUNTS:-/mnt/data1 /mnt/data2 /mnt/data3 /mnt/data4}

say() { printf '%s\n' "$*" >&2; }

need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    exec sudo --preserve-env=THESEUS_ROOT,THESEUS_DATA_MOUNTS "$0" "$@"
  fi
}

# Reverse of mount order: the tmpfs and the data binds first, the overlay last.
unmount_all() {
  local m
  for m in /mnt/data4/kant/theseus /mnt/data3/kant/theseus; do
    mountpoint -q "$MERGED$m" && umount -l "$MERGED$m" || true
  done
  for m in /mnt/data4 /mnt/data3 /mnt/data2 /mnt/data1; do
    mountpoint -q "$MERGED$m" && umount -l "$MERGED$m" || true
  done
  mountpoint -q "$MERGED" && umount -l "$MERGED" || true
}

mount_overlay() {
  mkdir -p "$UPPER" "$WORK" "$MERGED" "$HIDE"
  chmod 755 "$ROOT"
  if ! mountpoint -q "$MERGED"; then
    # `redirect_dir=on` keeps a renamed directory working when only its parent
    # is in the upper layer; metacopy stays off so a replaced part is always
    # whole-file, which is what the ledger claims.
    mount -t overlay overlay \
      -o "lowerdir=/,upperdir=$UPPER,workdir=$WORK,redirect_dir=on" \
      "$MERGED"
  fi
  local d
  for d in $DATA_MOUNTS; do
    [ -d "$d" ] || continue
    mkdir -p "$MERGED$d"
    if ! mountpoint -q "$MERGED$d"; then
      mount --bind "$d" "$MERGED$d"
      mount -o remount,ro,bind "$MERGED$d"
    fi
  done
  # The one thing the chroot must not see: the layer it is writing to.
  local hidden=$MERGED/mnt/data3/kant/theseus
  if [ -d "$hidden" ] && ! mountpoint -q "$hidden"; then
    mount -t tmpfs -o size=4k,mode=0555 theseus-hidden "$hidden"
  fi
}

status() {
  local m
  if mountpoint -q "$MERGED"; then
    say "merged:  $MERGED (mounted)"
    findmnt -no SOURCE,OPTIONS "$MERGED" | cut -c1-200 || true
  else
    say "merged:  $MERGED (not mounted)"
  fi
  for m in $DATA_MOUNTS; do
    if mountpoint -q "$MERGED$m"; then
      say "data:    $m read-only"
    fi
  done
  local n bytes
  n=$(find "$UPPER" -mindepth 1 2>/dev/null | wc -l)
  bytes=$(du -sb "$UPPER" 2>/dev/null | cut -f1)
  say "upper:   $UPPER — $n entries, ${bytes:-0} bytes replaced"
  if [ "$n" -gt 0 ]; then
    find "$UPPER" -mindepth 1 -maxdepth 6 2>/dev/null | sed "s|^$UPPER|  .|" | head -20 >&2
  fi
}

case "${1:-status}" in
  mount) need_root "$@"; unmount_all; mount_overlay; status ;;
  umount) need_root "$@"; unmount_all; status ;;
  sweep)
    need_root "$@"
    unmount_all
    rm -rf "$UPPER" "$WORK"
    mkdir -p "$UPPER" "$WORK"
    status
    ;;
  status) status ;;
  *) say "usage: $0 {mount|umount|sweep|status}"; exit 2 ;;
esac
