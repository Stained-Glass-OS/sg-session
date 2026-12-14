#!/bin/sh
# sg-diskio's refusals (disk/sg-diskio.c): it does a fixed list of read-only
# things to a whole disk, for the SYSTEM account only. Checked without
# touching a disk: every refusal comes before the disk is opened.
#   - anyone but the account it serves is refused first ("only the SYSTEM
#     account may ask"), whatever they ask;
#   - for that account: partitions, paths and other block devices are not
#     disks; write and destructive ATA commands (WRITE DMA, SMART EXECUTE
#     OFFLINE, SMART WRITE LOG, SECURITY ERASE, DOWNLOAD MICROCODE), other
#     NVMe logs and Identify kinds, wrong sizes, and "open" with no socket to
#     send the disk on are refused; unmount takes only a partition of a disk
#     (whether a mount is a system one is checked in the QA VM gate).
# The real commands on real disks are wine-sg's test/rawdisk-gate.sh (QA VM).
#   sh test/diskio-test.sh [--mutant]   (--mutant: built with SG_MUTANT_DISKIO_ANYONE; must fail)
set -u
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d /var/tmp/sg-diskio-test.XXXXXX)
trap 'rm -rf "$T"' EXIT INT TERM
MUT=; [ "${1:-}" = --mutant ] && MUT=-DSG_MUTANT_DISKIO_ANYONE
me=$(id -un)
cc -O2 -Wall -Wextra -Werror $MUT -DSG_DISKIO_USER="\"$me\"" -o "$T/mine" disk/sg-diskio.c || exit 1
cc -O2 -Wall -Wextra -Werror $MUT -DSG_DISKIO_USER="\"sg-diskio-test-nobody\"" -o "$T/other" disk/sg-diskio.c || exit 1
RC=0
# expect BINARY WHY ARGS...: exit 2 with WHY on stderr
expect() {
    b=$1; why=$2; shift 2
    err=$("$T/$b" "$@" </dev/null 2>&1 >/dev/null); rc=$?
    if [ "$rc" = 2 ] && printf '%s' "$err" | grep -q -- "$why"; then echo "PASS  refused: $b $*"
    else echo "FAIL  $b $*: exit $rc, '$err'"; RC=1; fi
}
# someone else: refused before anything, even a real-looking request
expect other "only the SYSTEM account" ata sda 0001000000a0ec 512
expect other "only the SYSTEM account" nvme-log nvme0n1 2 4294967295 512
expect other "only the SYSTEM account" open sda
# not whole disks
for n in sda1 nvme0n1p1 nvme0 ../sda sda/x "" loop0 dm-0 sr0 md0 mmcblk0p1 mmcblk0boot0 sdabcd; do
    expect mine "not a whole disk" ata "$n" 0001000000a0ec 512
done
# not read-only, or not on the list
expect mine "not a command" ata sda 0001000000a0ca 512      # WRITE DMA
expect mine "not a command" ata sda 0001000000a030 512      # WRITE SECTORS
expect mine "not a command" ata sda d40100004fc2b0 0        # SMART EXECUTE OFFLINE IMMEDIATE (self-test)
expect mine "not a command" ata sda d60100004fc2b0 512      # SMART WRITE LOG
expect mine "not a command" ata sda d90000004fc2b0 0        # SMART DISABLE OPERATIONS
expect mine "not a command" ata sda 0001000000a0f4 512      # SECURITY ERASE UNIT
expect mine "not a command" ata sda 0001000000a092 512      # DOWNLOAD MICROCODE
expect mine "not a command" ata sda 0011000000a02f 8704     # READ LOG EXT past 16 pages
expect mine "wrong size" ata sda 0001000000a0ec 1024
expect mine "bad arguments" ata sda 0001000000a0zz 512
expect mine "bad arguments" ata sda 0001 512
expect mine "not a log" nvme-log nvme0n1 128 4294967295 512 # vendor log
expect mine "not a log" nvme-log nvme0n1 4 4294967295 512   # changed namespace list (reading it clears an event)
expect mine "bad arguments" nvme-log nvme0n1 2 4294967295 8192
expect mine "bad arguments" nvme-log nvme0n1 2 4294967295 510
expect mine "bad arguments" nvme-identify nvme0n1 3 0
expect mine "not a command" nvme-format nvme0n1 0 0
expect mine "stdout is not a socket" open sda
expect mine "stdout is not a socket" open sda rw
expect mine "not a command" open sda rw2
expect other "only the SYSTEM account" open sda rw
# unmount (FSCTL_LOCK_VOLUME / FSCTL_DISMOUNT_VOLUME): partitions of whole disks only
expect other "only the SYSTEM account" unmount sda1
expect other "only the SYSTEM account" unmount sda1 force
for n in ../sda1 sda1/x "" loop0 dm-0 sr0 md0 . .. sdzz9; do
    expect mine "not a partition of a disk" unmount "$n"
done
expect other "only the SYSTEM account" remount sda1
for n in ../sda1 sda1/x "" loop0 dm-0 sdzz9; do
    expect mine "not a partition of a disk" remount "$n"
done
expect mine "not a whole disk" unmount sda1 now
expect mine "not a whole disk" rescan sda1
expect other "only the SYSTEM account" rescan sda
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
