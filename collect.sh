#!/usr/bin/env bash
# collect.sh - copy the students' exam folders off the exam USB sticks. NOTHING on a stick is changed.
#
#   sudo bash collect.sh                     collect every exam stick plugged in now (up to 4 on the hub)
#   bash collect.sh --zip ROLL FILE.zip      add an emailed zip for a student whose stick did not work
#   bash collect.sh --status                 show what has been collected so far
#
# For each stick: the work partition (EXAMWORK) is mounted READ-ONLY without replaying the journal
# (ro,noload), so even a stick pulled out without a shutdown is not written to. Then:
#   collected/<roll>_stick<ID>/exam.tar      exact archive of the whole exam folder (the official copy)
#   collected/<roll>_stick<ID>/exam/         the same files, unpacked, to look at
#   collected/<roll>_stick<ID>/SHA256SUMS    hash of every file, taken from the stick itself
#   collected/index.csv                      one row per stick or zip
# The roll number comes from STUDENT.txt (line 2) and the stick number from ID.txt.
# Nothing a student wrote is ever run.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)   # the kit folder
OUT=$HERE/collected
INDEX=$OUT/index.csv
MNTBASE=${EXAM_BUILD:-/var/tmp/exam-usb-build}/collect_mnt

init_out() {
    mkdir -p "$OUT"
    [ -e "$INDEX" ] || echo "stick,stick_set,roll,name,student_set,files,folder,status,warnings,collected_at" > "$INDEX"
}

csvsafe() { tr -d ',"\r\n' | tr -cd '[:print:]' | cut -c1-60; }

# safe roll for a folder name: letters, digits and '-' only
clean_roll() { tr -d '\r' | tr a-z A-Z | tr -c 'A-Za-z0-9-' '-' | sed 's/^-*//; s/-*$//; s/--*/-/g' | cut -c1-30; }

new_folder() {   # $1 = base name -> prints a folder path that does not exist yet
    local d="$OUT/$1" n=2
    while [ -e "$d" ]; do d="$OUT/${1}_again$n"; n=$((n + 1)); done
    echo "$d"
}

# collect_one SRC_DIR DEVICE_LABEL : SRC_DIR is the root of a (read-only) work partition
collect_one() {
    local src=$1 dev=$2 id roll name sset stuset warn="" status=OK dest files
    id=$(head -c 16 "$src/ID.txt" 2>/dev/null | tr -cd '0-9' || true)
    [ -n "$id" ] || { id=XX; warn="$warn no-ID.txt;"; }
    if [ "$id" != XX ]; then
        if [ $((10#$id % 2)) = 1 ]; then sset=A; else sset=B; fi
    else sset=?; fi
    if [ -r "$src/STUDENT.txt" ]; then
        name=$(sed -n 1p "$src/STUDENT.txt" | csvsafe)
        roll=$(sed -n 2p "$src/STUDENT.txt" | clean_roll)
        stuset=$(grep -io 'set *[ab]' "$src/STUDENT.txt" | head -n 1 | tr -d ' ' | tail -c 2 | tr a-z A-Z || true)
    else
        name=""; roll=""; stuset=""; warn="$warn no-STUDENT.txt;"
    fi
    [ -n "$roll" ] || { roll=NOROLL; warn="$warn no-roll;"; }
    [ -z "$stuset" ] || [ "$sset" = "?" ] || [ "$stuset" = "$sset" ] || warn="$warn set-mismatch(stick=$sset file=$stuset);"
    if [ "$roll" != NOROLL ] && grep -q "^[^,]*,[^,]*,$roll," "$INDEX"; then warn="$warn roll-already-collected;"; fi

    dest=$(new_folder "${roll}_stick${id}")
    mkdir -p "$dest"
    # 1. hashes, read from the stick itself
    ( cd "$src" && find . -path ./lost+found -prune -o -type f -print0 | sort -z | xargs -0 -r sha256sum ) > "$dest/SHA256SUMS"
    files=$(wc -l < "$dest/SHA256SUMS")
    # 2. the exact archive (keeps names, times and permissions whatever the disk below supports)
    tar -C "$src" --exclude=./lost+found -cf "$dest/exam.tar" .
    # 3. an unpacked copy to look at, checked against the hashes
    mkdir "$dest/exam"
    tar -C "$dest/exam" --no-same-owner --no-same-permissions -xf "$dest/exam.tar" 2>"$dest/unpack_errors.txt" || warn="$warn unpack-problem;"
    [ -s "$dest/unpack_errors.txt" ] || rm -f "$dest/unpack_errors.txt"
    if ! ( cd "$dest/exam" && sha256sum --quiet -c ../SHA256SUMS ) >/dev/null 2>&1; then
        warn="$warn copy-check-failed;"; status=CHECK
    fi
    sha256sum "$dest/exam.tar" | sed "s|  .*/|  |" > "$dest/exam.tar.sha256"
    { echo "device: $dev"; echo "stick: $id (set $sset)"; echo "collected: $(date '+%F %T')"; } > "$dest/INFO.txt"
    [ -z "$warn" ] || [ "$status" != OK ] || status=WARN
    echo "$id,$sset,$roll,$name,$stuset,$files,$(basename "$dest"),$status,${warn# },$(date '+%F %T')" >> "$INDEX"
    printf "   stick %s  roll %-14s %3d files  %s %s\n" "$id" "$roll" "$files" "$status" "$warn"
    LAST_ID=$id; LAST_ROLL=$roll
}

fix_owner() {   # give the collected files to the user who ran sudo (ignored on disks without owners)
    [ -n "${SUDO_UID:-}" ] && chown -R "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" "$OUT" 2>/dev/null || true
}

# ------------------------------------------------------------------ --status
if [ "${1:-}" = "--status" ]; then
    [ -r "$INDEX" ] || { echo "Nothing collected yet."; exit 0; }
    column -t -s, "$INDEX"
    echo
    echo "rows: $(($(wc -l < "$INDEX") - 1))   OK: $(grep -c ',OK,' "$INDEX" || true)   WARN: $(grep -c ',WARN,' "$INDEX" || true)   CHECK: $(grep -c ',CHECK,' "$INDEX" || true)   zips: $(grep -c ',ZIP,' "$INDEX" || true)"
    exit 0
fi

# ------------------------------------------------------------------ --zip ROLL FILE.zip
if [ "${1:-}" = "--zip" ]; then
    [ $# -eq 3 ] || { echo "usage: bash collect.sh --zip ROLL FILE.zip"; exit 1; }
    roll=$(printf '%s' "$2" | clean_roll); zip=$3
    [ -n "$roll" ] || { echo "bad roll number"; exit 1; }
    [ -f "$zip" ] || { echo "no such file: $zip"; exit 1; }
    init_out
    dest=$(new_folder "emailed/$roll"); mkdir -p "$dest"
    cp --preserve=timestamps "$zip" "$dest/original.zip"
    sha256sum "$dest/original.zip" | sed "s|  .*/|  |" > "$dest/original.zip.sha256"
    mkdir "$dest/exam"
    # Python's zipfile refuses absolute paths and '..', so nothing lands outside exam/
    warn=""
    python3 -I -m zipfile -e "$dest/original.zip" "$dest/exam" 2>"$dest/unpack_errors.txt" || warn="unpack-problem;"
    [ -s "$dest/unpack_errors.txt" ] || rm -f "$dest/unpack_errors.txt"
    files=$(find "$dest/exam" -type f | wc -l)
    { echo "emailed zip: $(basename "$zip")"; echo "added: $(date '+%F %T')"; echo "email date/time: (write it here)"; } > "$dest/INFO.txt"
    echo "emailed,-,$roll,,,$files,${dest#"$OUT"/},ZIP,$warn,$(date '+%F %T')" >> "$INDEX"
    echo "Added the zip for $roll: $files files in ${dest#"$OUT"/}/exam  ${warn}"
    echo "Write the email's date and time in ${dest#"$OUT"/}/INFO.txt"
    exit 0
fi

# ------------------------------------------------------------------ --test-dir DIR (for testing this script without a stick)
if [ "${1:-}" = "--test-dir" ]; then
    [ -d "${2:-}" ] || { echo "usage: bash collect.sh --test-dir DIR"; exit 1; }
    OUT=${COLLECT_OUT:?set COLLECT_OUT to a scratch folder for tests}; INDEX=$OUT/index.csv
    init_out; collect_one "$2" test; exit 0
fi

# ------------------------------------------------------------------ the real thing: sticks
[ "$(id -u)" = 0 ] || { echo "Please run with sudo."; exit 1; }
init_out
mkdir -p "$MNTBASE"
ROOTDEV=$(lsblk -n -o PKNAME "$(findmnt -n -o SOURCE /)" 2>/dev/null | head -n 1)
PARTS=(); DISKS=()
while read -r line; do
    [[ "$line" =~ NAME=\"([^\"]*)\"\ PARTLABEL=\"([^\"]*)\"\ PKNAME=\"([^\"]*)\" ]] || continue
    name=${BASH_REMATCH[1]}; pl=${BASH_REMATCH[2]}; pk=${BASH_REMATCH[3]}
    [ "$pl" = EXAMWORK ] && [ -n "$pk" ] || continue
    [[ "$name" =~ ^sd[a-z]+[0-9]+$ ]] || continue
    [ "$pk" != "$ROOTDEV" ] || continue
    [ "$(lsblk -d -n -o TRAN "/dev/$pk" | tr -d ' ')" = usb ] || continue
    PARTS+=("$name"); DISKS+=("$pk")
done < <(lsblk -n -P -o NAME,PARTLABEL,PKNAME)
[ ${#PARTS[@]} -gt 0 ] || { echo "No exam sticks found. Plug them in (wait 5 seconds) and run again."; exit 1; }

echo "Found ${#PARTS[@]} exam stick(s). Copying (read-only, the sticks are not changed) ..."
IDS=(); ROLLS=()
for i in "${!PARTS[@]}"; do
    p=/dev/${PARTS[$i]}; m=$MNTBASE/${PARTS[$i]}
    # if the desktop mounted it by itself, unmount it first (we mount it read-only ourselves)
    for t in $(findmnt -n -o TARGET "$p" 2>/dev/null); do umount "$t" || true; done
    mkdir -p "$m"
    if ! mount -t ext4 -o ro,noload,nosuid,nodev,noexec "$p" "$m" 2>/tmp/collect_mount_err.$$; then
        echo "   $p: CANNOT MOUNT ($(head -c 120 /tmp/collect_mount_err.$$)). Put this stick aside; do not repair it."
        echo "?,?,?,,,0,-,FAILED,cannot-mount $p,$(date '+%F %T')" >> "$INDEX"
        IDS+=("?"); ROLLS+=("?"); rm -f /tmp/collect_mount_err.$$; rmdir "$m" 2>/dev/null || true; continue
    fi
    rm -f /tmp/collect_mount_err.$$
    LAST_ID=?; LAST_ROLL=?
    collect_one "$m" "$p" || echo "   $p: copy FAILED, see the messages above"
    IDS+=("$LAST_ID"); ROLLS+=("$LAST_ROLL")
    umount "$m"; rmdir "$m"
done
fix_owner
sync
echo "All copied. Totals so far: bash $(basename "$0") --status"

echo
echo "Now take the sticks out ONE AT A TIME and compare with the roll number on each sticker."
LEFT=("${!DISKS[@]}")
while [ ${#LEFT[@]} -gt 0 ]; do
    still=()
    for i in "${LEFT[@]}"; do
        if [ -b "/dev/${DISKS[$i]}" ]; then still+=("$i")
        else echo "   >>> That stick should say roll ${ROLLS[$i]}   (stick ${IDS[$i]})"; fi
    done
    LEFT=("${still[@]}")
    [ ${#LEFT[@]} -gt 0 ] && sleep 1
done
echo "All out. Plug in the next sticks and run the same command again."
