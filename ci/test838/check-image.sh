#!/bin/bash
# Checks a disk after Windows has written to it. Run as root.
# Usage: check-image.sh <name> <dir with fs.vhdx, manifest.sha256, windows.txt> <log dir>
# Prints one summary row, and exits 1 if anything is wrong.
set -uo pipefail
export LC_ALL=C
name=$1 in=$2 logs=$3
mkdir -p "$logs"

fail() { echo "| $name | **no result** | $1 | | | |"; exit 1; }

[ -f "$in/fs.vhdx" ] || fail "Windows job produced no disk"
# "untouched" is the control: the same disk, which Windows never saw
[ "$name" = untouched ] || grep -q '^detached cleanly' "$in/windows.txt" 2>/dev/null || fail "Windows run did not finish"

tmp=$(mktemp -d)
qemu-img convert -O raw "$in/fs.vhdx" "$tmp/disk.raw" || fail "could not convert the disk"
loop=$(losetup -fP --show "$tmp/disk.raw") || fail "losetup"
udevadm settle
dev=${loop}p1
bad=0

# 1. btrfs check. Only lowmem mode compares each block group's used value, so run both.
btrfs check --check-data-csum "$dev" > "$logs/$name-check.txt" 2>&1; rc1=$?
btrfs check --mode=lowmem "$dev" > "$logs/$name-check-lowmem.txt" 2>&1; rc2=$?
used=$(grep -hcE 'used [0-9]+ but extent items used' "$logs/$name-check-lowmem.txt")
fst=$(cat "$logs/$name-check.txt" "$logs/$name-check-lowmem.txt" | grep -v "\] checking" | grep -ciE 'free space (tree|info|extent)|cache and super|there is no free space entry|wanted bytes')
check="ok"
if [ $rc1 -ne 0 ] || [ $rc2 -ne 0 ]; then check="**errors** (exit $rc1/$rc2)"; bad=1; fi
[ "$used" -gt 0 ] && bad=1

# 2. mount it read-only: duplicate names, and does Linux read what Windows wrote?
mkdir "$tmp/mnt"
dups="?" data="?"
if [ "$name" = untouched ]; then
    dups=n/a data=n/a
elif mount -o ro "$dev" "$tmp/mnt"; then
    # listing from readdir, without stat, so that both copies of a name show up
    find "$tmp/mnt/windows" -printf '%P\n' 2>"$logs/$name-find-errors.txt" | sort -f | uniq -di > "$logs/$name-duplicates.txt"
    dups=$(wc -l < "$logs/$name-duplicates.txt")
    [ "$dups" -gt 0 ] && bad=1
    if (cd "$tmp/mnt/windows" && sha256sum --quiet -c -) < "$in/manifest.sha256" > "$logs/$name-data.txt" 2>&1; then
        data="ok"
    else
        data="**mismatch**"; bad=1
    fi
    umount "$tmp/mnt"
else
    dups="won't mount"; bad=1
fi

# 3. let Linux write to it, which is what trips the kernel's own checks
dmesg -C
write="ok"
if mount "$dev" "$tmp/mnt"; then
    dd if=/dev/urandom of="$tmp/mnt/linux.bin" bs=1M count=600 status=none && rm "$tmp/mnt/linux.bin" \
        && rm -rf "$tmp"/mnt/{windows,work/*} && sync && btrfs balance start -dusage=50 "$tmp/mnt" > /dev/null || write="**failed**"
    umount "$tmp/mnt"
else
    write="**won't mount**"
fi
dmesg | grep -i btrfs > "$logs/$name-dmesg.txt"
# Ignore this one message only if the untouched disk gives it too, as then it isn't down to Windows
noise='^$'
grep -q 'unable to release extent buffer' "$logs/untouched-dmesg.txt" && noise='unable to release extent buffer'
grep -vE "$noise" "$logs/$name-dmesg.txt" | grep -qE 'BTRFS (error|critical|warning)|forced readonly|Transaction aborted' && write="$write, **kernel errors**"
[ "$write" = "ok" ] || bad=1

losetup -d "$loop"
rm -rf "$tmp"

echo "| $name | $check | $used wrong / $fst lines | $dups | $data | $write |"
exit $bad
