# boot-and-sweat

An exam USB kit: scripts that turn ordinary USB sticks into **locked-down lab-exam sticks**. A student boots their own
laptop (or a lab PC) from the stick and gets a small Ubuntu 24.04 desktop with:

- Geany (auto-indent, autosave every 20 s; Build uses `gcc -std=c11 -Wall -Wextra -Werror -g -O0`),
  a terminal, gcc, make, gdb, valgrind, man pages (including POSIX), a PDF viewer;
- a work folder `~/exam` that lives on the stick itself, so the work is kept even if the laptop crashes;
- the exam paper (optional) in `~/exam/paper/`, read-only.

What the student **cannot** do: use any network (Wi-Fi, Ethernet and Bluetooth drivers are deleted and a
firewall drops everything), use sudo or su, mount other disks (the laptop's own disk or another USB),
switch to a text console, or change the boot options (the GRUB menu is password protected).
Nothing is installed on the laptop and its disk is never touched.

After the exam you collect every stick's work with one script, and then wipe the sticks back into
normal USB drives with another.

## Requirements

- **For building and flashing:** a Linux machine (x86-64) with sudo and internet, and about 6 GB free
  on a Linux file system (ext4, btrfs, xfs). The build folder must **not** be on NTFS, FAT or exFAT.
  Install the tools:
  - Ubuntu/Debian: `sudo apt install debootstrap squashfs-tools dosfstools mtools ntfs-3g`
  - Arch: `sudo pacman -S debootstrap ubuntu-keyring squashfs-tools dosfstools mtools ntfsprogs`
- **Sticks:** 4 GB to 256 GB. A 4 GB stick is enough (the system takes about 1.5 GB). Old, slow
  USB 2 sticks work but boot slowly. Keep a few spares.
- **Student machines:** x86-64 laptops or PCs with UEFI. Secure Boot can stay ON.
  Apple Silicon Macs (M1/M2/...) and other ARM laptops cannot boot it: put those students on lab PCs.
- A **USB hub** (4 ports) makes flashing much faster: 4 sticks at a time.

## Files

| File | What it does |
|---|---|
| `build_image.sh` | Builds the exam system once, as one image file (about 45 min the first time, a few minutes after that) |
| `flash.sh` | Writes the image to ONE stick and makes its work partition |
| `flash_batch.sh` | Flashes every stick plugged in at the same time, numbers them, and tells you which is which |
| `collect.sh` | After the exam: copies each stick's `~/exam` folder into `collected/`, read-only (the stick is not changed) |
| `wipe_to_ntfs.sh` | Turns exam sticks back into normal NTFS USB drives, only once their work has been collected |
| `papers/A/`, `papers/B/` | Put your exam paper(s) here before flashing (see step 3) |

Files the scripts create in this folder (all are in `.gitignore`, **never share them**):
`SECRET_grub_password.txt`, `sticks.csv`, `collected/`, `wiped.csv`.

## Step by step

### 1. Settings (optional)

At the top of `build_image.sh`: `EXAM_TITLE` (the boot-menu name) and `TIMEZONE`.
The build folder is `/var/tmp/exam-usb-build`. To use another one, set `EXAM_BUILD` for **every**
script, for example `sudo EXAM_BUILD=/home/me/exambuild bash build_image.sh`.

### 2. Build the image

```
sudo bash build_image.sh
```

The first run downloads Ubuntu packages and takes about 45 minutes. The result is
`/var/tmp/exam-usb-build/out/exam.img` (about 1.5 GB). If it stops halfway, run it again: finished
stages are skipped. The log is `/var/tmp/exam-usb-build/build.log`.

The first build also makes `SECRET_grub_password.txt`: the password of the boot menu (user `ta`).
Students never need it. Keep it to yourself.

### 3. Test ONE stick first (no paper on it)

```
bash flash.sh --list                     # find the stick, for example /dev/sdb
sudo bash flash.sh 00 /dev/sdb           # stick number 00, test stick
```

**Check the device name carefully: everything on that stick is erased.** The script refuses anything that
is not a USB disk of 4-256 GB and asks you to type YES.

Boot a few laptops from it (the boot-menu key is usually F12, F9, F11 or Esc; on some laptops you must
pick the USB in the BIOS boot list). Check that:

- the desktop opens with Geany and a terminal; the prompt shows `[00]`;
- a small C program builds and runs;
- there is no Wi-Fi; `sudo` is refused;
- a file saved in `~/exam` is still there after "Power off" and booting again.

Try every laptop brand your students have, and one lab PC.

### 4. Put the exam paper in

Copy the paper for Set A into `papers/A/`, and for Set B into `papers/B/`. Every file in the folder is
copied (a PDF, input files, anything) into the stick's `~/exam/paper/`, read-only. Hidden files and
sub-folders are not allowed.

- **One set only:** leave `papers/B/` empty. Every stick then gets Set A.
- **No paper on the stick** (you hand it out on paper): put a small `README.txt` in `papers/A/` anyway.

Tip: if you put the paper on the sticks, use a password-protected PDF and say the password when the exam
starts, so a stick that leaks before the exam is useless.

### 5. Flash all the sticks

Plug in up to 4 sticks (on the hub), then:

```
sudo bash flash_batch.sh
```

It gives each stick the next free number from 01: odd numbers are Set A, even numbers Set B. It shows the
list, asks for YES, flashes them all at once (about 5-8 minutes), and then asks you to take them out **one at
a time**, telling you the number to write on each one. Repeat with the next 4. About 1.5 hours for 60 sticks.

`bash flash_batch.sh --status` shows the list so far. A stick that failed gets an X; its number is reused.

### 6. Exam day

Tell the students:

1. Boot from the stick (they choose "OS Lab Exam", or "(safe graphics)" if the screen stays black).
2. **First**, create `~/exam/STUDENT.txt` with three lines: their name, their roll number, their set:
   ```
   Ali Khan
   bsxx24001
   Set A
   ```
   `collect.sh` names each student's folder from line 2, so check this file as you walk around.
3. Save everything inside `~/exam` (the terminal and Geany start there).
4. At the end: **Power off** from the menu, and only then pull out the stick.

### 7. Collect the work

Plug in up to 4 sticks and run:

```
sudo bash collect.sh
```

For each stick it makes `collected/<ROLL>_stick<NN>/` with `exam.tar` (the exact official copy),
`exam/` (the same files unpacked, to look at), `SHA256SUMS` and `INFO.txt`, and adds a row to
`collected/index.csv`. The stick is mounted read-only and is never changed; nothing a student wrote is
run. Then take the sticks out one at a time and compare the roll number it prints with the sticker.

- `bash collect.sh --status`: the table so far, with warnings (no STUDENT.txt, wrong set, the same roll twice).
- A stick that cannot be read: put it aside, do not repair it.
- A student whose stick failed and who emailed a zip: `bash collect.sh --zip ROLL their.zip`.

Back up `collected/` before you start marking.

### 8. Give the sticks back as normal drives

```
sudo bash wipe_to_ntfs.sh
```

It only wipes a stick whose files are **exactly** the same as its copy in `collected/` (hashes compared
again), or a spare that was never used. Any other stick is refused and left as it is.
`bash wipe_to_ntfs.sh --status` lists what has been wiped.

## Good to know

- The clock on the stick uses local time (like Windows). On a Linux-only laptop it may be off by the
  time zone. That doesn't matter for the exam.
- A laptop with BitLocker may ask for the recovery key after someone changes its BIOS boot settings. Tell
  students to use the one-time boot menu key, not to change the BIOS settings.
- Students can read the paper and copy text from the PDF; they cannot change it.
- To change the system (another package, another Geany setting), edit `build_image.sh` and run it
  again. Stage 3 is always redone, so changes there take a few minutes.
