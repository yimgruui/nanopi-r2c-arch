#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
set -euo pipefail

# Grow the root partition and filesystem to fill the SD card on first boot.
# Uses parted (already in the image) instead of cloud-utils/growpart, which
# pulled python and qemu-img into the image for a single shell script.

log() { printf '%s\n' "$*"; }
die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

src="$(findmnt -no SOURCE /)"
[ -n "$src" ] || die "cannot determine the root device"
[ -b "$src" ] || die "root source $src is not a block device"

pkname="$(lsblk -no PKNAME "$src" | head -n1)"
[ -n "$pkname" ] || die "root device $src is not a plain partition"

part="$(cat "/sys/class/block/${src##*/}/partition")"
dev="/dev/$pkname"

before="$(blockdev --getsize64 "$src" 2>/dev/null || echo 0)"

log "Growing partition ${part} on ${dev}..."
if ! printf 'Yes\n' | parted ---pretend-input-tty "$dev" resizepart "$part" 100%; then
    die "parted could not grow ${dev}${part}"
fi

# The kernel learns about the new partition size asynchronously. partx is
# best-effort (recent kernels refresh on their own), but udev must settle
# before blockdev/resize2fs read the device size.
partx -u "$dev" 2>/dev/null || true
udevadm settle --timeout=10 2>/dev/null || true

after="$(blockdev --getsize64 "$src" 2>/dev/null || echo 0)"
if [ "$after" -le "$before" ]; then
    die "partition ${dev}${part} did not grow (${before} -> ${after} bytes)"
fi
log "Partition grown: ${before} -> ${after} bytes"

resize2fs "$src" || die "resize2fs failed on $src"

# Only disable the unit after a successful resize; leaving it enabled makes
# the next boot retry instead of silently keeping a small filesystem.
if systemctl disable resize-rootfs.service; then
    log "Root filesystem resized successfully."
else
    log "Root filesystem resized, but could not disable resize-rootfs.service; it will retry on next boot."
fi
