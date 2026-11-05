#!/usr/bin/env bash
# wipe_to_ntfs.sh - turn exam sticks back into normal storage sticks (one NTFS partition, whole stick).
#
#   sudo bash wipe_to_ntfs.sh            wipe every SAFE exam stick plugged in now (up to 4 on the hub)
#   bash wipe_to_ntfs.sh --status        show the sticks wiped so far
#
# A stick is only wiped when it is SAFE:
#   COLLECTED  its exam files are byte-for-byte the same as a copy in collected/ (hashes compared now), or
#   UNUSED     it has no student files (only ID.txt, paper/, TEST_STICK.txt: a spare or the test stick).
# Anything else is REFUSED and left exactly as it is. Only USB sticks that are exam sticks
# (they have the EXAMWORK partition) are ever touched. You type YES once for the whole batch.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)   # the kit folder
COLLECTED=$HERE/collected
BUILD=${EXAM_BUILD:-/var/tmp/exam-usb-build}
LOG=$HERE/wiped.csv
MNTBASE=$BUILD/wipe_mnt
LABEL=USB

# the same file list and hash format as collect.sh, so the two can be compared exactly
hash_tree() { ( cd "$1" && find . -path ./lost+found -prune -o -type f -print0 | sort -z | xargs -0 -r sha256sum ); }

# decide SRC ID -> prints "COLLECTED <folder>", "UNUSED" or "REFUSE <reason>"
decide() {
    local src=$1 id=$2 sums folder
    sums=$(hash_tree "$src")
    # find the copy by the INFO.txt that collect.sh wrote into it ("stick: 55 (set A)"), so renamed
    # folders and hand-edited index.csv rows do not matter
    if [ -n "$id" ]; then
        for info in "$COLLECTED"/*/INFO.txt; do
            [ -r "$info" ] && grep -q "^stick: $id (" "$info" || continue
            folder=$(dirname "$info")
            if [ -r "$folder/SHA256SUMS" ] && [ -s "$folder/exam.tar" ] && [ "$sums" = "$(cat "$folder/SHA256SUMS")" ]; then
                echo "COLLECTED $(basename "$folder")"; return
            fi
        done
    fi
    # unused: every file is one the flash script put there
    if ! printf '%s\n' "$sums" | awk '{print $2}' | grep -v -x -E '\./(ID\.txt|TEST_STICK\.txt|paper/[^/]+)' | grep -q .; then
        echo "UNUSED"; return
    fi
    echo "REFUSE not-collected-or-changed (run collect.sh on it first)"
}

if [ "${1:-}" = "--status" ]; then
    [ -r "$LOG" ] && column -t -s, "$LOG" || echo "No sticks wiped yet."
    exit 0
fi
if [ "${1:-}" = "--test-decide" ]; then      # for testing: bash wipe_to_ntfs.sh --test-decide DIR ID
    decide "$2" "$3"; exit 0
fi

[ "$(id -u)" = 0 ] || { echo "Please run with sudo."; exit 1; }
command -v mkfs.ntfs >/dev/null || { echo "mkfs.ntfs is missing (Ubuntu: apt install ntfs-3g, Arch: pacman -S ntfsprogs)"; exit 1; }
mkdir -p "$MNTBASE"
[ -e "$LOG" ] || echo "stick,roll,device,size_gb,reason,result,wiped_at" > "$LOG"
ROOTDEV=$(lsblk -n -o PKNAME "$(findmnt -n -o SOURCE /)" 2>/dev/null | head -n 1)

# ------------------------------------------------------------------ find exam sticks and check each one
DISKS=(); IDS=(); ROLLS=(); WHY=()
while read -r line; do
    [[ "$line" =~ NAME=\"([^\"]*)\"\ PARTLABEL=\"([^\"]*)\"\ PKNAME=\"([^\"]*)\" ]] || continue
    part=${BASH_REMATCH[1]}; pl=${BASH_REMATCH[2]}; disk=${BASH_REMATCH[3]}
    [ "$pl" = EXAMWORK ] && [[ "$part" =~ ^sd[a-z]+[0-9]+$ ]] && [[ "$disk" =~ ^sd[a-z]+$ ]] || continue
    [ "$disk" != "$ROOTDEV" ] || continue
    [ "$(lsblk -d -n -o TRAN "/dev/$disk" | tr -d ' ')" = usb ] || { echo "skipping /dev/$disk: not USB"; continue; }
    bytes=$(lsblk -d -n -b -o SIZE "/dev/$disk" | tr -d ' ')
    { [ "$bytes" -ge 3000000000 ] && [ "$bytes" -le 280000000000 ]; } || { echo "skipping /dev/$disk: not 4-256 GB"; continue; }

    for t in $(findmnt -n -o TARGET "/dev/$part" 2>/dev/null); do umount "$t" || true; done
    m=$MNTBASE/$part; mkdir -p "$m"
    if ! mount -t ext4 -o ro,noload,nosuid,nodev,noexec "/dev/$part" "$m" 2>/dev/null; then
        echo "   /dev/$disk: REFUSED, its work partition cannot be read (put it aside; do not repair it)"; rmdir "$m"; continue
    fi
    id=$(head -c 16 "$m/ID.txt" 2>/dev/null | tr -cd '0-9' || true)
    roll=$(sed -n 2p "$m/STUDENT.txt" 2>/dev/null | tr -d '\r,' | tr -cd '[:alnum:]-' | tr a-z A-Z | cut -c1-20 || true)
    verdict=$(decide "$m" "$id")
    umount "$m"; rmdir "$m"
    if [ "${verdict%% *}" = REFUSE ]; then
        echo "   /dev/$disk  stick ${id:-??}  roll ${roll:--}: REFUSED, ${verdict#REFUSE }"
        continue
    fi
    DISKS+=("$disk"); IDS+=("${id:-??}"); ROLLS+=("${roll:--}"); WHY+=("$verdict")
done < <(lsblk -n -P -o NAME,PARTLABEL,PKNAME)
[ ${#DISKS[@]} -gt 0 ] || { echo "No exam sticks that are safe to wipe. (Plug them in, wait 5 seconds, run again.)"; exit 1; }

echo
echo "These sticks will be ERASED and become empty NTFS storage sticks (label $LABEL):"
for i in "${!DISKS[@]}"; do
    printf "   /dev/%-4s %6s  stick %-3s roll %-12s %s\n" "${DISKS[$i]}" "$(lsblk -d -n -o SIZE "/dev/${DISKS[$i]}" | tr -d ' ')" \
        "${IDS[$i]}" "${ROLLS[$i]}" "${WHY[$i]}"
done
read -r -p "Type YES to continue: " ans
[ "$ans" = "YES" ] || { echo "Stopped. Nothing was written."; exit 1; }

# ------------------------------------------------------------------ wipe and format, one by one (each takes seconds)
for i in "${!DISKS[@]}"; do
    d=/dev/${DISKS[$i]}; res=OK
    {
        for p in $(lsblk -n -l -o NAME "$d" | tail -n +2); do
            for t in $(findmnt -n -o TARGET "/dev/$p" 2>/dev/null); do umount "$t"; done
            wipefs -q -a "/dev/$p" || true
        done
        wipefs -q -a "$d"                                   # removes both GPT copies: no boot entry is left
        printf 'label: dos\ntype=7\n' | sfdisk -q "$d"      # one partition, whole stick, type NTFS
        blockdev --rereadpt "$d" 2>/dev/null || partprobe "$d" 2>/dev/null || true
        udevadm settle
        for _ in 1 2 3 4 5 6 7 8 9 10; do [ -b "${d}1" ] && break; sleep 1; done
        mkfs.ntfs -Q -q -L "$LABEL" "${d}1"
        sync
        [ "$(blkid -o value -s TYPE "${d}1")" = ntfs ]
    } > "$BUILD/wipe_${DISKS[$i]}.log" 2>&1 || res=FAILED
    gb=$(( $(lsblk -d -n -b -o SIZE "$d" | tr -d ' ') / 1000000000 ))
    echo "${IDS[$i]},${ROLLS[$i]},$d,$gb,${WHY[$i]%% *},$res,$(date '+%F %T')" >> "$LOG"
    printf "   stick %-3s roll %-12s %s: %s\n" "${IDS[$i]}" "${ROLLS[$i]}" "$d" "$res"
    [ "$res" = OK ] || echo "      see $BUILD/wipe_${DISKS[$i]}.log"
done
[ -n "${SUDO_UID:-}" ] && chown "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" "$LOG" 2>/dev/null || true

echo
echo "Take the sticks out ONE AT A TIME; the script tells you whose stick it was."
LEFT=("${!DISKS[@]}")
while [ ${#LEFT[@]} -gt 0 ]; do
    still=()
    for i in "${LEFT[@]}"; do
        if [ -b "/dev/${DISKS[$i]}" ]; then still+=("$i")
        else echo "   >>> That stick was roll ${ROLLS[$i]} (stick ${IDS[$i]})"; fi
    done
    LEFT=("${still[@]}")
    [ ${#LEFT[@]} -gt 0 ] && sleep 1
done
echo "All out. Plug in the next sticks and run the same command again."
