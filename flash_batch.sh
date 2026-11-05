#!/usr/bin/env bash
# flash_batch.sh - flash ALL the USB sticks plugged in now (for example 4 on the hub), at the same time.
#
#   sudo bash flash_batch.sh             flash every new stick; numbers continue from the list
#   sudo bash flash_batch.sh --reflash   also re-flash sticks that are already exam sticks (e.g. stick 00)
#   bash flash_batch.sh --status         show the list so far (no sudo needed)
#
# Numbers: the smallest free numbers from 01 up. Odd number = Set A, even number = Set B.
# If papers/B/ is empty, there is one set only and every stick gets Set A.
# The list of finished sticks is kept in sticks.csv next to this script. Each stick's log: flashlogs/.
# At the end it tells you which physical stick is which: take them out ONE AT A TIME.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)   # the kit folder
LIST=$HERE/sticks.csv
LOGD=${EXAM_BUILD:-/var/tmp/exam-usb-build}/flashlogs

if [ "${1:-}" = "--status" ]; then
    if [ -r "$LIST" ]; then
        column -t -s, "$LIST"
        echo
        echo "OK so far: $(grep -c ',OK,' "$LIST" || true)  (Set A: $(grep -c ',A,.*,OK,' "$LIST" || true), Set B: $(grep -c ',B,.*,OK,' "$LIST" || true))"
    else
        echo "No sticks flashed yet."
    fi
    exit 0
fi
REFLASH=0
[ "${1:-}" = "--reflash" ] && REFLASH=1

[ "$(id -u)" = 0 ] || { echo "Please run with sudo."; exit 1; }
mkdir -p "$LOGD"
[ -e "$LIST" ] || echo "id,set,device,model,size_gb,result,finished" > "$LIST"

# ------------------------------------------------------------------ find the sticks
ROOTDEV=$(lsblk -n -o PKNAME "$(findmnt -n -o SOURCE /)" 2>/dev/null | head -n 1)
DEVS=()
for d in $(lsblk -d -n -o NAME,TRAN | awk '$2 == "usb" {print $1}'); do
    [[ "$d" =~ ^sd[a-z]+$ ]] || continue
    [ "$d" != "$ROOTDEV" ] || continue
    bytes=$(lsblk -d -n -b -o SIZE "/dev/$d" | tr -d ' ')
    if [ "$bytes" -lt 3000000000 ] || [ "$bytes" -gt 280000000000 ]; then
        echo "skipping /dev/$d: $((bytes / 1000000000)) GB (not 4-256 GB)"; continue
    fi
    if [ "$REFLASH" = 0 ] && lsblk -n -o PARTLABEL "/dev/$d" | grep -qx EXAMWORK; then
        echo "skipping /dev/$d: it is already an exam stick (use --reflash to redo it)"; continue
    fi
    DEVS+=("$d")
done
[ ${#DEVS[@]} -gt 0 ] || { echo "No new USB sticks found. Plug them in and run again."; exit 1; }

# ------------------------------------------------------------------ give each one a number
declare -A USED=()
while IFS=, read -r id _ _ _ _ res _; do
    [ "$res" = "OK" ] && USED[$((10#$id))]=1
done < <(tail -n +2 "$LIST")
ONESET=0
[ -n "$(find "$HERE/papers/B" -maxdepth 1 -type f ! -name '.*' 2>/dev/null)" ] || ONESET=1
[ -n "$(find "$HERE/papers/A" -maxdepth 1 -type f ! -name '.*' 2>/dev/null)" ] || { echo "papers/A/ is empty: put the exam paper there first."; exit 1; }
IDS=(); SETS=()
n=1
for d in "${DEVS[@]}"; do
    while [ -n "${USED[$n]:-}" ]; do n=$((n + 1)); done
    USED[$n]=1
    IDS+=("$(printf '%02d' $n)")
    if [ $((n % 2)) = 1 ] || [ "$ONESET" = 1 ]; then SETS+=(A); else SETS+=(B); fi
done

echo
echo "These sticks will be ERASED and flashed:"
for i in "${!DEVS[@]}"; do
    d=${DEVS[$i]}
    printf "   /dev/%-4s %6s  %-24s ->  stick %s  Set %s\n" "$d" "$(lsblk -d -n -o SIZE "/dev/$d" | tr -d ' ')" \
        "$(lsblk -d -n -o VENDOR,MODEL "/dev/$d" | tr -s ' ' | cut -c1-24)" "${IDS[$i]}" "${SETS[$i]}"
done
read -r -p "Type YES to continue: " ans
[ "$ans" = "YES" ] || { echo "Stopped. Nothing was written."; exit 1; }

# ------------------------------------------------------------------ flash them all at once
START=$(date +%s)
PIDS=()
for i in "${!DEVS[@]}"; do
    FLASH_YES=1 bash "$HERE/flash.sh" --set "${SETS[$i]}" "${IDS[$i]}" "/dev/${DEVS[$i]}" \
        > "$LOGD/stick_${IDS[$i]}.log" 2>&1 &
    PIDS+=($!)
done
echo "Flashing ${#DEVS[@]} sticks at the same time (this takes about 5-8 minutes; do not unplug anything) ..."
FAILED=0
for i in "${!DEVS[@]}"; do
    d=${DEVS[$i]}
    if wait "${PIDS[$i]}"; then res=OK; else res=FAILED; FAILED=$((FAILED + 1)); fi
    model=$(lsblk -d -n -o VENDOR,MODEL "/dev/$d" 2>/dev/null | tr -s ' ' | tr -d ',' || echo '?')
    gb=$(( $(lsblk -d -n -b -o SIZE "/dev/$d" 2>/dev/null | tr -d ' ' || echo 0) / 1000000000 ))
    echo "${IDS[$i]},${SETS[$i]},/dev/$d,$model,$gb,$res,$(date '+%F %T')" >> "$LIST"
    printf "   stick %s (Set %s, /dev/%s): %s\n" "${IDS[$i]}" "${SETS[$i]}" "$d" "$res"
    [ "$res" = OK ] || echo "      see $LOGD/stick_${IDS[$i]}.log :  $(tail -n 1 "$LOGD/stick_${IDS[$i]}.log")"
done
chown --reference="$HERE" "$LIST" 2>/dev/null || true
echo "Time: $(( ($(date +%s) - START) / 60 )) min $(( ($(date +%s) - START) % 60 )) s.   OK: $(( ${#DEVS[@]} - FAILED ))  FAILED: $FAILED"
sync

# ------------------------------------------------------------------ which stick is which
echo
echo "Now take the sticks out ONE AT A TIME. After each one, write its number on its sticker."
LEFT=("${!DEVS[@]}")
while [ ${#LEFT[@]} -gt 0 ]; do
    still=()
    for i in "${LEFT[@]}"; do
        if [ -b "/dev/${DEVS[$i]}" ]; then
            still+=("$i")
        else
            if grep -q "^${IDS[$i]},${SETS[$i]},/dev/${DEVS[$i]},.*,OK," "$LIST"; then
                echo "   >>> That stick is   ${IDS[$i]}-${SETS[$i]}   (write \"${IDS[$i]} ${SETS[$i]}\" on it)"
            else
                echo "   >>> That stick FAILED: put it aside (mark it X). Its number ${IDS[$i]} will be reused."
            fi
        fi
    done
    LEFT=("${still[@]}")
    [ ${#LEFT[@]} -gt 0 ] && sleep 1
done
echo "All out. Plug in the next sticks and run the same command again."
