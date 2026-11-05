#!/usr/bin/env bash
# flash.sh - write the exam image to ONE USB stick and make its work partition.
#
#   bash flash.sh --list                          show the USB sticks that are plugged in (no sudo needed)
#   sudo bash flash.sh ID /dev/sdX                test stick: no paper on it
#   sudo bash flash.sh --set A ID /dev/sdX        exam stick with everything in papers/A/ (read-only, in ~/exam/paper/)
#
# ID is the number written on the stick's label, for example 07.
# EVERYTHING on the stick is erased. The script refuses any device that is not a USB disk of 4-256 GB,
# and asks you to type YES after showing the stick's name and size.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)   # the kit folder
IMG=${EXAM_BUILD:-/var/tmp/exam-usb-build}/out/exam.img
PAPERS=$HERE/papers   # papers/A/ and papers/B/: every file there is copied to the stick, read-only
WORK_MIB=2048          # work partition: 2 GiB, or what is left on a small (4 GB) stick, at least 512 MiB

list_sticks() {
    echo "USB disks plugged in now:"
    lsblk -d -n -o NAME,TRAN,RM,HOTPLUG,SIZE,MODEL | awk '$2 == "usb" {print "   /dev/" $0}'
}

if [ "${1:-}" = "--list" ]; then list_sticks; exit 0; fi

SET=none
if [ "${1:-}" = "--set" ]; then SET=${2:-}; shift 2; fi
[ $# -eq 2 ] || { sed -n 2,11p "$0"; exit 1; }
ID=$1
DEV=$2

[ "$(id -u)" = 0 ] || { echo "Please run with sudo."; exit 1; }
case "$SET" in A|B|none) ;; *) echo "--set must be A or B"; exit 1 ;; esac
[[ "$ID" =~ ^[0-9]{1,3}$ ]] || { echo "ID must be a number, for example 07"; exit 1; }
ID=$(printf '%02d' "$((10#$ID))")
[ -r "$IMG" ] || { echo "No image at $IMG. Run build_image.sh first."; exit 1; }

# ------------------------------------------------------------------ safety checks on the device
[[ "$DEV" =~ ^/dev/sd[a-z]+$ ]] || { echo "Refusing $DEV: give the whole stick, like /dev/sdb (not sdb1)."; exit 1; }
[ -b "$DEV" ] || { echo "$DEV does not exist."; list_sticks; exit 1; }
NAME=${DEV#/dev/}
TRAN=$(lsblk -d -n -o TRAN "$DEV" | tr -d ' ')
[ "$TRAN" = "usb" ] || { echo "Refusing $DEV: it is not a USB device (it is '$TRAN')."; exit 1; }
BYTES=$(lsblk -d -n -b -o SIZE "$DEV" | tr -d ' ')
GB=$((BYTES / 1000000000))
# a "4 GB" stick really holds about 3.6-4.0 GB, a "256 GB" one about 250-258 GB
{ [ "$BYTES" -ge 3000000000 ] && [ "$BYTES" -le 280000000000 ]; } || { echo "Refusing $DEV: size ${GB} GB is outside 4-256 GB."; exit 1; }
FREE_MIB=$(( (BYTES - $(stat -c %s "$IMG")) / 1048576 - 2 ))
[ "$FREE_MIB" -ge 512 ] || { echo "Refusing $DEV: too small (only ${FREE_MIB} MiB left after the system; need 512)."; exit 1; }
[ "$FREE_MIB" -lt "$WORK_MIB" ] && WORK_MIB=$FREE_MIB
ROOTDEV=$(lsblk -n -o PKNAME "$(findmnt -n -o SOURCE /)" 2>/dev/null | head -n 1)
[ "$ROOTDEV" != "$NAME" ] || { echo "Refusing $DEV: this computer is running from it."; exit 1; }
if [ "$SET" != none ]; then
    [ -n "$(find "$PAPERS/$SET" -maxdepth 1 -type f ! -name '.*' 2>/dev/null)" ] || { echo "No files in $PAPERS/$SET/ (put the Set $SET paper there)"; exit 1; }
    [ -z "$(find "$PAPERS/$SET" -mindepth 1 -type d)" ] || { echo "$PAPERS/$SET/ must contain files only, no folders"; exit 1; }
fi

MODEL=$(lsblk -d -n -o VENDOR,MODEL "$DEV" | tr -s ' ')
echo
echo "   Stick:  $DEV   $MODEL   ${GB} GB"
echo "   Will become: exam stick $ID, paper: $SET, work space ${WORK_MIB} MiB"
echo "   EVERYTHING ON IT WILL BE ERASED."
if [ "${FLASH_YES:-}" != "1" ]; then
    read -r -p "   Type YES to continue: " ans
    [ "$ans" = "YES" ] || { echo "Stopped. Nothing was written."; exit 1; }
fi

# ------------------------------------------------------------------ write
for p in $(lsblk -n -l -o NAME "$DEV" | tail -n +2); do
    if findmnt -n "/dev/$p" >/dev/null; then umount "/dev/$p"; fi
done
wipefs -q -a "$DEV" || true
echo "[$ID] writing the image ($(du -h "$IMG" | cut -f1)) ..."
dd if="$IMG" of="$DEV" bs=4M conv=fsync oflag=direct status=progress
sync

echo "[$ID] making the work partition ..."
sfdisk -q --relocate gpt-bak-std "$DEV"
echo ",${WORK_MIB}MiB,L" | sfdisk -q --append "$DEV"
sfdisk -q --part-label "$DEV" 2 EXAMWORK
blockdev --rereadpt "$DEV" 2>/dev/null || partprobe "$DEV" 2>/dev/null || true
udevadm settle
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -b "${DEV}2" ] && break; sleep 1; done
[ -b "${DEV}2" ] || { echo "[$ID] ${DEV}2 did not appear"; exit 1; }

T=$(mktemp -d /tmp/examwork.XXXXXX)
echo "$ID" > "$T/ID.txt"
if [ "$SET" != none ]; then
    mkdir "$T/paper"
    find "$PAPERS/$SET" -maxdepth 1 -type f ! -name '.*' -exec cp {} "$T/paper/" \;
    chown -R 0:0 "$T/paper"; chmod 0444 "$T"/paper/*; chmod 0555 "$T/paper"
    chown 1000:1000 "$T/ID.txt"
else
    echo "TEST STICK - no exam paper" > "$T/TEST_STICK.txt"
    chown 1000:1000 "$T/ID.txt" "$T/TEST_STICK.txt"
fi
chmod 0444 "$T/ID.txt"
mkfs.ext4 -q -F -L EXAMWORK -E root_owner=1000:1000 -d "$T" "${DEV}2"
# remove the temporary folder (fixed file names only)
rm -f "$T/ID.txt" "$T/TEST_STICK.txt"
if [ -d "$T/paper" ]; then chmod 0755 "$T/paper"; find "$T/paper" -maxdepth 1 -type f -delete; rmdir "$T/paper"; fi
rmdir "$T"

echo "[$ID] checking the copy ..."
# compare everything except the first and last MiB (the partition table changed there)
C=$(( $(stat -c %s "$IMG") / 1048576 - 2 ))
WANT=$(dd if="$IMG" bs=1M skip=1 count=$C status=none | sha256sum | cut -d' ' -f1)
GOT=$(dd if="$DEV" bs=1M skip=1 count=$C iflag=direct status=none | sha256sum | cut -d' ' -f1)
[ "$WANT" = "$GOT" ] || { echo "[$ID] CHECK FAILED: the stick does not match the image. Use another stick."; exit 1; }
sync
echo "[$ID] DONE: $DEV is exam stick $ID (paper: $SET). You can take it out now."
