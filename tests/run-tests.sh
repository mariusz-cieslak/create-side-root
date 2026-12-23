#!/usr/bin/env bash
# Test runner for create-side-root.sh.
#
# It builds a fake system in a scratch directory (a root tree, a fake btrfs top level, a fake boot
# partition with a limine.conf) and puts stub programs for btrfs, findmnt, lsblk, mount, umount,
# mountpoint, pacman, pacman-conf, snapper and uname in front of PATH. systemd-escape and
# `systemctl --root ... mask` are the real ones. Only the path settings of a copy of the script
# are rewritten to point into the fake system. Nothing on the real machine is touched.
#
# It tests the script's logic, not real btrfs, Limine or systemd behaviour.
#
# Needs: root (it creates device nodes and changes owners inside the scratch directory), bash,
# python3, systemd (systemctl, systemd-escape), b2sum, flock. ShellCheck is used if installed.
#
# usage: sudo tests/run-tests.sh [path/to/create-side-root.sh]
set -u
SCRIPT_UNDER_TEST=$(readlink -f "${1:-$(dirname "$0")/../create-side-root.sh}"); [[ $# -eq 0 ]] || shift
[[ $EUID -eq 0 ]] || { echo "Run as root (device nodes and owners are created in a scratch directory)." >&2; exit 2; }
for c in python3 systemctl systemd-escape b2sum flock; do command -v "$c" >/dev/null || { echo "Missing: $c" >&2; exit 2; }; done
H=$(mktemp -d /tmp/side-root-tests.XXXXXX)
cleanup_tests() { if [[ -n "${H:-}" && "$H" == /tmp/side-root-tests.* ]]; then rm -rf -- "$H"; fi; }
trap cleanup_tests EXIT
PASS=0; FAIL=0
KVER=7.3.8-1-cachyos; FAKE_KVER=$KVER
UUID_ROOT=11111111-2222-4333-8444-555555555555

ok()   { PASS=$((PASS + 1)); printf '  PASS  %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; }
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
has()   { grep -qE -- "$2" "$1" 2>/dev/null; }          # has <file> <regex>
hasnt() { ! grep -qE -- "$2" "$1" 2>/dev/null; }

make_stubs() {
  local S=$H/stubs; mkdir -p "$S"
  cat > "$S/findmnt" <<'EOF'
#!/usr/bin/env bash
a="$*"
case "$a" in
  "-no FSTYPE /") echo btrfs ;;
  "-no FSROOT /") echo "${FAKE_FSROOT:-/@}" ;;
  "-no SOURCE /") echo "$H/dev/nvme1n1p2[/@]" ;;
  "-no UUID /") echo "$UUID_ROOT" ;;
  "-no UUID --mountpoint "*) [[ -z "${FAKE_ESP_UNMOUNTED:-}" ]] || exit 1; echo "${FAKE_ESP_UUID:-ABCD-1234}" ;;
  "-rn -o FSROOT") echo "/@"; [[ -z "${FAKE_SUBVOL_MOUNTED:-}" ]] || echo "/@test_project" ;;
  "-n -o TARGET -T "*) echo "$H/boot" ;;
  "-n -o OPTIONS "*) echo "rw,relatime,fmask=0077,dmask=0077" ;;
  "-n -o MAJ:MIN -T "*) echo "259:1" ;;
  "--fstab --evaluate --pairs --noheadings --output SOURCE,TARGET --tab-file "*)
    f=${a##* }
    awk -v h="$H" '
      /^[[:space:]]*#/ || NF < 4 { next }
      { s = $1
        if (s == "UUID=ABCD-1234") s = h "/dev/nvme1n1p1"
        else if (s == "UUID=11111111-2222-4333-8444-555555555555") s = h "/dev/nvme1n1p2"
        else if (s == "UUID=22222222-3333-4444-8555-666666666666") s = h "/dev/nvme1n1p3"
        else if (s == "UUID=33333333-4444-4555-8666-777777777777") s = h "/dev/nvme0n1p3"
        else if (s == "UUID=BEEF-0001") s = h "/dev/nvme0n1p1"
        printf "SOURCE=\"%s\" TARGET=\"%s\"\n", s, $2 }' "$f" ;;
  "-rn -o TARGET,MAJ:MIN,OPTIONS")
    echo "/ 259:2 rw,noatime"
    echo "$H/boot 259:1 rw,fmask=0077"
    echo "/home 259:3 rw,noatime"
    echo "/mnt/data_disk 259:4 rw,noatime" ;;
  *) echo "findmnt stub: unhandled: $a" >&2; exit 1 ;;
esac
EOF
  cat > "$S/lsblk" <<'EOF'
#!/usr/bin/env bash
dev=${*: -1}
case "$(basename "$dev")" in
  nvme1n1p1) echo 259:1 ;; nvme1n1p2) echo 259:2 ;; nvme1n1p3) echo 259:3 ;;
  nvme0n1p3) echo 259:4 ;; nvme0n1p1) echo 259:5 ;; *) exit 1 ;;
esac
EOF
  cat > "$S/blkid" <<'EOF'
#!/usr/bin/env bash
echo "$UUID_ROOT"
EOF
  cat > "$S/mount" <<'EOF'
#!/usr/bin/env bash
# mount -o subvolid=5 DEV TOPDIR  -> TOPDIR becomes a link to the fake top level
top=${*: -1}
rmdir "$top" && ln -s "$H/top" "$top"
EOF
  cat > "$S/umount" <<'EOF'
#!/usr/bin/env bash
t=$1
[[ -L "$t" ]] || exit 1
rm -f "$t" && mkdir "$t"
EOF
  cat > "$S/mountpoint" <<'EOF'
#!/usr/bin/env bash
[[ -L "${*: -1}" ]]
EOF
  cat > "$S/btrfs" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "filesystem usage")
    echo "    Free (estimated):             40000000000 (min: 30000000000)"
    echo "    Device unallocated:           20000000000" ;;
  "subvolume snapshot")
    cp -a "$3" "$4" || exit 1
    # a separately mounted subvolume (the log subvolume) is not part of a snapshot: its mount point is empty
    [[ -d "$4/var/log" ]] && find "$4/var/log" -mindepth 1 -delete
    echo "Create snapshot of '$3' in '$4'" ;;
  "subvolume list") [[ -z "${FAKE_NESTED:-}" ]] || echo "ID 999 gen 1 top level 417 path nested"; exit 0 ;;
  "subvolume sync") exit 0 ;;
  "subvolume delete") rm -rf -- "$3"; echo "Delete subvolume (no-commit): '$3'" ;;
  *) echo "btrfs stub: unhandled: $*" >&2; exit 1 ;;
esac
EOF
  cat > "$S/uname" <<'EOF'
#!/usr/bin/env bash
n=$(( $(cat "$H/cnt.uname" 2>/dev/null || echo 0) + 1 )); echo $n > "$H/cnt.uname"
if [[ -n "${CHANGE_UNAME_AT:-}" && $n -ge $CHANGE_UNAME_AT ]]; then echo 7.3.9-1-cachyos; else echo "$FAKE_KVER"; fi
EOF
  cat > "$S/pacman" <<'EOF'
#!/usr/bin/env bash
PK="linux-cachyos linux-cachyos-headers bluez bluez-libs bluez-obex bluez-utils bash coreutils mesa btrfs-progs"
[[ -e "$H/btrfs-assistant.installed" ]] && PK="$PK btrfs-assistant"
case "$1" in
  -Qq)
    if [[ $# -eq 1 ]]; then tr ' ' '\n' <<<"$PK"
    else grep -qwx -- "$2" < <(tr ' ' '\n' <<<"$PK"); fi ;;
  -Q)
    n=$(( $(cat "$H/cnt.pacmanQ" 2>/dev/null || echo 0) + 1 )); echo $n > "$H/cnt.pacmanQ"
    v=7.3.8-1; [[ -n "${CHANGE_PKGVER_AT:-}" && $n -ge $CHANGE_PKGVER_AT ]] && v=7.3.9-1
    echo "$2 $v" ;;
  -Qqo) echo linux-cachyos ;;
  *) echo "pacman stub: unhandled: $*" >&2; exit 1 ;;
esac
EOF
  cat > "$S/pacman-conf" <<'EOF'
#!/usr/bin/env bash
f=""; rootdir=""
while [[ $# -gt 1 ]]; do case "$1" in --config) f=$2; shift 2 ;; --rootdir) rootdir=$2; shift 2 ;; *) shift ;; esac; done
if [[ -z "$rootdir" ]]; then
  n=$(( $(cat "$H/cnt.pconf" 2>/dev/null || echo 0) + 1 )); echo $n > "$H/cnt.pconf"
fi
awk '/^\[/ { sec = $0 } sec == "[options]" && /^[[:space:]]*IgnorePkg[[:space:]]*=/ { sub(/^[^=]*=[[:space:]]*/, ""); n = split($0, a, " "); for (i = 1; i <= n; i++) print a[i] }' "$f"
if [[ -z "$rootdir" && -n "${CHANGE_IGNORE_AT:-}" && $n -ge $CHANGE_IGNORE_AT ]]; then echo extra-new-package; fi
exit 0
EOF
  cat > "$S/snapper" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  list-configs) printf 'Config | Subvolume\n-------+----------\nroot   | /\n' ;;
  -c)
    case "$3" in
      create)
        n=$(( $(cat "$H/cnt.snapper" 2>/dev/null || echo 137) )); echo $((n + 1)) > "$H/cnt.snapper"
        # limine-snapper-sync rewrites the Snapshots section of limine.conf shortly afterwards
        printf '    ///%s | snapshot\n' "$n" >> "$H/boot/limine.conf"
        ( sleep 2; printf '    ///%s | snapshot (rewritten)\n' "$n" >> "$H/boot/limine.conf" ) &
        if [[ "${SNAP_MODE:-}" == entrychange ]]; then
          sed -i "s/Kernel version: $KVER/Kernel version: 7.3.9-1-cachyos/" "$H/boot/limine.conf"
        fi
        echo "$n" ;;
      delete) echo "$4" >> "$H/snapper.deleted" ;;
    esac ;;
esac
EOF
  chmod +x "$S"/*
}

build_world() {          # build_world [options as VAR=value in the environment]
  rm -rf "$H/top" "$H/boot" "$H/dev" "$H/lock" "$H"/cnt.* "$H/snapper.deleted" "$H/btrfs-assistant.installed" "$H/work"
  mkdir -p "$H/top/@" "$H/boot" "$H/dev" "$H/work"
  R=$H/top/@
  mknod "$H/dev/nvme1n1p1" b 259 1; mknod "$H/dev/nvme1n1p2" b 259 2; mknod "$H/dev/nvme1n1p3" b 259 3
  mknod "$H/dev/nvme0n1p3" b 259 4; mknod "$H/dev/nvme0n1p1" b 259 5
  mkdir -p "$R"/{etc/default,etc/systemd/system,usr/lib/systemd/system,usr/share/libalpm/hooks,var/lib/pacman,usr/lib/modules/$KVER,var/log}
  echo linux-cachyos > "$R/usr/lib/modules/$KVER/pkgbase"; : > "$R/usr/lib/modules/$KVER/modules.dep"
  for u in snapper-timeline.timer snapper-cleanup.timer snapper-boot.timer limine-snapper-sync.service; do
    printf '[Unit]\nDescription=x\n' > "$R/usr/lib/systemd/system/$u"
  done
  # the alias that made v12 fail on the real machine, and an enabled wants link
  ln -s /usr/lib/systemd/system/limine-snapper-sync.service "$R/etc/systemd/system/limine-snapper-watcher.service"
  : > "$R/usr/share/libalpm/hooks/05-snap-pac-pre.hook"
  # snap-pac.ini exactly like the package's commented example
  { echo "# snap-pac example configuration file"; echo; echo "## Uncomment to set parameters for snapper configuration named root"; echo "#[root]"; echo "#snapshot = True"; echo "# [home]"; echo "# snapshot = True"; } > "$R/etc/snap-pac.ini"
  chmod 644 "$R/etc/snap-pac.ini"
  cat > "$R/etc/pacman.conf" <<'EOF'
[options]
IgnorePkg = bluez bluez-libs bluez-obex bluez-utils
#IgnorePkg = bluez bluez-libs
HoldPkg     = pacman glibc
Architecture = auto

[core]
Include = /etc/pacman.d/mirrorlist
EOF
  chmod 644 "$R/etc/pacman.conf"
  # live /var/log (what the separately mounted log subvolume shows): skeleton like the real machine + files
  local d
  for d in old journal journal/0123456789abcdef0123456789abcdef audit private gssproxy httpd samba cups lightdm ipp-usb privoxy; do mkdir -p "$R/var/log/$d"; done
  chmod 2755 "$R/var/log/journal" "$R/var/log/journal/0123456789abcdef0123456789abcdef"
  chmod 700 "$R/var/log/audit" "$R/var/log/private"; chmod 711 "$R/var/log/lightdm"
  chown 0:0 "$R/var/log" ; chown 977:977 "$R/var/log/privoxy" "$R/var/log/lightdm" 2>/dev/null
  echo "old line" > "$R/var/log/pacman.log"; echo x > "$R/var/log/journal/0123456789abcdef0123456789abcdef/system.journal"
  echo "ESP_PATH=\"$H/boot\"" > "$R/etc/default/limine"
  # fstab like the real one; ESP and log targets are the fake paths
  cat > "$R/etc/fstab" <<EOF
# <file system>             <mount point>  <type>  <options>  <dump>  <pass>
UUID=ABCD-1234                            $H/boot          vfat    defaults,umask=0077 0 2
UUID=$UUID_ROOT /              btrfs   subvol=/@,defaults,noatime,compress=zstd:1 0 0
UUID=$UUID_ROOT /root          btrfs   subvol=/@root,defaults,noatime,compress=zstd:1 0 0
UUID=$UUID_ROOT /srv           btrfs   subvol=/@srv,defaults,noatime,compress=zstd:1 0 0
UUID=$UUID_ROOT /var/cache     btrfs   subvol=/@cache,defaults,noatime,compress=zstd:1 0 0
UUID=$UUID_ROOT /var/tmp       btrfs   subvol=/@tmp,defaults,noatime,compress=zstd:1 0 0
UUID=$UUID_ROOT $R/var/log       btrfs   subvol=/@log,defaults,noatime,compress=zstd:1 0 0
UUID=22222222-3333-4444-8555-666666666666 /home          ext4    defaults,noatime 0 2
tmpfs                                     /tmp           tmpfs   defaults,noatime,mode=1777 0 0
UUID=33333333-4444-4555-8666-777777777777 /mnt/data_disk ext4 defaults,noatime 0 2
EOF
  # fake ESP: kernel files + limine.conf with the layout of the real one
  mkdir -p "$H/boot/0123456789abcdef0123456789abcdef/linux-cachyos" "$H/boot/0123456789abcdef0123456789abcdef/linux-cachyos-lts"
  head -c 300000 /dev/urandom > "$H/boot/0123456789abcdef0123456789abcdef/linux-cachyos/vmlinuz"
  head -c 500000 /dev/urandom > "$H/boot/0123456789abcdef0123456789abcdef/linux-cachyos/initramfs"
  head -c 300000 /dev/urandom > "$H/boot/0123456789abcdef0123456789abcdef/linux-cachyos-lts/vmlinuz"
  head -c 500000 /dev/urandom > "$H/boot/0123456789abcdef0123456789abcdef/linux-cachyos-lts/initramfs"
  local ID=0123456789abcdef0123456789abcdef hv hi
  hv=$(b2sum "$H/boot/$ID/linux-cachyos/vmlinuz" | cut -d' ' -f1); hi=$(b2sum "$H/boot/$ID/linux-cachyos/initramfs" | cut -d' ' -f1)
  local cmd="${CMDLINE:-quiet nowatchdog splash rw rootflags=subvol=/@ root=UUID=$UUID_ROOT}"
  cat > "$H/boot/limine.conf" <<EOF
timeout: 5
remember_last_entry: yes
default_entry: 2
term_font_scale: 2x2

/+CachyOS
//linux-cachyos
    comment: Kernel version: $KVER
    protocol: linux
    kernel_path: boot():/$ID/linux-cachyos/vmlinuz#$hv
    cmdline: $cmd
    module_path: boot():/$ID/linux-cachyos/initramfs#$hi
//linux-cachyos-lts
    comment: Kernel version: 6.18.67-1-cachyos-lts
    protocol: linux
    kernel_path: boot():/$ID/linux-cachyos-lts/vmlinuz
    cmdline: quiet rw rootflags=subvol=/@ root=UUID=$UUID_ROOT
    module_path: boot():/$ID/linux-cachyos-lts/initramfs
/+Snapshots
//Snapshots
    comment: Kernel version: $KVER
    protocol: linux
    kernel_path: boot():/$ID/linux-cachyos/vmlinuz#$hv
    cmdline: quiet rw rootflags=subvol=/@/.snapshots/139/snapshot root=UUID=$UUID_ROOT
    module_path: boot():/$ID/linux-cachyos/initramfs#$hi
EOF
  [[ -z "${EXTRA_FSTAB:-}" ]] || printf '%s\n' "$EXTRA_FSTAB" >> "$R/etc/fstab"
  [[ -z "${NO_LOG_MOUNT:-}" ]] || sed -i "\#$R/var/log#d" "$R/etc/fstab"
  [[ -z "${PRE_IGNORE:-}" ]] || sed -i "s/^IgnorePkg = .*/IgnorePkg = bluez bluez-libs bluez-obex bluez-utils $PRE_IGNORE/" "$R/etc/pacman.conf"
  [[ -z "${BTRFS_ASSISTANT:-}" ]] || { touch "$H/btrfs-assistant.installed"; mkdir -p "$R/usr/bin"; : > "$R/usr/bin/btrfs-assistant"; }
  echo 137 > "$H/cnt.snapper"
}

make_script() {          # rewrite only the path settings so the script runs against the fake system
  local out=$H/work/script.sh
  python3 - "$SCRIPT_UNDER_TEST" "$out" "$H" "$H/top/@" <<'EOF'
import re, sys
src, out, H, R = sys.argv[1:5]
s = open(src).read()
def sub(old, new):
    global s
    if old not in s: sys.exit("harness: path anchor missing: " + old)
    s = s.replace(old, new)
sub("FSTAB=/etc/fstab", f"FSTAB={R}/etc/fstab")
sub("PACMAN_CONF=/etc/pacman.conf", f"PACMAN_CONF={R}/etc/pacman.conf")
sub("MODULES_DIR=/usr/lib/modules", f"MODULES_DIR={R}/usr/lib/modules")
sub("PACMAN_LOCK=/var/lib/pacman/db.lck", f"PACMAN_LOCK={R}/var/lib/pacman/db.lck")
sub("STATE_DIR=/var/lib/side-roots", f"STATE_DIR={R}/var/lib/side-roots")
sub("SCRIPT_LOCK=/run/lock/create-side-root.lock", f"SCRIPT_LOCK={H}/lock")
sub("for cfg in /etc/default/limine /etc/limine-entry-tool.conf; do", f"for cfg in {R}/etc/default/limine {R}/etc/limine-entry-tool.conf; do")
s = re.sub(r"LIMINE_CANDIDATES=\(\n.*?\n\)", f"LIMINE_CANDIDATES=(\n  {H}/boot/limine.conf\n)", s, count=1, flags=re.S)
if "LOG_DIR=/var/log" in s:
    s = s.replace("LOG_DIR=/var/log", f"LOG_DIR={R}/var/log")
if "ESP_EXTRA_MOUNT_POINTS=(/efi /boot /boot/efi)" in s:
    s = s.replace("ESP_EXTRA_MOUNT_POINTS=(/efi /boot /boot/efi)", f"ESP_EXTRA_MOUNT_POINTS=({H}/efi {H}/boot {H}/boot/efi)")
# the real paths are absolute (/var/log, lock); the fake ones live under the fake root, so the
# side-root-relative forms are pinned to what they are on a real system
s = s.replace('root="$S$LOG_DIR"', 'root="$S/var/log"')
s = s.replace('rm -f -- "$S$PACMAN_LOCK"', 'rm -f -- "$S/var/lib/pacman/db.lck"')
# the top-level stub is a symlink: let find follow it
s = s.replace('find "$TOPDIR" -maxdepth 1', 'find "$TOPDIR/" -maxdepth 1')
if "${TEST_ESP_WARN:-}" == "":
    pass
open(out, "w").write(s)
EOF
  [[ -z "${TEST_ESP_WARN:-}" ]] || sed -i "s/^ESP_WARN_PERCENT=.*/ESP_WARN_PERCENT=$TEST_ESP_WARN/" "$out"
  [[ -z "${TEST_SEPARATE_LOGS:-}" ]] || sed -i "s/^SEPARATE_LOGS=.*/SEPARATE_LOGS=$TEST_SEPARATE_LOGS/" "$out"
  chmod +x "$out"
}

run_script() {           # run_script <outfile> <stdin> [args]
  local out=$1 in=$2; shift 2
  H=$H FAKE_KVER=$KVER UUID_ROOT=$UUID_ROOT PATH="$H/stubs:$PATH" bash "$H/work/script.sh" "$@" > "$out" 2>&1 <<<"$in"
  echo $? > "$out.rc"
}
rc() { cat "$1.rc"; }

# ---------------------------------------------------------------------------------------------
mkdir -p "$H"; make_stubs
export H FAKE_KVER UUID_ROOT
ANS=$'test_project\ny\ny\ny'      # name, booted in main, quiescent, create now
R=$H/top/@; W=$H/work

scenario() { echo; echo "== $*"; }
want() { [[ $# -eq 0 ]]; }

# ---- S1 --check -------------------------------------------------------------------------------
scenario "S1  --check changes nothing and shows the new plan lines"
build_world; make_script
cp "$H/boot/limine.conf" "$W/limine.before"
run_script "$W/out" $'test_project\ny\ny' --check
check "exit 0" test "$(rc "$W/out")" = 0
has "$W/out" 'Logs inside the side root +: own .*empty directory skeleton'
has "$W/out" 'mount/automount units masked for: .*/boot .*/efi .*/boot/efi'
has "$W/out" 'Boot partition usage after copy'
has "$W/out" 'Shared with the main system'
has "$W/out" '/home  \(ext4\)'
hasnt "$W/out" '/var/log  \(btrfs\)'
check "limine.conf untouched" cmp -s "$H/boot/limine.conf" "$W/limine.before"
check "no state dir, no side root" bash -c "[[ ! -e '$R/var/lib/side-roots' && ! -e '$H/top/@test_project' ]]"

# ---- S2 full run ---------------------------------------------------------------------------------
scenario "S2  full run (SEPARATE_LOGS=1)"
build_world; make_script
run_script "$W/out" "$ANS"
S=$H/top/@test_project
check "exit 0" test "$(rc "$W/out")" = 0
check "side root subvolume exists" test -d "$S"
check "fstab: root -> @test_project" has "$S/etc/fstab" 'subvol=/@test_project'
check "fstab: ESP line removed" hasnt "$S/etc/fstab" "$H/boot"
check "fstab: log mount removed" hasnt "$S/etc/fstab" "var/log"
check "fstab: other mounts kept (/home, /var/cache, data disk)" bash -c "grep -q ' /home ' '$S/etc/fstab' && grep -q '/var/cache' '$S/etc/fstab' && grep -q data_disk '$S/etc/fstab'"
check "fstab mode kept 644" test "$(stat -c %a "$S/etc/fstab")" = 644
for p in "$H/boot" "$H/efi" "$H/boot/efi"; do
  for suf in mount automount; do
    u=$(systemd-escape --path --suffix=$suf "$p")
    check "masked: $u" test "$(readlink "$S/etc/systemd/system/$u")" = /dev/null
  done
done
check "masked: the watcher alias (replaced inside the side root)" test "$(readlink "$S/etc/systemd/system/limine-snapper-watcher.service")" = /dev/null
check "main system's alias untouched" test "$(readlink "$R/etc/systemd/system/limine-snapper-watcher.service")" = /usr/lib/systemd/system/limine-snapper-sync.service
check "log skeleton: same directories, modes and owners" bash -c "diff <(cd '$R/var/log' && find . -type d -printf '%m %u:%g %p\n' | sort) <(cd '$S/var/log' && find . -type d -printf '%m %u:%g %p\n' | sort)"
check "log skeleton: no files copied" test -z "$(find "$S/var/log" -type f)"
check "main /var/log still has its files" test -f "$R/var/log/pacman.log"
check "pacman.conf: IgnorePkg line added with the kernel packages only" has "$S/etc/pacman.conf" '^IgnorePkg = linux-cachyos linux-cachyos-headers$'
check "pacman.conf: original bluez line kept" has "$S/etc/pacman.conf" '^IgnorePkg = bluez bluez-libs bluez-obex bluez-utils$'
check "pacman.conf mode kept 644" test "$(stat -c %a "$S/etc/pacman.conf")" = 644
check "snap-pac.ini: [root] snapshot = False" bash -c "grep -qx '\[root\]' '$S/etc/snap-pac.ini' && grep -qx 'snapshot = False' '$S/etc/snap-pac.ini'"
check "marker file /etc/side-root" test "$(cat "$S/etc/side-root")" = test_project
check "Limine block present once" test "$(grep -c '^# BEGIN side-root:test_project$' "$H/boot/limine.conf")" = 1
check "Limine entry: exactly one subvol= and it is the new one" bash -c "awk '/BEGIN side-root:test_project/,/END side-root:test_project/' '$H/boot/limine.conf' | grep -i cmdline: | grep -o 'subvol=[^, ]*' | grep -cx 'subvol=/@test_project' | grep -qx 1"
check "Limine entry: boots the frozen copies" bash -c "awk '/BEGIN side-root:test_project/,/END side-root:test_project/' '$H/boot/limine.conf' | grep -q 'boot():/side-roots/test_project/vmlinuz#'"
check "frozen kernel and initramfs copied" bash -c "cmp -s '$H/boot/0123456789abcdef0123456789abcdef/linux-cachyos/vmlinuz' '$H/boot/side-roots/test_project/vmlinuz' && cmp -s '$H/boot/0123456789abcdef0123456789abcdef/linux-cachyos/initramfs' '$H/boot/side-roots/test_project/initramfs'"
check "other Limine content untouched (main entries)" bash -c "grep -q '^//linux-cachyos-lts' '$H/boot/limine.conf' && grep -q '^/+Snapshots' '$H/boot/limine.conf'"
check "pacman lock released" test ! -e "$R/var/lib/pacman/db.lck"
check "pacman lock not copied into the side root" test ! -e "$S/var/lib/pacman/db.lck"
check "temporary top-level directory removed" bash -c "! ls /tmp/side-root-top.* >/dev/null 2>&1"
check "records written" bash -c "[[ -s '$R/var/lib/side-roots/test_project.info' && -s '$R/var/lib/side-roots/test_project.limine' && -s '$R/var/lib/side-roots/test_project.notes' ]]"
check ".info: separate_logs=1" has "$R/var/lib/side-roots/test_project.info" '^separate_logs=1$'
N=$R/var/lib/side-roots/test_project.notes
check "notes: first-boot check lists all masked mount points" has "$N" 'for m in .*/boot .*/efi .*/boot/efi; do findmnt'
check "notes: journal check present" has "$N" 'journalctl --list-boots'
check "notes: shared mounts listed" bash -c "grep -q '  /home  (ext4)' '$N' && grep -q '/var/cache  (btrfs)' '$N' && grep -q 'data_disk  (ext4)' '$N'"
check "notes: no tmpfs / log mount in the shared list" bash -c "! grep -q '(tmpfs)' '$N' && ! grep -qE 'var/log +\(btrfs\)' '$N'"
check "notes: Btrfs Assistant warning" has "$N" 'Do not use Restore from inside the side root'
check "notes: never install a kernel package by name" bash -c "tr -s ' \n' ' ' < '$N' | grep -q 'Never install a kernel package by name'"
check "notes: hook errors are valid" has "$N" 'These messages are valid'
check "notes: initramfs/microcode not rebuilt" has "$N" 'not rebuilt in'
check "notes: removal markers exact" has "$N" "sed -i '/\^# BEGIN side-root:test_project\\\$/,/\^# END side-root:test_project\\\$/d'"
check "snapper restore point #137 kept (not rolled back)" test ! -e "$H/snapper.deleted"
check "limine.conf backup exists" test -f "$H/boot/limine.conf.pre-side-root-test_project"

# ---- S3 shared logs --------------------------------------------------------------------------
scenario "S3  SEPARATE_LOGS=0 keeps the log mount line"
build_world; TEST_SEPARATE_LOGS=0 make_script
run_script "$W/out" "$ANS"; S=$H/top/@test_project
check "exit 0" test "$(rc "$W/out")" = 0
check "fstab still has the log mount" has "$S/etc/fstab" 'var/log'
check "plan says shared" has "$W/out" 'shared with the main system \(SEPARATE_LOGS=0\)'
check "no skeleton step" hasnt "$W/out" 'directory skeleton only'
check "notes: no journal check" hasnt "$R/var/lib/side-roots/test_project.notes" 'journalctl --list-boots'

# ---- S4 failure -> clean rollback --------------------------------------------------------------
scenario "S4  failure while masking rolls everything back"
build_world; make_script
mkdir "$R/etc/systemd/system/snapper-timeline.timer"            # rm -f cannot remove a directory
cp "$H/boot/limine.conf" "$W/limine.before"
run_script "$W/out" "$ANS"
check "non-zero exit" test "$(rc "$W/out")" != 0
has "$W/out" 'Rolling back'
check "side root subvolume gone" test ! -e "$H/top/@test_project"
check "frozen boot files gone" test ! -e "$H/boot/side-roots"
check "records gone" bash -c "! ls '$R/var/lib/side-roots'/test_project.* >/dev/null 2>&1"
check "pacman lock released" test ! -e "$R/var/lib/pacman/db.lck"
check "restore point deleted again" has "$H/snapper.deleted" '^137$'
check "limine.conf has no side-root block" hasnt "$H/boot/limine.conf" 'side-root:'
check "temporary top-level directory removed" bash -c "! ls /tmp/side-root-top.* >/dev/null 2>&1"

# ---- S5 entry changes during the run ------------------------------------------------------------
scenario "S5  cloned Limine entry changes after the preflight"
build_world; make_script
SNAP_MODE=entrychange run_script "$W/out" "$ANS"
check "refused" test "$(rc "$W/out")" != 0
has "$W/out" 'cloned during preflight changed or disappeared'
check "rolled back: no side root, no boot copies, no block" bash -c "[[ ! -e '$H/top/@test_project' && ! -e '$H/boot/side-roots' ]] && ! grep -q side-root: '$H/boot/limine.conf'"

# ---- S6 two subvol= parameters ---------------------------------------------------------------------
scenario "S6  two subvol= parameters in the cloned command line"
CMDLINE="quiet rw rootflags=subvol=/@,subvol=/@old root=UUID=$UUID_ROOT" build_world; make_script
run_script "$W/out" "$ANS"
check "refused in the preflight" test "$(rc "$W/out")" != 0
has "$W/out" 'has 2 subvol= parameters; expected exactly one'
check "nothing created" bash -c "[[ ! -e '$H/top/@test_project' && ! -e '$H/boot/side-roots' && ! -e '$R/var/lib/side-roots' ]]"

# ---- S7 re-check after the pacman lock ----------------------------------------------------------------
scenario "S7a kernel changes between preflight and lock"
build_world; make_script
CHANGE_UNAME_AT=2 run_script "$W/out" "$ANS"
check "refused" test "$(rc "$W/out")" != 0
has "$W/out" 'running kernel changed since the preflight'
check "nothing created, lock released" bash -c "[[ ! -e '$H/top/@test_project' && ! -e '$R/var/lib/pacman/db.lck' && ! -e '$H/snapper.deleted' && ! -e '$H/boot/side-roots' ]]"
scenario "S7b kernel package version changes between preflight and lock"
build_world; make_script
CHANGE_PKGVER_AT=2 run_script "$W/out" "$ANS"
check "refused" test "$(rc "$W/out")" != 0
has "$W/out" 'Kernel package linux-cachyos changed since the preflight'
check "nothing created, lock released" bash -c "[[ ! -e '$H/top/@test_project' && ! -e '$R/var/lib/pacman/db.lck' ]]"
scenario "S7c frozen-package list changes between preflight and lock"
build_world; make_script
CHANGE_IGNORE_AT=3 run_script "$W/out" "$ANS"
check "refused" test "$(rc "$W/out")" != 0
has "$W/out" 'list of packages to freeze changed since the preflight'
check "nothing created, lock released" bash -c "[[ ! -e '$H/top/@test_project' && ! -e '$R/var/lib/pacman/db.lck' ]]"

# ---- S8 ESP usage warning --------------------------------------------------------------------------
scenario "S8  boot partition usage warning"
build_world; TEST_ESP_WARN=0 make_script
run_script "$W/out" $'test_project\ny\ny' --check
check "warning printed, still exit 0" bash -c "grep -q 'would be [0-9]*% full after copying' '$W/out' && [[ $(rc "$W/out") == 0 ]]"

# ---- S9/S10 same name twice, second side root -------------------------------------------------------------
scenario "S9  same name twice is refused; S10 a second, different side root works"
build_world; make_script
run_script "$W/out1" "$ANS"; check "first run ok" test "$(rc "$W/out1")" = 0
cp "$H/boot/limine.conf" "$W/limine.afterfirst"
run_script "$W/out2" "$ANS"
check "second run with the same name refused" test "$(rc "$W/out2")" != 0
has "$W/out2" 'already exists'
check "first side root intact (block, files, records, subvolume)" bash -c "[[ \$(grep -c '^# BEGIN side-root:test_project\$' '$H/boot/limine.conf') == 1 && -f '$H/boot/side-roots/test_project/vmlinuz' && -f '$R/var/lib/side-roots/test_project.info' && -d '$H/top/@test_project' ]]"
check "limine.conf unchanged by the refused run" cmp -s "$H/boot/limine.conf" "$W/limine.afterfirst"
ANS2=$'test2\ny\ny\ny'
run_script "$W/out3" "$ANS2"
check "second side root created" test "$(rc "$W/out3")" = 0
check "both blocks present, one each" bash -c "[[ \$(grep -c '^# BEGIN side-root:test_project\$' '$H/boot/limine.conf') == 1 && \$(grep -c '^# BEGIN side-root:test2\$' '$H/boot/limine.conf') == 1 ]]"
check "both frozen boot dirs present" bash -c "[[ -f '$H/boot/side-roots/test_project/vmlinuz' && -f '$H/boot/side-roots/test2/vmlinuz' ]]"
check "first side root's backup file not overwritten" test -f "$H/boot/limine.conf.pre-side-root-test_project"
check "second side root has its own log skeleton" test -d "$H/top/@test2/var/log/journal"

# ---- S11 /.snapshots in fstab -----------------------------------------------------------------------------
scenario "S11 inherited /.snapshots mount is flagged"
EXTRA_FSTAB="UUID=$UUID_ROOT /.snapshots btrfs subvol=/@snapshots,defaults 0 0" build_world; make_script
run_script "$W/out" $'test_project\ny\ny' --check
has "$W/out" 'fstab mounts /\.snapshots'
has "$W/out" '/\.snapshots  \(btrfs\)'

# ---- S12 explicit /efi mount is not masked ---------------------------------------------------------------
scenario "S12 a separate fstab mount at one of the extra points is left alone"
EXTRA_FSTAB="UUID=BEEF-0001 $H/efi vfat defaults 0 2" build_world; make_script
run_script "$W/out" "$ANS"; S=$H/top/@test_project
check "exit 0" test "$(rc "$W/out")" = 0
has "$W/out" 'has its own line in the side root.s fstab'
check "that mount is still in the side root's fstab" has "$S/etc/fstab" "$H/efi"
check "its units are not masked" test ! -e "$S/etc/systemd/system/$(systemd-escape --path --suffix=mount "$H/efi")"
check "the ESP units are masked" test "$(readlink "$S/etc/systemd/system/$(systemd-escape --path --suffix=mount "$H/boot")")" = /dev/null

# ---- S13 no separate log mount ----------------------------------------------------------------------------
scenario "S13 /var/log is not a separate mount on this system"
NO_LOG_MOUNT=1 build_world; make_script
run_script "$W/out" "$ANS"
check "exit 0" test "$(rc "$W/out")" = 0
has "$W/out" 'is not a separate mount here'
check "no skeleton step" hasnt "$W/out" 'directory skeleton only'

# ---- S14 btrfs-assistant ------------------------------------------------------------------------------------
scenario "S14 Btrfs Assistant inside the side root is flagged"
BTRFS_ASSISTANT=1 build_world; make_script
run_script "$W/out" "$ANS"
check "exit 0" test "$(rc "$W/out")" = 0
has "$W/out" 'btrfs-assistant is installed in @test_project'

# ---- S15 everything already ignored ----------------------------------------------------------------------------
scenario "S15 frozen packages already on IgnorePkg: pacman.conf stays unchanged"
PRE_IGNORE="linux-cachyos linux-cachyos-headers" build_world; make_script
cp "$R/etc/pacman.conf" "$W/pacman.before"
run_script "$W/out" "$ANS"; S=$H/top/@test_project
check "exit 0" test "$(rc "$W/out")" = 0
check "pacman.conf identical to the main one" cmp -s "$W/pacman.before" "$S/etc/pacman.conf"
has "$W/out" 'already on IgnorePkg in pacman.conf; it is left unchanged'
check "notes say nothing was added" has "$R/var/lib/side-roots/test_project.notes" 'added by this script: nothing'

# ---- S16 subvolid= in the cloned command line ------------------------------------------------------------
scenario "S16 subvolid= in the cloned command line is refused"
CMDLINE="quiet rw rootflags=subvol=/@,subvolid=256 root=UUID=$UUID_ROOT" build_world; make_script
run_script "$W/out" "$ANS"
check "refused" test "$(rc "$W/out")" != 0
has "$W/out" 'contains subvolid='
check "nothing created" bash -c "[[ ! -e '$H/top/@test_project' && ! -e '$H/boot/side-roots' && ! -e '$R/var/lib/side-roots' ]]"

# ---- S17 fstab root line with two subvol= -----------------------------------------------------------------
scenario "S17 fstab root line with two subvol= options is refused"
build_world; make_script
sed -i 's#subvol=/@,defaults,noatime,compress=zstd:1 0 0$#subvol=/@,subvol=/@x,defaults,noatime 0 0#;' "$R/etc/fstab"
sed -i "0,/ \/ .*subvol=\/@x/!b" "$R/etc/fstab"
grep -q 'subvol=/@,subvol=/@x' "$R/etc/fstab" || sed -i "s# / \( *\)btrfs *subvol=/@,#  /  btrfs  subvol=/@,subvol=/@x,#" "$R/etc/fstab"
run_script "$W/out" $'test_project\ny\ny' --check
check "refused" test "$(rc "$W/out")" != 0
has "$W/out" 'Could not rewrite'

# ---- S18 limine.conf attributes kept ------------------------------------------------------------------------
scenario "S18 limine.conf mode and owner survive the rewrite"
build_world; make_script
chmod 644 "$H/boot/limine.conf"
run_script "$W/out" "$ANS"
check "exit 0" test "$(rc "$W/out")" = 0
check "mode still 644" test "$(stat -c %a "$H/boot/limine.conf")" = 644

# ---- S19 module owner lookup problems -------------------------------------------------------------------------
scenario "S19 real pacman -Qqo errors produce a warning; 'No package owns' does not"
build_world; make_script
run_script "$W/out" $'test_project\ny\ny' --check
check "no false owner-lookup warning" hasnt "$W/out" 'owners of the kernel module files'
sed -i 's|^  -Qqo) echo linux-cachyos ;;|  -Qqo) echo "error: database is corrupt" >\&2; echo "error: No package owns x" >\&2; echo linux-cachyos ;;|' "$H/stubs/pacman"
run_script "$W/out" $'test_project\ny\ny' --check
has "$W/out" 'owners of the kernel module files'
has "$W/out" 'database is corrupt'
hasnt "$W/out" 'First lines:.*No package owns'

# ---- S20 subvolid= inside rootflags= ---------------------------------------------------------------------------
scenario "S20 rootflags=subvolid=... is refused"
CMDLINE="quiet rw rootflags=subvolid=5,subvol=/@ root=UUID=$UUID_ROOT" build_world; make_script
run_script "$W/out" "$ANS"
check "refused" test "$(rc "$W/out")" != 0
has "$W/out" 'contains subvolid='
check "nothing created" bash -c "[[ ! -e '$H/top/@test_project' && ! -e '$H/boot/side-roots' ]]"

# ---- S21 chown/chmod impossible on the boot partition (FAT-like) ---------------------------------------
scenario "S21 chown failing on limine.conf does not abort creation"
build_world; make_script
printf '#!/usr/bin/env bash\ncase "$*" in *limine.conf*) exit 1;; esac\nexec /usr/bin/chown "$@"\n' > "$H/stubs/chown"
printf '#!/usr/bin/env bash\ncase "$*" in *limine.conf*) exit 1;; esac\nexec /usr/bin/chmod "$@"\n' > "$H/stubs/chmod"
chmod +x "$H/stubs/chown" "$H/stubs/chmod"
run_script "$W/out" "$ANS"
check "exit 0" test "$(rc "$W/out")" = 0
check "Limine block written" has "$H/boot/limine.conf" '^# BEGIN side-root:test_project$'
check "non-FAT filesystem: failure is reported as a warning" has "$W/out" 'Could not copy mode/owner from .*limine.conf'
check "fstab inside the side root still got strict attrs (644)" test "$(stat -c %a "$H/top/@test_project/etc/fstab")" = 644
rm -f "$H/stubs/chown" "$H/stubs/chmod"

# ---- S22 localized pacman messages must not trigger the owner-lookup warning -----------------------------
scenario "S22 pacman messages are forced to C locale"
build_world; make_script
sed -i 's|^  -Qqo) .*|  -Qqo) if [[ "${LC_ALL:-}" == C ]]; then echo "error: No package owns x" >\&2; else echo "błąd: Żaden pakiet nie jest właścicielem x" >\&2; fi; echo linux-cachyos ;;|' "$H/stubs/pacman"
run_script "$W/out" $'test_project\ny\ny' --check
check "no false owner-lookup warning" hasnt "$W/out" 'owners of the kernel module files'

# ---- S23 generated removal script -------------------------------------------------------------------------------
scenario "S23 the generated removal script"
build_world; make_script
run_script "$W/out1" "$ANS"
run_script "$W/out2" $'test_two\ny\ny\ny'
D=$R/var/lib/side-roots
check "both side roots created" bash -c "[[ $(cat "$W/out1.rc") == 0 && $(cat "$W/out2.rc") == 0 ]]"
check "removal script exists, mode 700" test "$(stat -c %a "$D/test_project.remove.sh")" = 700
if command -v shellcheck >/dev/null; then check "removal script is ShellCheck clean" shellcheck "$D/test_project.remove.sh"; fi
check "notes mention the script" has "$D/test_project.notes" 'sudo .*/test_project\.remove\.sh'
check "script run output mentions it" has "$W/out1" 'test_project\.remove\.sh'
rmrun() { H=$H FAKE_FSROOT="${FAKE_FSROOT:-/@}" FAKE_NESTED="${FAKE_NESTED:-}" FAKE_ESP_UNMOUNTED="${FAKE_ESP_UNMOUNTED:-}" FAKE_ESP_UUID="${FAKE_ESP_UUID:-}" FAKE_SUBVOL_MOUNTED="${FAKE_SUBVOL_MOUNTED:-}" PATH="$H/stubs:$PATH" bash "$D/$1.remove.sh" > "$W/rm.out" 2>&1 <<<"$2"; echo $? > "$W/rm.rc"; }
cp "$H/boot/limine.conf" "$W/limine.before"
FAKE_FSROOT=/@test_project rmrun test_project y
check "refuses inside the side root" test "$(cat "$W/rm.rc")" != 0
has "$W/rm.out" 'Boot the main system'
check "nothing changed after the refusal" bash -c "cmp -s '$H/boot/limine.conf' '$W/limine.before' && [[ -d '$H/top/@test_project' ]]"
rmrun test_project n
check "answer n: exit 0 and nothing changed" bash -c "[[ $(cat "$W/rm.rc") == 0 ]] && cmp -s '$H/boot/limine.conf' '$W/limine.before' && [[ -d '$H/top/@test_project' && -d '$H/boot/side-roots/test_project' ]]"
has "$W/rm.out" 'Cancelled, nothing was changed'
rmrun test_project y
check "answer y: exit 0" test "$(cat "$W/rm.rc")" = 0
check "subvolume gone" test ! -e "$H/top/@test_project"
check "boot files gone" test ! -e "$H/boot/side-roots/test_project"
check "Limine block gone, no leftovers of that name" bash -c "! grep -qx '# BEGIN side-root:test_project' '$H/boot/limine.conf' && ! grep -qx '# END side-root:test_project' '$H/boot/limine.conf' && ! grep -q 'side-roots/test_project/' '$H/boot/limine.conf'"
check "limine.conf backup gone" test ! -e "$H/boot/limine.conf.pre-side-root-test_project"
check "records and the script itself gone" bash -c "! ls '$D'/test_project.* >/dev/null 2>&1"
check "snapper restore point 137 deleted" has "$H/snapper.deleted" '^137$'
check "other side root untouched (subvolume, files, block, records, script)" bash -c "[[ -d '$H/top/@test_two' && -f '$H/boot/side-roots/test_two/vmlinuz' ]] && grep -qx '# BEGIN side-root:test_two' '$H/boot/limine.conf' && grep -qx '# END side-root:test_two' '$H/boot/limine.conf' && [[ -f '$D/test_two.info' && -x '$D/test_two.remove.sh' ]]"
check "main entries still in limine.conf" bash -c "grep -q '^//linux-cachyos-lts' '$H/boot/limine.conf' && grep -q '^/+Snapshots' '$H/boot/limine.conf'"
check "temporary top-level directory removed" bash -c "! ls /tmp/side-root-top.* >/dev/null 2>&1"
check "no leftover mount-point link" bash -c "! ls -d /tmp/side-root-top.* >/dev/null 2>&1"
# a prefix of another name must not match: remove 'test_two' marker lookups use whole lines
rmrun test_two y
check "second removal ok, state dir removed" bash -c "[[ $(cat "$W/rm.rc") == 0 && ! -e '$D' ]]"

# ---- S24 another entry still uses the boot files: STOP, files kept ----------------------------------------------
scenario "S24 removal stops when another entry still references the boot files"
build_world; make_script
run_script "$W/out" "$ANS"
D=$R/var/lib/side-roots
printf '\n//manual-entry\n    protocol: linux\n    kernel_path: boot():/side-roots/test_project/vmlinuz\n' >> "$H/boot/limine.conf"
rmrun test_project y
check "refused" test "$(cat "$W/rm.rc")" != 0
has "$W/rm.out" 'STOP: another Limine entry still uses'
has "$W/rm.out" 'Nothing was changed'
check "boot files, subvolume, records AND the Limine entry kept" bash -c "[[ -f '$H/boot/side-roots/test_project/vmlinuz' && -d '$H/top/@test_project' && -f '$D/test_project.info' ]] && grep -qx '# BEGIN side-root:test_project' '$H/boot/limine.conf'"
sed -i '/manual-entry/,$d' "$H/boot/limine.conf"
rmrun test_project y
check "after fixing limine.conf a second run completes" bash -c "[[ $(cat "$W/rm.rc") == 0 && ! -e '$H/top/@test_project' && ! -e '$H/boot/side-roots' ]]"

# ---- S25 rollback removes the removal script too ----------------------------------------------------------------
scenario "S25 failed creation leaves no removal script"
build_world; make_script
mkdir "$R/etc/systemd/system/snapper-timeline.timer"
run_script "$W/out" "$ANS"
check "failed" test "$(rc "$W/out")" != 0
check "no records, no removal script" bash -c "! ls '$R/var/lib/side-roots'/test_project.* >/dev/null 2>&1"

# ---- S26 removal pre-checks: nothing is changed when one of them fails ---------------------------------------
scenario "S26 removal script: pre-checks run before anything is changed"
build_world; make_script
run_script "$W/out" "$ANS"
D=$R/var/lib/side-roots
intact() { bash -c "[[ -f '$H/boot/side-roots/test_project/vmlinuz' && -d '$H/top/@test_project' && -f '$D/test_project.info' && -f '$D/test_project.remove.sh' ]] && grep -qx '# BEGIN side-root:test_project' '$H/boot/limine.conf'"; }
check "ESP uuid recorded in the removal script" has "$D/test_project.remove.sh" '^ESP_UUID=ABCD-1234$'
FAKE_NESTED=1 rmrun test_project y
check "nested subvolume: refused" test "$(cat "$W/rm.rc")" != 0
has "$W/rm.out" 'Nested subvolumes exist'
has "$W/rm.out" 'Nothing was changed'
check "nested subvolume: entry, boot files, subvolume and records all still there" intact
FAKE_ESP_UNMOUNTED=1 rmrun test_project y
check "boot partition not mounted: refused" test "$(cat "$W/rm.rc")" != 0
has "$W/rm.out" 'is not a mounted partition'
check "boot partition not mounted: everything still there" intact
FAKE_ESP_UUID=DEAD-BEEF rmrun test_project y
check "wrong partition mounted at the boot path: refused" test "$(cat "$W/rm.rc")" != 0
has "$W/rm.out" 'is not the one recorded at creation'
check "wrong partition: everything still there" intact
FAKE_SUBVOL_MOUNTED=1 rmrun test_project y
check "subvolume mounted somewhere: refused" test "$(cat "$W/rm.rc")" != 0
has "$W/rm.out" 'is mounted somewhere'
check "subvolume mounted: everything still there" intact
rmrun test_project n
check "answer n after the checks: still nothing changed" intact
rmrun test_project y
check "all checks fine: removal completes" bash -c "[[ $(cat "$W/rm.rc") == 0 && ! -e '$H/top/@test_project' && ! -e '$H/boot/side-roots' ]]"

# ---- S27 removal: markers in the wrong order ------------------------------------------------------------------
scenario "S27 removal script: markers in the wrong order are refused before anything changes"
build_world; make_script
run_script "$W/out1" "$ANS"
run_script "$W/out2" $'test_two\ny\ny\ny'
D=$R/var/lib/side-roots
swap_markers() {         # moves test_project's END marker to just above its BEGIN marker
  python3 - "$H/boot/limine.conf" <<'PY'
import sys; p = sys.argv[1]; L = open(p).read().split('\n')
end = L.pop(L.index('# END side-root:test_project'))
L.insert(L.index('# BEGIN side-root:test_project'), end)
open(p, 'w').write('\n'.join(L))
PY
}
rm_paused() {            # rm_paused <name> <command>: runs the removal script, runs <command> while its question is open, then answers y
  local fifo=$W/rm.fifo pid
  rm -f "$fifo"; mkfifo "$fifo"; : > "$W/rm.out"
  ( H=$H FAKE_FSROOT=/@ PATH="$H/stubs:$PATH" bash "$D/$1.remove.sh" > "$W/rm.out" 2>&1 < "$fifo"; echo $? > "$W/rm.rc" ) &
  pid=$!
  exec 7>"$fifo"
  for _ in $(seq 100); do grep -q 'shared mounts are not touched' "$W/rm.out" && break; sleep 0.1; done
  eval "$2"
  ( echo y >&7 ) 2>/dev/null || true; exec 7>&-   # the script may already have exited
  wait "$pid"
}
check "removal script records pacman's lock path" has "$D/test_project.remove.sh" '^PACMAN_LOCK=.*/var/lib/pacman/db\.lck$'
cp "$H/boot/limine.conf" "$W/limine.ok"
swap_markers; cp "$H/boot/limine.conf" "$W/limine.swapped"
rmrun test_project y
check "wrong order: refused" test "$(cat "$W/rm.rc")" != 0
check "wrong order: message names the problem" has "$W/rm.out" 'end marker \(line [0-9]+\) comes before the begin marker'
check "wrong order: limine.conf unchanged, other side root's entry kept" cmp -s "$H/boot/limine.conf" "$W/limine.swapped"
check "wrong order: boot files, subvolume and records kept" intact
cp "$W/limine.ok" "$H/boot/limine.conf"
rm_paused test_project 'swap_markers; cp "$H/boot/limine.conf" "$W/limine.swapped"'
check "order broken while the question is open: refused" test "$(cat "$W/rm.rc")" != 0
check "order broken while the question is open: limine.conf not replaced" cmp -s "$H/boot/limine.conf" "$W/limine.swapped"
check "order broken while the question is open: everything else kept" intact
cp "$W/limine.ok" "$H/boot/limine.conf"
rmrun test_project y
check "order fixed: removal completes" bash -c "[[ $(cat "$W/rm.rc") == 0 && ! -e '$H/top/@test_project' && ! -e '$H/boot/side-roots/test_project' ]]"
check "order fixed: exactly the block's lines removed, test_two's entry intact" bash -c "diff '$W/limine.ok' '$H/boot/limine.conf' | grep '^<' | grep -q 'side-root:test_project' && ! diff '$W/limine.ok' '$H/boot/limine.conf' | grep -q '^>' && grep -qx '# BEGIN side-root:test_two' '$H/boot/limine.conf' && grep -qx '# END side-root:test_two' '$H/boot/limine.conf'"

# ---- S28 removal: pacman running ------------------------------------------------------------------------------
scenario "S28 removal script: refused while pacman's lock exists"
build_world; make_script
run_script "$W/out" "$ANS"
D=$R/var/lib/side-roots
cp "$H/boot/limine.conf" "$W/limine.ok"
touch "$R/var/lib/pacman/db.lck"
rmrun test_project y
check "lock present: refused" test "$(cat "$W/rm.rc")" != 0
check "lock present: message names pacman" has "$W/rm.out" 'pacman is running or left a lock'
check "lock present: nothing changed" bash -c "cmp -s '$W/limine.ok' '$H/boot/limine.conf'" 
check "lock present: boot files, subvolume and records kept" intact
rm -f "$R/var/lib/pacman/db.lck"
rm_paused test_project 'touch "$R/var/lib/pacman/db.lck"'
check "lock appears while the question is open: refused" test "$(cat "$W/rm.rc")" != 0
check "lock appears while the question is open: nothing changed" bash -c "cmp -s '$W/limine.ok' '$H/boot/limine.conf'"
check "lock appears while the question is open: everything else kept" intact
rm -f "$R/var/lib/pacman/db.lck"
rmrun test_project y
check "lock gone: removal completes" bash -c "[[ $(cat "$W/rm.rc") == 0 && ! -e '$H/top/@test_project' && ! -e '$H/boot/side-roots' ]]"

# ---- S29 removal: closed input cancels cleanly; the notes' manual marker check is unambiguous -------------------------
scenario "S29 removal script: closed input cancels cleanly; notes word the marker check clearly"
build_world; make_script
run_script "$W/out" "$ANS"
D=$R/var/lib/side-roots
cp "$H/boot/limine.conf" "$W/limine.ok"
H=$H FAKE_FSROOT=/@ PATH="$H/stubs:$PATH" bash "$D/test_project.remove.sh" > "$W/rm.out" 2>&1 < /dev/null; echo $? > "$W/rm.rc"
check "closed input: exit 0" test "$(cat "$W/rm.rc")" = 0
check "closed input: says it was cancelled" has "$W/rm.out" 'Cancelled, nothing was changed'
check "closed input: nothing changed" bash -c "cmp -s '$W/limine.ok' '$H/boot/limine.conf'"
check "closed input: everything kept, no temporary mount directory left" bash -c "[[ -f '$H/boot/side-roots/test_project/vmlinuz' && -d '$H/top/@test_project' && -f '$D/test_project.info' ]] && ! ls /tmp/side-root-top.* >/dev/null 2>&1"
check "notes: marker check says BEGIN first, smaller line number" has "$D/test_project.notes" 'BEGIN line first \(the smaller line number\)'
check "notes: tells the reader not to run the sed otherwise" has "$D/test_project.notes" 'do NOT run the sed below'
check "notes: the ambiguous wording is gone" hasnt "$D/test_project.notes" 'lower line'
check "notes: the printed grep prints exactly two lines, BEGIN first" bash -c "[[ \$(grep -nxF -e '# BEGIN side-root:test_project' -e '# END side-root:test_project' '$H/boot/limine.conf' | cut -d: -f2- | tr '\n' '|') == '# BEGIN side-root:test_project|# END side-root:test_project|' ]]"

# ---- S30 creation: an orphan END marker is refused like a BEGIN marker ----------------------------------------------
scenario "S30 creation refuses a leftover END marker of the same name"
build_world; make_script
printf '\n# END side-root:test_project\n' >> "$H/boot/limine.conf"
cp "$H/boot/limine.conf" "$W/limine.orphan"
run_script "$W/out" "$ANS"
check "orphan END marker: refused" test "$(rc "$W/out")" != 0
check "orphan END marker: message names the marker" has "$W/out" 'already contains a BEGIN or END marker'
check "orphan END marker: nothing created or changed" bash -c "cmp -s '$W/limine.orphan' '$H/boot/limine.conf' && [[ ! -e '$H/top/@test_project' && ! -e '$H/boot/side-roots' && ! -e '$R/var/lib/side-roots' && ! -e '$H/boot/limine.conf.pre-side-root-test_project' ]]"
cp "$W/limine.orphan" "$W/limine.keep"
sed -i '/^# END side-root:test_project$/d' "$H/boot/limine.conf"
printf '\n# BEGIN side-root:test_project\n' >> "$H/boot/limine.conf"
run_script "$W/out" "$ANS"
check "orphan BEGIN marker: still refused" test "$(rc "$W/out")" != 0
has "$W/out" 'already contains a BEGIN or END marker'
sed -i '/^# BEGIN side-root:test_project$/d' "$H/boot/limine.conf"
run_script "$W/out" "$ANS"
check "no marker: creation works" test "$(rc "$W/out")" = 0

# ---- S31 removal: an entry added while the question is open -------------------------------------------------------
scenario "S31 removal script: an entry that starts using the boot files while the question is open"
build_world; make_script
run_script "$W/out" "$ANS"
D=$R/var/lib/side-roots
rm -f /tmp/side-root-remove.*
add_manual() { printf '\n//manual-entry\n    protocol: linux\n    kernel_path: boot():/side-roots/test_project/vmlinuz\n' >> "$H/boot/limine.conf"; cp "$H/boot/limine.conf" "$W/limine.manual"; }
rm_paused test_project 'add_manual'
check "entry added during the question: refused" test "$(cat "$W/rm.rc")" != 0
check "entry added during the question: message" has "$W/rm.out" 'STOP: another Limine entry now uses the boot files'
check "entry added during the question: says nothing was changed" has "$W/rm.out" 'Nothing was changed'
check "entry added during the question: limine.conf untouched" cmp -s "$H/boot/limine.conf" "$W/limine.manual"
check "entry added during the question: boot files, subvolume, records and own block kept" intact
check "no temporary file left behind after the refusal" bash -c "! ls /tmp/side-root-remove.* >/dev/null 2>&1"
sed -i '/manual-entry/,$d' "$H/boot/limine.conf"
rmrun test_project y
check "after fixing limine.conf the removal completes" bash -c "[[ $(cat "$W/rm.rc") == 0 && ! -e '$H/top/@test_project' && ! -e '$H/boot/side-roots' ]]"
check "no temporary file left behind after a normal removal" bash -c "! ls /tmp/side-root-remove.* >/dev/null 2>&1"

# ---- S32 @_backup_* subvolumes: an informational note, never a question -------------------------------------
scenario "S32 existing @_backup_* subvolumes only produce a note"
build_world; make_script
run_script "$W/out" $'test_project\ny\ny' --check
check "no @_backup_* subvolume: no note" hasnt "$W/out" '@_backup_'
build_world; make_script
mkdir "$H/top/@_backup_2026-12-16T20:46:25.829Z"
run_script "$W/out" "$ANS"
check "one backup: run completes without a question" test "$(rc "$W/out")" = 0
check "one backup: side root created" test -d "$H/top/@test_project"
check "one backup: note names it" has "$W/out" 'Note: 1 @_backup_\* subvolume\(s\) exist: @_backup_2026-12-16T20:46:25.829Z'
check "one backup: says the script does not touch it" has "$W/out" 'does not touch them'
check "one backup: no old 'obsolete' wording, no question" hasnt "$W/out" 'obsolete|Continue with these'
check "one backup: no cleanup hint" hasnt "$W/out" 'You have [0-9]+ of them'
check "one backup: still there afterwards" test -d "$H/top/@_backup_2026-12-16T20:46:25.829Z"
build_world; make_script
mkdir "$H/top/@_backup_2026-12-01T10:00:00.000Z" "$H/top/@_backup_2026-12-05T10:00:00.000Z" "$H/top/@_backup_2026-12-16T20:46:25.829Z"
run_script "$W/out" $'test_project\ny\ny' --check
check "three backups: --check completes" test "$(rc "$W/out")" = 0
check "three backups: cleanup hint with the count" has "$W/out" 'You have 3 of them'

# ---- S33 a differently written path still counts as a reference to the boot files (FAT is case-insensitive) ----
scenario "S33 removal stops when another entry references the boot files in different letter case"
build_world; make_script
run_script "$W/out" "$ANS"
D=$R/var/lib/side-roots
printf '\n//manual-entry\n    protocol: linux\n    kernel_path: boot():/Side-Roots/TEST_PROJECT/vmlinuz\n' >> "$H/boot/limine.conf"
rmrun test_project y
check "different case: refused" test "$(cat "$W/rm.rc")" != 0
has "$W/rm.out" 'STOP: another Limine entry still uses'
check "different case: boot files, subvolume, records and own block kept" bash -c "[[ -f '$H/boot/side-roots/test_project/vmlinuz' && -d '$H/top/@test_project' && -f '$D/test_project.info' ]] && grep -qx '# BEGIN side-root:test_project' '$H/boot/limine.conf'"
sed -i '/manual-entry/,$d' "$H/boot/limine.conf"
rmrun test_project y
check "different case: after fixing limine.conf the removal completes" bash -c "[[ $(cat "$W/rm.rc") == 0 && ! -e '$H/top/@test_project' && ! -e '$H/boot/side-roots' ]]"

echo
echo "=== passed: $PASS  failed: $FAIL"
[[ $FAIL -eq 0 ]]
