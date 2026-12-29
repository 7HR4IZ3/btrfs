#!/bin/bash
# Checks a disk after Windows has written to it. Run as root.
# Usage: check-image.sh <name> <dir with fs.vhdx, manifest.sha256, windows.txt> <log dir>
# RM_FIRST=1 makes Linux delete before it writes, for full disks, and DD_MB is how much it writes.
# Prints one summary row. Exits 1 if anything is wrong, or 2 if a command got stuck.
set -uo pipefail
export LC_ALL=C
name=$1 in=$(realpath "$2") logs=$3
mkdir -p "$logs"
logs=$(realpath "$logs")
steps="$logs/$name-steps.txt"
: > "$steps"
exec 3>&1
bad=0 check="?" used="?" fst="?" dups="?" data="?" write="?"

fail() { echo "| $name | **no result** | $1 | | | |" >&3; exit 1; }

# Says what a stuck command was doing. It may be stuck inside the kernel, where it can't be killed,
# so don't wait for it.
stuck() {
    {
        echo "stuck after $1s: $3"
        ps -eo pid,stat,etimes,wchan:30,args | grep -E '^ *[0-9]+ +[DR]' | grep -v ' ps -eo'
        for p in $2 $(pgrep -P "$2"); do echo "--- stack of $p"; cat "/proc/$p/stack"; done
        echo w > /proc/sysrq-trigger
        sleep 1
        echo '--- kernel log'
        dmesg | tail -n 60
    } > "$logs/$name-stuck.txt" 2>&1
    kill -9 "$2" 2>/dev/null
    echo "| $name | $check | $used wrong / $fst lines | $dups | $data | **stuck**: $3 |" >&3
    [ $bad -eq 0 ] || exit 1   # what was checked before this is already enough to fail it
    exit 2
}

# limit <seconds> <command...>: runs a command, giving up on the whole disk if it takes too long
limit() {
    local secs=$1 start=$SECONDS pid rc; shift
    "$@" 3>&- & pid=$!
    while kill -0 $pid 2>/dev/null; do
        [ $((SECONDS - start)) -lt "$secs" ] || stuck "$secs" $pid "${*//$tmp/}"
        sleep 0.2
    done
    wait $pid; rc=$?
    echo "$((SECONDS - start))s, exit $rc: ${*//$tmp/}" >> "$steps"
    return $rc
}

[ -f "$in/fs.vhdx" ] || fail "Windows job produced no disk"
# "untouched" is the control: the same disk, which Windows never saw
[ "$name" = untouched ] || grep -q '^detached cleanly' "$in/windows.txt" 2>/dev/null || fail "Windows run did not finish"

tmp=$(mktemp -d)
# a disk image that was cut off has its own log to replay first
case $name in *-cut*) limit 300 qemu-img check -r all "$in/fs.vhdx" > "$logs/$name-replay.txt" 2>&1;; esac
limit 300 qemu-img convert -O raw "$in/fs.vhdx" "$tmp/disk.raw" > /dev/null 2>&1 || fail "could not convert the disk"
loop=$(losetup -fP --show "$tmp/disk.raw") || fail "losetup"
udevadm settle
dev=${loop}p1

# 1. btrfs check. Only lowmem mode compares each block group's used value, so run both.
limit 600 btrfs check --check-data-csum "$dev" > "$logs/$name-check.txt" 2>&1; rc1=$?
limit 600 btrfs check --mode=lowmem "$dev" > "$logs/$name-check-lowmem.txt" 2>&1; rc2=$?
used=$(grep -hcE 'used [0-9]+ but extent items used' "$logs/$name-check-lowmem.txt")
fst=$(cat "$logs/$name-check.txt" "$logs/$name-check-lowmem.txt" | grep -v "\] checking" | grep -ciE 'free space (tree|info|extent)|cache and super|there is no free space entry|wanted bytes')
check="ok"
if [ $rc1 -ne 0 ] || [ $rc2 -ne 0 ]; then check="**errors** (exit $rc1/$rc2)"; bad=1; fi
[ "$used" -gt 0 ] && bad=1
# Space still marked as used by files that are gone, grouped by its size and where in the file it was
sed -nE 's/.*extent\[[0-9]+, ([0-9]+)\] referencer count mismatch \(root:? ([0-9]+),? owner:? [0-9]+,? offset:? ([0-9]+)\).*/size \1, root \2, offset \3/p' \
    "$logs/$name-check-lowmem.txt" | sort | uniq -c | sort -rn > "$logs/$name-leaks.txt"
leaks=$(awk '{ n += $1 } END { print n + 0 }' "$logs/$name-leaks.txt")
[ "$leaks" -gt 0 ] && check="$check, $leaks leaked"

# how many pieces of files are compressed, and how (3 is zstd)
case $name in *zstd*|untouched) btrfs inspect-internal dump-tree -t 5 "$dev" 2> /dev/null | grep -oE "compression [0-9]" | sort | uniq -c > "$logs/$name-compressed.txt";; esac

# 2. mount it read-only: duplicate names, and does Linux read what Windows wrote?
mkdir "$tmp/mnt"
errors="$logs/$name-errors.txt"
if [ "$name" = untouched ]; then
    dups=n/a data=n/a
elif limit 120 mount -o ro "$dev" "$tmp/mnt" >> "$errors" 2>&1; then
    # listing from readdir, without stat, so that both copies of a name show up
    limit 300 find "$tmp/mnt/windows" -printf '%P\n' > "$tmp/names.txt" 2>> "$errors"
    sort -f "$tmp/names.txt" | uniq -di > "$logs/$name-duplicates.txt"
    dups=$(wc -l < "$logs/$name-duplicates.txt")
    [ "$dups" -gt 0 ] && bad=1
    if limit 600 env -C "$tmp/mnt/windows" sha256sum --quiet -c "$in/manifest.sha256" > "$logs/$name-data.txt" 2>&1; then
        data="ok"
    else
        data="**mismatch**"; bad=1
    fi
    limit 120 umount "$tmp/mnt" >> "$errors" 2>&1
else
    dups="won't mount"; bad=1
fi

# 3. let Linux write to it, which is what trips the kernel's own checks
linux_write() {
    [ -z "${RM_FIRST:-}" ] || { limit 300 rm -rf "$tmp"/mnt/{windows,prealloc,work/*} && limit 300 sync -f "$tmp/mnt"; } || return 1
    limit 300 dd if=/dev/urandom of="$tmp/mnt/linux.bin" bs=1M count="${DD_MB:-600}" status=none &&
    limit 300 rm "$tmp/mnt/linux.bin" &&
    limit 300 rm -rf "$tmp"/mnt/{windows,prealloc,work/*} &&
    limit 300 sync -f "$tmp/mnt" &&
    limit 600 btrfs balance start -dusage=50 "$tmp/mnt"
}
dmesg -C
write="ok"
if limit 120 mount "$dev" "$tmp/mnt" >> "$errors" 2>&1; then
    linux_write >> "$errors" 2>&1 || write="**failed**"
    limit 300 umount "$tmp/mnt" >> "$errors" 2>&1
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

echo "| $name | $check | $used wrong / $fst lines | $dups | $data | $write |" >&3
exit $bad
