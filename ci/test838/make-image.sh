#!/bin/bash
# Makes the throwaway btrfs disk that Windows will write to. Run as root.
# Usage: make-image.sh <output.vhdx>
set -euxo pipefail
out=$1
tmp=$(mktemp -d)

truncate -s 8G "$tmp/disk.raw"
parted -s "$tmp/disk.raw" mklabel gpt mkpart linux btrfs 1MiB 100%
loop=$(losetup -fP --show "$tmp/disk.raw")
udevadm settle

# same on-disk features as a current CachyOS install
mkfs.btrfs -q -O free-space-tree,block-group-tree "${loop}p1"
mkdir "$tmp/mnt"
mount "${loop}p1" "$tmp/mnt"

# a subvolume with a snapshot, so that Windows has shared extents to drop
btrfs subvolume create "$tmp/mnt/work"
set +x
for i in $(seq 1 3000); do
    d="$tmp/mnt/work/Dir$((i % 30))"
    mkdir -p "$d"
    head -c $((8192 + RANDOM * 3)) /dev/urandom > "$d/Shared_$i.Dat"
done
set -x
sync
btrfs subvolume snapshot "$tmp/mnt/work" "$tmp/mnt/snap"

# files with space reserved past their end, half of them empty
mkdir "$tmp/mnt/prealloc"
set +x
for i in $(seq 1 200); do
    f="$tmp/mnt/prealloc/$((i % 2 ? 1 : 2))_$i.Part"
    head -c $((i % 2 * 5000)) /dev/urandom > "$f"
    fallocate -n -l 1M "$f"
done
set -x
sync
umount "$tmp/mnt"

btrfs check "${loop}p1"
btrfs check --mode=lowmem "${loop}p1"
btrfs inspect-internal dump-super "${loop}p1" | grep -A12 -E 'compat_ro_flags|^incompat_flags'
losetup -d "$loop"

qemu-img convert -O vhdx -o subformat=dynamic "$tmp/disk.raw" "$out"
rm -rf "$tmp"
ls -l "$out"
