#!/usr/bin/env bash
# build_image.sh - builds the lab-exam USB image: Ubuntu 24.04, UEFI, works with Secure Boot ON.
# Run:   sudo bash build_image.sh        (from the kit folder; see README.md)
# Re-running is safe: finished stages are skipped (marker files in the build folder).
# Output: $BUILD/out/exam.img (+ .sha256). Log: $BUILD/build.log   (BUILD is set below)
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)   # the kit folder
# ---- settings you may change
EXAM_TITLE="OS Lab Exam"        # shown in the boot menu
TIMEZONE=Asia/Karachi
# Build folder: must be on a Linux file system (ext4/btrfs/xfs), NOT NTFS/FAT/exFAT, about 6 GB free.
B=${EXAM_BUILD:-/var/tmp/exam-usb-build}
# ----
R=$B/rootfs
ST=$B/stage
OUT=$B/out
MIRROR=http://archive.ubuntu.com/ubuntu
SUITE=noble

[ "$(id -u)" = 0 ] || { echo "Please run with sudo."; exit 1; }
mkdir -p "$B" "$OUT"
exec > >(tee -a "$B/build.log") 2>&1
echo "=== build started $(date)"

mounts_on() {
  mountpoint -q "$R/dev"     || mount --bind /dev "$R/dev"
  mountpoint -q "$R/dev/pts" || mount --bind /dev/pts "$R/dev/pts"
  mountpoint -q "$R/proc"    || mount -t proc proc "$R/proc"
  mountpoint -q "$R/sys"     || mount -t sysfs sys "$R/sys"
  mountpoint -q "$R/run"     || mount -t tmpfs tmpfs "$R/run"
}
mounts_off() {
  for m in run sys proc dev/pts dev; do
    if mountpoint -q "$R/$m"; then umount -l "$R/$m"; fi
  done
}
trap mounts_off EXIT
inchroot() { chroot "$R" /usr/bin/env -i HOME=/root PATH=/usr/sbin:/usr/bin:/sbin:/bin \
  DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 /bin/bash -euo pipefail -c "$1"; }

# ---------------------------------------------------------------- 1. base system
if [ ! -e "$B/.stage1" ]; then
  if [ -e "$R" ]; then
    echo "A half-finished $R exists. Remove it, then run again:"
    echo "   sudo rm -rf $R"
    exit 1
  fi
  debootstrap --arch=amd64 --variant=minbase --components=main,restricted,universe,multiverse \
    --keyring=/usr/share/keyrings/ubuntu-archive-keyring.gpg "$SUITE" "$R" "$MIRROR"
  touch "$B/.stage1"
fi

# ---------------------------------------------------------------- 2. packages
if [ ! -e "$B/.stage2" ]; then
  cat > "$R/etc/apt/sources.list" <<EOF
deb $MIRROR $SUITE main restricted universe multiverse
deb $MIRROR $SUITE-updates main restricted universe multiverse
deb http://security.ubuntu.com/ubuntu $SUITE-security main restricted universe multiverse
EOF
  printf '#!/bin/sh\nexit 101\n' > "$R/usr/sbin/policy-rc.d"; chmod 755 "$R/usr/sbin/policy-rc.d"
  cp /etc/resolv.conf "$R/etc/resolv.conf"
  echo "exam" > "$R/etc/hostname"
  mounts_on
  inchroot '
    apt-get update
    apt-get -y --no-install-recommends install \
      systemd-sysv libpam-systemd udev dbus dbus-x11 kmod locales tzdata \
      linux-generic-hwe-24.04 linux-firmware intel-microcode amd64-microcode \
      casper initramfs-tools busybox-initramfs \
      shim-signed grub-efi-amd64-signed grub-common \
      xserver-xorg-core xserver-xorg-input-libinput xserver-xorg-video-amdgpu \
      xserver-xorg-video-fbdev xserver-xorg-video-vesa libgl1-mesa-dri xkb-data x11-xserver-utils \
      lightdm lightdm-gtk-greeter \
      xfce4-session xfwm4 xfce4-panel xfdesktop4 xfce4-settings xfconf xfce4-terminal \
      adwaita-icon-theme elementary-xfce-icon-theme fonts-dejavu-core \
      geany build-essential gdb valgrind make man-db manpages manpages-dev \
      manpages-posix manpages-posix-dev less nano vim atril nftables
    locale-gen en_US.UTF-8
    update-locale LANG=en_US.UTF-8
  '
  mounts_off
  touch "$B/.stage2"
fi

# ---------------------------------------------------------------- 2b. added after the first build
if [ ! -e "$B/.stage2b" ]; then
  printf '#!/bin/sh\nexit 101\n' > "$R/usr/sbin/policy-rc.d"; chmod 755 "$R/usr/sbin/policy-rc.d"
  cp /etc/resolv.conf "$R/etc/resolv.conf"
  mounts_on
  inchroot 'apt-get update && apt-get -y --no-install-recommends install polkitd'   # lets the student shut down
  mounts_off
  touch "$B/.stage2b"
fi

# ---------------------------------------------------------------- 3. exam configuration (always redone)
mounts_on
KVER=$(ls "$R/lib/modules" | sort -V | tail -n 1)
[ -n "$KVER" ] || { echo "no kernel found"; exit 1; }
echo "kernel: $KVER"

# the user (password random and never told; autologin)
inchroot '
  id student >/dev/null 2>&1 || useradd -m -u 1000 -s /bin/bash -c "Exam" student
  echo "student:$(head -c 24 /dev/urandom | base64)" | chpasswd
  getent group autologin >/dev/null || groupadd -r autologin
  usermod -aG autologin student
  passwd -l root
  ln -sf /usr/share/zoneinfo/'"$TIMEZONE"' /etc/localtime
  echo '"$TIMEZONE"' > /etc/timezone
'
# Windows laptops keep the hardware clock in local time
printf '0.0 0 0.0\n0\nLOCAL\n' > "$R/etc/adjtime"

# casper must not create its own live user (it would get sudo) or its own autologin
# (keep BUILD_SYSTEM: casper's modprobe calls break without it)
cat > "$R/etc/casper.conf" <<'EOF2'
export USERNAME="student"
export USERFULLNAME="Exam"
export HOST="exam"
export BUILD_SYSTEM="Ubuntu"
export FLAVOUR="Ubuntu"
EOF2
for f in "$R"/usr/share/initramfs-tools/scripts/casper-bottom/*adduser* \
         "$R"/usr/share/initramfs-tools/scripts/casper-bottom/*autologin*; do
  [ -e "$f" ] && { echo "removing casper script: $(basename "$f")"; rm -f "$f"; }
done

# login screen: straight into the exam desktop
mkdir -p "$R/etc/lightdm/lightdm.conf.d"
cat > "$R/etc/lightdm/lightdm.conf.d/50-exam.conf" <<'EOF'
[Seat:*]
autologin-user=student
autologin-user-timeout=0
user-session=xfce
greeter-hide-users=true
allow-guest=false
EOF

# no text consoles, no VT switching, no Ctrl+Alt+Backspace, no SysRq, no suspend
inchroot '
  systemctl mask getty@.service autovt@.service serial-getty@.service ctrl-alt-del.target \
    sleep.target suspend.target hibernate.target hybrid-sleep.target \
    systemd-networkd.service systemd-resolved.service systemd-timesyncd.service 2>/dev/null || true
  systemctl enable nftables.service lightdm.service
'
mkdir -p "$R/etc/systemd/logind.conf.d" "$R/etc/X11/xorg.conf.d" "$R/etc/sysctl.d"
cat > "$R/etc/systemd/logind.conf.d/50-exam.conf" <<'EOF'
[Login]
NAutoVTs=0
ReserveVT=0
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleSuspendKey=ignore
HandleHibernateKey=ignore
EOF
cat > "$R/etc/X11/xorg.conf.d/10-exam.conf" <<'EOF'
Section "ServerFlags"
    Option "DontVTSwitch" "true"
    Option "DontZap"      "true"
EndSection
EOF
echo 'kernel.sysrq = 0' > "$R/etc/sysctl.d/50-exam.conf"

# no network at all: delete the network, Wi-Fi and Bluetooth drivers, plus a drop-everything firewall
for d in drivers/net net/wireless net/mac80211 net/bluetooth drivers/bluetooth; do
  if [ -d "$R/lib/modules/$KVER/kernel/$d" ]; then rm -rf "$R/lib/modules/$KVER/kernel/$d"; fi
done
inchroot "depmod -a $KVER"
cat > "$R/etc/nftables.conf" <<'EOF'
#!/usr/sbin/nft -f
flush ruleset
table inet exam {
  chain input  { type filter hook input  priority 0; policy drop; iif lo accept; }
  chain output { type filter hook output priority 0; policy drop; oif lo accept; }
  chain fwd    { type filter hook forward priority 0; policy drop; }
}
EOF

# no mounting: polkit says no to the student (except power off / reboot); setuid helpers stripped
mkdir -p "$R/etc/polkit-1/rules.d"
cat > "$R/etc/polkit-1/rules.d/00-exam.rules" <<'EOF'
polkit.addRule(function (action, subject) {
  if (subject.user != "student") return polkit.Result.NOT_HANDLED;
  if (action.id == "org.freedesktop.login1.power-off" ||
      action.id == "org.freedesktop.login1.power-off-multiple-sessions" ||
      action.id == "org.freedesktop.login1.reboot" ||
      action.id == "org.freedesktop.login1.reboot-multiple-sessions") return polkit.Result.YES;
  return polkit.Result.NO;
});
EOF
inchroot '
  find / -xdev -type f -perm /6000 ! -name dbus-daemon-launch-helper ! -name unix_chkpwd \
    -print -exec chmod ug-s {} +
'

# the work folder = the stick's EXAMWORK partition (made per stick by flash.sh)
mkdir -p "$R/home/student/exam"
cat > "$R/etc/fstab" <<'EOF'
PARTLABEL=EXAMWORK /home/student/exam ext4 rw,nosuid,nodev,noatime,commit=5,nofail,x-systemd.device-timeout=20s 0 0
EOF

# casper rewrites /etc/fstab at boot, so add the work partition AFTER it (a casper-bottom step)
cat > "$R/usr/share/initramfs-tools/scripts/casper-bottom/99exam_fstab" <<'EOF2'
#!/bin/sh
PREREQ=""
prereqs() { echo "$PREREQ"; }
case "$1" in prereqs) prereqs; exit 0 ;; esac
echo "PARTLABEL=EXAMWORK /home/student/exam ext4 rw,nosuid,nodev,noatime,commit=5,nofail,x-systemd.device-timeout=20s 0 0" >> "${rootmnt:-/root}/etc/fstab"
EOF2
chmod 755 "$R/usr/share/initramfs-tools/scripts/casper-bottom/99exam_fstab"
# the desktop starts only after the work partition is mounted (or has failed)
mkdir -p "$R/etc/systemd/system/lightdm.service.d"
cat > "$R/etc/systemd/system/lightdm.service.d/50-exam.conf" <<'EOF2'
[Unit]
After=home-student-exam.mount local-fs.target
EOF2

# Geany: auto-indent, 4 spaces, the course flags, autosave every 20 s
G="$R/home/student/.config/geany"
mkdir -p "$G/filedefs" "$G/plugins/saveactions"
cat > "$G/geany.conf" <<'EOF'
[geany]
indent_type=0
indent_width=4
indent_hard_tab_width=8
indent_mode=3
detect_indent=false
detect_indent_width=false
show_linenumber_margin=true
pref_main_load_session=true
default_open_path=/home/student/exam
pref_main_confirm_exit=false

[plugins]
load_plugins=true
active_plugins=/usr/lib/x86_64-linux-gnu/geany/saveactions.so;

[tools]
terminal_cmd=xfce4-terminal -e "/bin/sh %c"
EOF
cat > "$G/filedefs/filetypes.c" <<'EOF'
[build-menu]
FT_00_LB=_Compile
FT_00_CM=gcc -std=c11 -Wall -Wextra -Werror -g -O0 -c "%f"
FT_00_WD=
FT_01_LB=_Build
FT_01_CM=gcc -std=c11 -Wall -Wextra -Werror -g -O0 -o "%e" "%f" -pthread
FT_01_WD=
EX_00_LB=_Execute
EX_00_CM="./%e"
EX_00_WD=
EOF
cat > "$G/plugins/saveactions/saveactions.conf" <<'EOF'
[saveactions]
enable_autosave=true
enable_instantsave=false
enable_backupcopy=false

[autosave]
print_messages=false
save_all=true
interval=20
EOF

# shell prompt shows the stick ID; terminal starts in ~/exam
cat >> "$R/home/student/.bashrc" <<'EOF'

# exam
EXAM_ID=$(cat "$HOME/exam/ID.txt" 2>/dev/null || echo NO-ID)
PS1="[$EXAM_ID] \w\$ "
cd "$HOME/exam" 2>/dev/null || true
EOF

# desktop start: no screen blanking; open Geany and a terminal
cat > "$R/usr/local/bin/exam-start" <<'EOF'
#!/bin/sh
xset s off; xset s noblank; xset -dpms
geany &
xfce4-terminal --working-directory="$HOME/exam" &
EOF
chmod 755 "$R/usr/local/bin/exam-start"
mkdir -p "$R/etc/xdg/autostart"
cat > "$R/etc/xdg/autostart/exam-start.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Exam start
Exec=/usr/local/bin/exam-start
EOF
# use the default panel without the first-login question
if [ -e "$R/etc/xdg/xfce4/panel/default.xml" ]; then
  mkdir -p "$R/etc/xdg/xfce4/xfconf/xfce-perchannel-xml"
  cp "$R/etc/xdg/xfce4/panel/default.xml" "$R/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml"
  # only the top panel: drop the bottom dock (it has a web-browser and file-manager launcher)
  sed -i '0,/<value type="int" value="2"\/>/{/<value type="int" value="2"\/>/d}' \
    "$R/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml"
fi
inchroot 'chown -R student:student /home/student'

# initrd with casper
inchroot "update-initramfs -c -k $KVER 2>/dev/null || update-initramfs -u -k $KVER"

# GRUB password (TA only), made once
PWF="$HERE/SECRET_grub_password.txt"
if [ ! -s "$PWF" ]; then
  head -c 9 /dev/urandom | base64 | tr -d '/+=' > "$PWF"
  chown --reference="$HERE" "$PWF" 2>/dev/null || true
fi
PW=$(cat "$PWF")
HASH=$(printf '%s\n%s\n' "$PW" "$PW" | chroot "$R" grub-mkpasswd-pbkdf2 | awk '/grub.pbkdf2/{print $NF}')

inchroot 'apt-get clean'
rm -f "$R/usr/sbin/policy-rc.d"
: > "$R/etc/resolv.conf"
mounts_off

# ---------------------------------------------------------------- 4. the stick image
mkdir -p "$ST/casper" "$ST/EFI/BOOT" "$ST/EFI/ubuntu" "$ST/boot/grub" "$ST/.disk"
cp "$R/boot/vmlinuz-$KVER"    "$ST/casper/vmlinuz"
cp "$R/boot/initrd.img-$KVER" "$ST/casper/initrd"
SHIM=$(ls "$R"/usr/lib/shim/shimx64.efi.signed.latest 2>/dev/null || ls "$R"/usr/lib/shim/shimx64.efi.signed)
cp "$SHIM"                                              "$ST/EFI/BOOT/BOOTX64.EFI"
cp "$R/usr/lib/shim/mmx64.efi"                          "$ST/EFI/BOOT/mmx64.efi"
cp "$R/usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed" "$ST/EFI/BOOT/grubx64.efi"
echo "$EXAM_TITLE $(date +%F)" > "$ST/.disk/info"
echo "exam stick" > "$ST/EXAM-USB.marker"
P="boot=casper live-media=/dev/disk/by-label/EXAMSYS ignore_uuid noswap noprompt fsck.mode=skip quiet"
cat > "$ST/EFI/BOOT/grub.cfg" <<EOF
set timeout=3
set default=0
set superusers="ta"
password_pbkdf2 ta $HASH
search --no-floppy --set=root --file /EXAM-USB.marker
menuentry "$EXAM_TITLE" --unrestricted {
    linux /casper/vmlinuz $P
    initrd /casper/initrd
}
menuentry "$EXAM_TITLE (safe graphics)" --unrestricted {
    linux /casper/vmlinuz $P nomodeset
    initrd /casper/initrd
}
EOF
cp "$ST/EFI/BOOT/grub.cfg" "$ST/EFI/ubuntu/grub.cfg"
cp "$ST/EFI/BOOT/grub.cfg" "$ST/boot/grub/grub.cfg"

mksquashfs "$R" "$ST/casper/filesystem.squashfs" -noappend -comp zstd -Xcompression-level 15 \
  -wildcards -e 'proc/*' 'sys/*' 'run/*' 'tmp/*' 'var/tmp/*' 'var/cache/apt/archives/*.deb'
SQ=$(stat -c %s "$ST/casper/filesystem.squashfs")
[ "$SQ" -lt 4000000000 ] || { echo "squashfs too big for FAT32: $SQ"; exit 1; }

MB=$(( $(du -sm "$ST" | cut -f1) + 150 ))
rm -f "$B/esp.img" "$OUT/exam.img"
truncate -s "${MB}M" "$B/esp.img"
mkfs.vfat -F 32 -n EXAMSYS "$B/esp.img"
mcopy -s -i "$B/esp.img" "$ST/casper" "$ST/EFI" "$ST/boot" "$ST/.disk" "$ST/EXAM-USB.marker" ::/
truncate -s "$(( MB + 2 ))M" "$OUT/exam.img"
printf 'label: gpt\nstart=2048, size=%s, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="EXAMSYS"\n' \
  "$(( MB * 2048 ))" | sfdisk "$OUT/exam.img"
dd if="$B/esp.img" of="$OUT/exam.img" bs=1M seek=1 conv=notrunc status=none
( cd "$OUT" && sha256sum exam.img > exam.img.sha256 )
chmod 644 "$OUT/exam.img" "$OUT/exam.img.sha256"
echo "=== DONE $(date): $OUT/exam.img ($(du -h "$OUT/exam.img" | cut -f1)); kernel $KVER"
