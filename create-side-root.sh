#!/usr/bin/env bash
#
# create-side-root.sh  (v20.3.2)
#
# For CachyOS with a btrfs root (@), Limine and a separate ESP/boot partition.
#
# Creates a bootable, writable snapshot of the root subvolume (@) named @<name>
# with its own Limine boot entry. Removal is never automatic: the steps are printed at the
# end and saved in /var/lib/side-roots/<name>.notes, and a ready-made script,
# /var/lib/side-roots/<name>.remove.sh, does them for you when YOU run it (it asks first).
#
# The side root runs a FROZEN kernel and is designed to keep its boot files
# separate from those of the main system:
#   - boot files referenced by the cloned entry are copied to
#     <ESP>/side-roots/<name>/ and the new entry boots those copies
#   - kernel-related packages are put on IgnorePkg inside the side root
#   - the real ESP is omitted from the side root's fstab, and the systemd .mount/.automount
#     units for its mount point and for /efi, /boot and /boot/efi are masked there (systemd's
#     gpt-auto-generator can mount the ESP by itself once its fstab line is gone). This is not
#     a security boundary against a privileged administrator or a custom service that mounts
#     the ESP manually
#   - with SEPARATE_LOGS=1 the side root gets its own /var/log instead of sharing the main
#     system's log subvolume; its logs are deleted together with it
#
# Usage:   sudo ./create-side-root.sh [--check]
#   --check   ask the questions and run ALL sanity checks, change nothing
#             (it only mounts the btrfs top level temporarily)
#
# While it creates the side root the script holds pacman's lock (db.lck) and releases
# it on exit. If the script is killed with SIGKILL, remove /var/lib/pacman/db.lck by hand,
# and unmount/remove the temporary directory /tmp/side-root-top.* if it is still there.
#
# Known limits:
#   - The pacman lock is taken only after the preflight and your confirmation, not during it. The
#     script re-checks the kernel and package state once it holds the lock; between the two you
#     must not run package or bootloader operations (that is what the maintenance-window
#     questions are for).
#   - limine.conf is checked against its backup right before it is replaced, but nothing stops
#     another writer in that last instant; no lock exists that all Limine tools honour.
#   - If Snapper creates the restore point but fails before printing its number, a rollback cannot
#     delete it; it is only an extra snapshot and can be removed by hand with snapper.
#
set -Eeuo pipefail
umask 077
# The script parses the output of pacman, btrfs, snapper and others; force untranslated messages
# (a Polish pacman says "Żaden pakiet nie jest właścicielem" instead of "No package owns").
export LC_ALL=C

# ---- settings ---------------------------------------------------------------
MIN_FREE_GIB=8            # required "Free (estimated)" on the root filesystem
MIN_UNALLOC_GIB=2         # required unallocated space on the root filesystem
MAX_OLD_BACKUPS=2         # add a hint to clean up when more @_backup_* subvolumes than this exist (informational only)
ESP_MARGIN_MIB=100        # free space to keep on the ESP after copying the boot files
ESP_WARN_PERCENT=80       # warn if the ESP would be fuller than this after copying (limine-snapper-sync stops adding entries at about 85%)
SEPARATE_LOGS=1           # 1: the side root gets its own, empty /var/log (deleted with it); 0: it shares the main system's log mount
LOG_DIR=/var/log
SNAPPER_CONFIG=root
STATE_DIR=/var/lib/side-roots
ESP_SUBDIR=side-roots     # <ESP>/<ESP_SUBDIR>/<name>/ holds the frozen boot files
# Installed packages matching this regex are frozen together with the kernel
# packages. This is a conservative supplement; review DKMS/out-of-tree modules
# and hardware-specific dependencies. Set to '' to switch extra matching off.
FREEZE_EXTRA_REGEX='^(lib32-)?nvidia(-.*)?$|^opencl-nvidia(-.*)?$|^dkms$|^.*-dkms$'
# Units masked inside the side root (masking a unit that does not exist is harmless);
# the mount/automount units of the ESP mount points below are added dynamically.
MASK_UNITS=(snapper-timeline.timer snapper-cleanup.timer snapper-boot.timer
            limine-snapper-sync.service limine-snapper-watcher.service)
# systemd-gpt-auto-generator can mount the ESP on its own (usually at /efi) once its fstab line is
# gone, so the mount units of these points are masked too. A point that has its own line in the
# side root's fstab is left alone.
ESP_EXTRA_MOUNT_POINTS=(/efi /boot /boot/efi)
FSTAB=/etc/fstab
PACMAN_CONF=/etc/pacman.conf
MODULES_DIR=/usr/lib/modules
PACMAN_LOCK=/var/lib/pacman/db.lck
LIMINE_CANDIDATES=(
  /boot/limine.conf /efi/limine.conf /boot/efi/limine.conf
  /boot/limine/limine.conf /boot/EFI/limine/limine.conf /boot/EFI/BOOT/limine.conf
)
# -----------------------------------------------------------------------------

die()  { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARN:  $*" >&2; }
info() { echo "==> $*"; }
ask_yes() { local a; read -r -p "$1 [y/N] " a || true; [[ "$a" =~ ^[Yy]$ ]]; }

CHECK_ONLY=0
if [[ "${1:-}" == "--check" && $# -eq 1 ]]; then CHECK_ONLY=1
elif (( $# > 0 )); then die "Usage: $0 [--check]"
fi
SCRIPT_LOCK=/run/lock/create-side-root.lock
[[ "$SEPARATE_LOGS" == 0 || "$SEPARATE_LOGS" == 1 ]] || die "Setting SEPARATE_LOGS must be 0 or 1."

NAME="" SUBVOL="" DEV="" FS_UUID="" NOTES_FILE="" FSROOT="" KVER="" PKGBASE="" TOPDIR=""
LIMINE_CONF="" ESP_MNT="" COPY_DIR="" COPY_DIR_CREATED="" ESP_PARENT_CREATED="" LIMINE_BAK="" LIMINE_MODIFIED="" LOCK_HELD="" CREATED_SUBVOL=""
SNAP_NUM="" ENTRY="" RECORDS_WRITTEN="" STATE_DIR_CREATED="" COPY_TMP="" LIMINE_TMP="" KEEP_BOOT_ARTIFACTS="" KEEP_RECORDS="" HAVE_SNAPPER=0 FINISHED=0
SRC_FILES=() DST_NAMES=() HASHES=() SIZES=() SRC_DIGESTS=() FROZEN=()
KPKG_VER="" ADD_STR="" LOG_MOUNT_DROPPED=0 SHARED_MOUNTS_TXT="" MASK_POINTS_TXT="" ESP_PCT_AFTER="?"
MASK_MOUNT_POINTS=() MASK_ALL=()

# Limine boot-file hash fragments are hexadecimal BLAKE2b digests. GNU b2sum
# accepts digest lengths from 8 to 512 bits in 8-bit increments, so a valid
# hexadecimal representation must contain 2..128 characters and an even
# number of characters. Normalize to lowercase because b2sum prints lowercase.
validate_blake2_hash() {
  local hash=$1
  [[ "$hash" =~ ^[[:xdigit:]]+$ ]] || die "Invalid non-hexadecimal BLAKE2b hash in $LIMINE_CONF."
  (( ${#hash} >= 2 && ${#hash} <= 128 && ${#hash} % 2 == 0 )) \
    || die "Invalid BLAKE2b hash length in $LIMINE_CONF (expected 2..128 hex characters, an even number)."
}

# Rewritten files replace originals via "new file + mv"; under umask 077 they would end up
# 0600 and unreadable for normal users (pacman.conf, fstab). Copy mode and owner back.
keep_attrs_soft() {   # keep_attrs_soft <reference-file> <new-file>: for files on the boot partition
  # FAT-like filesystems store no Unix owner/mode (the mount options decide), so nothing is copied
  # there. On any other filesystem a failure to copy the attributes is reported.
  local fst
  fst=$(stat -f -c %T -- "$1" 2>/dev/null || true)
  case "$fst" in
    msdos|vfat|fat|exfat|fuseblk) return 0 ;;
  esac
  # shellcheck disable=SC2015  # intended: warn if either command fails
  chmod --reference="$1" -- "$2" 2>/dev/null && chown --reference="$1" -- "$2" 2>/dev/null \
    || warn "Could not copy mode/owner from $1 to $2 (filesystem type: ${fst:-unknown}); check the permissions of $1 afterwards."
}
keep_attrs() {   # keep_attrs <reference-file> <new-file>
  # shellcheck disable=SC2015  # intended: die if either command fails
  chmod --reference="$1" -- "$2" && chown --reference="$1" -- "$2" \
    || die "Could not copy permissions from $1 to $2."
}

# limine-snapper-sync rewrites the Snapshots section of limine.conf shortly after a new
# Snapper snapshot appears. Wait until the file has stopped changing before relying on it.
wait_limine_settled() {
  local prev cur stable=0 i
  prev=$(b2sum -- "$LIMINE_CONF" | cut -d' ' -f1)
  for (( i = 0; i < 20; i++ )); do
    sleep 1
    cur=$(b2sum -- "$LIMINE_CONF" | cut -d' ' -f1)
    if [[ "$cur" == "$prev" ]]; then stable=$((stable + 1)); else stable=0; prev=$cur; fi
    if (( stable >= 3 )); then return 0; fi
  done
  warn "limine.conf kept changing for 20 s after the Snapper restore point; continuing."
}

remove_our_limine_entry() {
  local begin="# BEGIN side-root:$NAME" end="# END side-root:$NAME" tmp actual
  [[ -f "$LIMINE_CONF" && -n "$ENTRY" ]] || return 1
  if ! grep -qxF -- "$begin" "$LIMINE_CONF" && ! grep -qxF -- "$end" "$LIMINE_CONF"; then
    return 0                                  # our block never made it into the file
  fi
  actual=$(awk -v b="$begin" -v e="$end" '
    $0 == b { inside=1; starts++; print; next }
    $0 == e && inside { print; inside=0; ends++; next }
    inside { print }
    END { if (inside || starts != 1 || ends != 1) exit 2 }
  ' "$LIMINE_CONF") || return 1
  [[ "$actual" == "$ENTRY" ]] || return 1
  tmp=$(mktemp "${LIMINE_CONF}.rollback.XXXXXX") || return 1
  if ! awk -v b="$begin" -v e="$end" '
    $0 == b { inside=1; starts++; next }
    $0 == e && inside { inside=0; ends++; next }
    !inside { print }
    END { if (inside || starts != 1 || ends != 1) exit 2 }
  ' "$LIMINE_CONF" > "$tmp"; then
    rm -f -- "$tmp"; return 1
  fi
  keep_attrs_soft "$LIMINE_CONF" "$tmp"
  mv -f -- "$tmp" "$LIMINE_CONF" || { rm -f -- "$tmp"; return 1; }
  sync
}

rollback() {
  set +e
  [[ -n "$LIMINE_BAK$CREATED_SUBVOL$SNAP_NUM$RECORDS_WRITTEN$COPY_DIR_CREATED$ESP_PARENT_CREATED$STATE_DIR_CREATED$COPY_TMP$LIMINE_TMP" ]] || return 0
  echo "Rolling back what this run changed..." >&2
  [[ -z "$COPY_TMP" ]] || rm -f -- "$COPY_TMP"
  [[ -z "$LIMINE_TMP" ]] || rm -f -- "$LIMINE_TMP"
  if [[ -n "$LIMINE_MODIFIED" ]]; then
    if remove_our_limine_entry; then
      rm -f -- "$LIMINE_BAK"
    else
      KEEP_BOOT_ARTIFACTS=1
      warn "Could not safely remove this run's Limine block. Preserving the side-root subvolume, copied boot files, records and backup for manual recovery."
    fi
  elif [[ -n "$LIMINE_BAK" && -f "$LIMINE_BAK" ]]; then
    rm -f -- "$LIMINE_BAK" || warn "Could not remove incomplete Limine backup $LIMINE_BAK"
  fi
  if [[ -z "$KEEP_BOOT_ARTIFACTS" && -n "$COPY_DIR_CREATED" && -n "$COPY_DIR" ]]; then
    rm -rf -- "$COPY_DIR" || { warn "Could not remove $COPY_DIR; preserving recovery records."; KEEP_RECORDS=1; }
  fi
  if [[ -n "$ESP_PARENT_CREATED" && -n "$ESP_MNT" ]]; then
    rmdir -- "$ESP_MNT/$ESP_SUBDIR" 2>/dev/null || true
  fi
  if [[ -n "$KEEP_BOOT_ARTIFACTS" ]]; then
    : # Keep the root and records while a possibly-referenced Limine entry remains.
  elif [[ -n "$CREATED_SUBVOL" && -d "$CREATED_SUBVOL" ]]; then
    if grep -q . < <(btrfs subvolume list -o "$CREATED_SUBVOL" 2>/dev/null); then
      warn "Nested subvolumes exist below $CREATED_SUBVOL; leaving it for manual, child-first cleanup."
      KEEP_RECORDS=1
    elif ! btrfs subvolume delete "$CREATED_SUBVOL"; then
      warn "Could not delete created subvolume $CREATED_SUBVOL; preserving recovery records."
      KEEP_RECORDS=1
    fi
  fi
  if [[ -n "$SNAP_NUM" ]]; then
    snapper -c "$SNAPPER_CONFIG" delete "$SNAP_NUM" || warn "Could not delete Snapper restore point $SNAP_NUM"
  fi
  if [[ -n "$RECORDS_WRITTEN" && -z "$KEEP_BOOT_ARTIFACTS" && -z "$KEEP_RECORDS" ]]; then rm -f -- "$STATE_DIR/$NAME.info" "$STATE_DIR/$NAME.limine" "$NOTES_FILE" "$STATE_DIR/$NAME.remove.sh"; fi
  if [[ -n "$STATE_DIR_CREATED" && -z "$KEEP_BOOT_ARTIFACTS" && -z "$KEEP_RECORDS" ]]; then rmdir -- "$STATE_DIR" 2>/dev/null || true; fi
}

on_exit() {
  local rc=$?
  set +e
  if (( rc != 0 && FINISHED == 0 )); then rollback; fi
  if [[ -n "$LOCK_HELD" ]]; then rm -f -- "$PACMAN_LOCK"; fi
  if [[ -n "$TOPDIR" ]] && mountpoint -q "$TOPDIR"; then
    if ! umount "$TOPDIR"; then
      warn "Could not unmount temporary Btrfs top-level mount $TOPDIR; unmount it manually."
      (( rc != 0 )) || rc=1
    fi
  fi
  if [[ -n "$TOPDIR" && -d "$TOPDIR" ]] && ! mountpoint -q "$TOPDIR"; then
    if ! rmdir "$TOPDIR" 2>/dev/null; then
      warn "Could not remove temporary mount directory $TOPDIR."
      (( rc != 0 )) || rc=1
    fi
  fi
  exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT TERM

# ---- 0. prerequisites ---------------------------------------------------------
[[ $EUID -eq 0 ]] || die "Run as root (sudo)."
command -v flock >/dev/null || die "Missing command: flock."
exec 9>"$SCRIPT_LOCK"
flock -n 9 || die "Another create-side-root.sh instance is running."
for c in btrfs findmnt awk sed grep mount umount mountpoint sync uname mktemp find systemctl \
         pacman pacman-conf b2sum stat df cmp cp sort readlink cut tr wc tail date flock lsblk blkid \
         systemd-escape xargs dirname head; do
  command -v "$c" >/dev/null || die "Missing command: $c"
done

# ---- 1. questions --------------------------------------------------------------
echo "Create a bootable side root (writable snapshot of @) with its own Limine entry."
echo
read -r -p "Name for the side root (a-z, 0-9, - or _ ; e.g. test_project): " NAME
[[ "$NAME" =~ ^[a-z0-9][a-z0-9_-]{0,30}$ ]] || die "Invalid name (use a-z 0-9 - _, max 31 chars, start with letter/digit)."
[[ "$NAME" != backup* ]] || die "Name must not start with 'backup' (the cleanup timer matches @_backup_*)."
SUBVOL="@$NAME"
NOTES_FILE="$STATE_DIR/$NAME.notes"

ask_yes "Are you booted in the main system (@) and is it fully updated (kernel too)?" \
  || { echo "Update and reboot into the main system first."; exit 0; }
ask_yes "Are all pacman and bootloader-update operations stopped, and will you keep them stopped until this script finishes? (pacman's lock is taken just before the changes start and released when the script ends)" \
  || { echo "Run this only in a quiescent maintenance window."; exit 0; }

# ---- 2. sanity checks (nothing is changed here) -------------------------------------
info "Running sanity checks"

[[ "$(findmnt -no FSTYPE /)" == "btrfs" ]] || die "Root is not btrfs."
FSROOT=$(findmnt -no FSROOT /)
[[ "$FSROOT" == "/@" ]] || die "Running root subvolume is '$FSROOT', expected '/@'. Boot the main system first."
DEV=$(findmnt -no SOURCE / | sed 's/\[.*\]//')
[[ -b "$DEV" ]] || die "Cannot determine root block device (got '$DEV')."
FS_UUID=$(findmnt -no UUID / 2>/dev/null || true)
if [[ -z "$FS_UUID" ]] && command -v blkid >/dev/null; then FS_UUID=$(blkid -s UUID -o value "$DEV" 2>/dev/null || true); fi
[[ -n "$FS_UUID" ]] || die "Cannot determine the filesystem UUID of $DEV."

[[ ! -e "$PACMAN_LOCK" ]] || die "pacman is running or left a lock ($PACMAN_LOCK)."

KVER=$(uname -r)
[[ -d "$MODULES_DIR/$KVER" ]] || die "Modules for running kernel $KVER are missing: a kernel update is pending a reboot. Reboot first."
[[ -f "$MODULES_DIR/$KVER/pkgbase" ]] || die "Cannot identify the kernel package ($MODULES_DIR/$KVER/pkgbase is missing)."
PKGBASE=$(<"$MODULES_DIR/$KVER/pkgbase")
pacman -Qq "$PKGBASE" >/dev/null 2>&1 || die "Kernel package '$PKGBASE' is not installed; cannot freeze it."
grep -qE '^\[options\]' "$PACMAN_CONF" || die "No [options] section in $PACMAN_CONF."
EXISTING_IGNORE=$(pacman-conf --config "$PACMAN_CONF" IgnorePkg) \
  || die "pacman-conf could not parse the current $PACMAN_CONF; refusing to alter package-ignore settings."

# packages to freeze in the side root: the kernel package(s) and everything built for them.
# Include packages that actually own files in this kernel's module tree, plus
# known DKMS-style names and the administrator's existing IgnorePkg entries.
compute_frozen() {   # prints the package names to freeze, one per line, sorted
  local existing
  existing=$(pacman-conf --config "$PACMAN_CONF" IgnorePkg) || return 1
  {
    pacman -Qq | awk -v b="$PKGBASE" '$0 == b || $0 == b "-headers"'
    find "$MODULES_DIR/$KVER" -type f -print0 \
      | xargs -0 -r pacman -Qqo -- 2>>"${OWNER_ERR:-/dev/null}" || true
    if [[ -n "$FREEZE_EXTRA_REGEX" ]]; then pacman -Qq | grep -E "$FREEZE_EXTRA_REGEX" || true; fi
    printf '%s\n' "$existing" | tr '[:space:]' '\n' | sed '/^$/d'
  } | sort -u
}
KPKG_VER=$(pacman -Q "$PKGBASE") || die "Cannot read the version of kernel package '$PKGBASE'."
OWNER_ERR=$(mktemp /tmp/side-root-owners.XXXXXX) || die "Cannot create a temporary file."
mapfile -t FROZEN < <(compute_frozen)
# "No package owns <file>" is normal (generated files such as modules.dep); anything else
# means pacman could not look up some module files and the list may be incomplete.
OWNER_PROBLEMS=$(grep -v 'No package owns' "$OWNER_ERR" || true)
rm -f -- "$OWNER_ERR"; unset OWNER_ERR
if [[ -n "$OWNER_PROBLEMS" ]]; then
  warn "pacman reported problems while looking up the owners of the kernel module files; the list of frozen packages may be incomplete. First lines: $(head -n 3 <<<"$OWNER_PROBLEMS" | tr '\n' ' ')"
fi
grep -qx "$PKGBASE" < <(printf '%s\n' "${FROZEN[@]}") || die "Could not build the list of packages to freeze."
FROZEN_STR=$(printf '%s ' "${FROZEN[@]}"); FROZEN_STR=${FROZEN_STR% }

TOPDIR=$(mktemp -d /tmp/side-root-top.XXXXXX)
mount -o subvolid=5 "$DEV" "$TOPDIR" || die "Cannot mount the btrfs top level."
[[ -d "$TOPDIR/@" ]] || die "Top level has no @ subvolume."
[[ ! -e "$TOPDIR/$SUBVOL" ]] || die "$SUBVOL already exists."
for existing in "$STATE_DIR/$NAME.info" "$STATE_DIR/$NAME.limine" "$STATE_DIR/$NAME.notes" "$STATE_DIR/$NAME.remove.sh"; do
  [[ ! -e "$existing" ]] || die "Refusing to overwrite existing file: $existing"
done

USAGE=$(btrfs filesystem usage -b /)
usage_val() { awk -v key="$1" 'index($0, key) { sub(/^[^:]*:[[:space:]]*/, ""); print $1; exit }' <<<"$USAGE"; }
FREE_B=$(usage_val "Free (estimated):")
UNALLOC_B=$(usage_val "Device unallocated:")
[[ "$FREE_B" =~ ^[0-9]+$ && "$UNALLOC_B" =~ ^[0-9]+$ ]] || die "Cannot parse 'btrfs filesystem usage'."
(( FREE_B / 1073741824 >= MIN_FREE_GIB )) || die "Free space $((FREE_B / 1073741824)) GiB < required $MIN_FREE_GIB GiB."
(( UNALLOC_B / 1073741824 >= MIN_UNALLOC_GIB )) || die "Unallocated space $((UNALLOC_B / 1073741824)) GiB < required $MIN_UNALLOC_GIB GiB (run a balance first)."

mapfile -t OLD < <(find "$TOPDIR" -maxdepth 1 -name '@_backup_*' -printf '%f\n' | sort)
if (( ${#OLD[@]} > 0 )); then
  info "Note: ${#OLD[@]} @_backup_* subvolume(s) exist: ${OLD[*]}"
  echo "    These are usually left by a snapshot restore. This script does not touch them."
  echo "    They use disk space; delete them when you no longer need to go back to that state."
  (( ${#OLD[@]} <= MAX_OLD_BACKUPS )) || echo "    You have ${#OLD[@]} of them; consider deleting the ones you no longer need."
fi

if command -v snapper >/dev/null && grep -qw "$SNAPPER_CONFIG" < <(snapper list-configs 2>/dev/null); then HAVE_SNAPPER=1; fi

# ---- Limine config and the boot partition ----
for cfg in /etc/default/limine /etc/limine-entry-tool.conf; do
  if [[ -r "$cfg" ]]; then
    p=$(awk -F= '/^[[:space:]]*ESP_PATH=/ { v = $2; gsub(/["'\''[:space:]]/, "", v); print v }' "$cfg" | tail -n1)
    while [[ "$p" == */ ]]; do p=${p%/}; done        # ESP_PATH=/boot/ -> /boot
    if [[ -n "$p" ]]; then LIMINE_CANDIDATES=("$p/limine.conf" "${LIMINE_CANDIDATES[@]}"); break; fi
  fi
done
FOUND=()
declare -A SEEN=()
for f in "${LIMINE_CANDIDATES[@]}"; do
  if [[ -f "$f" ]]; then
    r=$(readlink -f -- "$f")                          # same file via two candidates counts once
    if [[ -z "${SEEN[$r]:-}" ]]; then SEEN[$r]=1; FOUND+=("$r"); fi
  fi
done
(( ${#FOUND[@]} > 0 )) || die "No limine.conf found in: ${LIMINE_CANDIDATES[*]}"
LIMINE_CONF="${FOUND[0]}"
[[ ! -e "$LIMINE_CONF.pre-side-root-$NAME" ]] || die "Refusing to overwrite existing backup: $LIMINE_CONF.pre-side-root-$NAME"
(( ${#FOUND[@]} == 1 )) || die "Several distinct limine.conf files were found (${FOUND[*]}); refusing to guess which one the firmware loads. Resolve the ambiguity first."
[[ -w "$LIMINE_CONF" ]] || die "$LIMINE_CONF is not writable."
if grep -qxF -e "# BEGIN side-root:$NAME" -e "# END side-root:$NAME" "$LIMINE_CONF"; then
  die "$LIMINE_CONF already contains a BEGIN or END marker for $NAME; resolve the existing or incomplete block first."
fi

ESP_MNT=$(findmnt -n -o TARGET -T "$(dirname "$LIMINE_CONF")" 2>/dev/null || true)
[[ -n "$ESP_MNT" && "$ESP_MNT" != "/" ]] || die "$LIMINE_CONF is not on a separate boot/ESP partition (unsupported)."
[[ "$ESP_MNT" != *[[:space:]]* && "$ESP_MNT" != *\\* ]] || die "ESP mountpoints containing whitespace or backslashes are not supported by this script."
ESP_MNT=$(readlink -f -- "$ESP_MNT")
ESP_UUID=$(findmnt -no UUID --mountpoint "$ESP_MNT" 2>/dev/null || true)
ESP_UUID=${ESP_UUID:-none}
grep -qx rw < <(findmnt -n -o OPTIONS "$ESP_MNT" | tr ',' '\n') || die "$ESP_MNT is mounted read-only."
COPY_DIR="$ESP_MNT/$ESP_SUBDIR/$NAME"
[[ ! -e "$COPY_DIR" ]] || die "$COPY_DIR already exists."

# fstab: exactly one btrfs root line and exactly one ESP line, which is removed
# from the side root. Alternate references to the same ESP are rejected below.
[[ -f "$FSTAB" ]] || die "$FSTAB not found."
ROOT_LINES=$(awk '$0 !~ /^[[:space:]]*#/ && $2 == "/" && $3 == "btrfs"' "$FSTAB" | wc -l)
(( ROOT_LINES == 1 )) || die "Expected exactly one btrfs '/' line in $FSTAB, found $ROOT_LINES."
ESP_LINES=$(awk -v m="$ESP_MNT" '$0 !~ /^[[:space:]]*#/ && $2 == m' "$FSTAB" | wc -l)
(( ESP_LINES == 1 )) || die "Expected exactly one $FSTAB line for $ESP_MNT (needed to keep the main ESP unmounted inside the side root), found $ESP_LINES."
# Fail closed if another fstab entry or active mount exposes this same ESP device.
ESP_MM=$(findmnt -n -o MAJ:MIN -T "$ESP_MNT")
[[ -n "$ESP_MM" ]] || die "Cannot identify the ESP block device."
# findmnt evaluates UUID, LABEL, PARTUUID and PARTLABEL using libmount/libblkid,
# avoiding a hand-maintained list of fstab source syntaxes.
ESP_REAL=$(readlink -f -- "$ESP_MNT")
FSTAB_EVALUATED=$(findmnt --fstab --evaluate --pairs --noheadings --output SOURCE,TARGET --tab-file "$FSTAB") \
  || die "findmnt could not evaluate $FSTAB; refusing to guess which entries refer to the ESP."
while IFS= read -r fstab_pair; do
  resolved_source=${fstab_pair#SOURCE=\"}
  resolved_source=${resolved_source%%\" TARGET=*}
  target=${fstab_pair##* TARGET=\"}
  target=${target%\"}
  printf -v resolved_source '%b' "$resolved_source"
  printf -v target '%b' "$target"
  [[ -n "$target" ]] || continue
  if [[ -z "$resolved_source" ]]; then
    [[ "$target" != "$ESP_MNT" ]] || die "Could not resolve the fstab source of the ESP entry for $ESP_MNT."
    warn "fstab source for '$target' cannot be resolved (device not present?); it cannot be the mounted ESP, continuing."
    continue
  fi
  resolved="$(readlink -f -- "$resolved_source" 2>/dev/null || true)"
  if [[ "$target" == "$ESP_MNT" ]]; then
    [[ -n "$resolved" && -b "$resolved" ]] || die "The fstab source for $ESP_MNT does not resolve to a block device."
    mm=$(lsblk -dn -o MAJ:MIN "$resolved" 2>/dev/null || true)
    [[ "$mm" == "$ESP_MM" ]] || die "The fstab source for $ESP_MNT does not match the currently mounted ESP device."
    continue
  fi
  if [[ -n "$resolved" && -b "$resolved" ]]; then
    mm=$(lsblk -dn -o MAJ:MIN "$resolved" 2>/dev/null || true)
    [[ "$mm" != "$ESP_MM" ]] || die "fstab mounts the ESP block device again at '$target'; refusing an alternate ESP exposure."
  elif [[ -e "$resolved_source" ]]; then
    resolved_path=$(readlink -f -- "$resolved_source" 2>/dev/null || true)
    [[ "$resolved_path" != "$ESP_REAL" && "$resolved_path" != "$ESP_REAL/"* ]] \
      || die "fstab exposes a path from the ESP again at '$target'; refusing an alternate ESP exposure."
  fi
done <<< "$FSTAB_EVALUATED"

while read -r target mm _; do
  [[ "$target" == "$ESP_MNT" ]] && continue
  [[ "$mm" != "$ESP_MM" ]] || die "ESP filesystem is also mounted at '$target'; refusing an alternate ESP exposure."
done < <(findmnt -rn -o TARGET,MAJ:MIN,OPTIONS)

rewrite_fstab() {   # stdin: fstab, stdout: root -> @NAME; omit the real ESP and (SEPARATE_LOGS=1) the log mount
  awk -v name="$NAME" -v esp="$ESP_MNT" -v logdir="$LOG_DIR" -v droplog="$SEPARATE_LOGS" '
    /^[[:space:]]*#/ || NF < 4 { print; next }
    $2 == esp { next }
    droplog == 1 && $2 == logdir { next }
    $2 == "/" && $3 == "btrfs" {
      n = split($4, o, ","); out = ""
      for (i = 1; i <= n; i++) {
        if (o[i] ~ /^subvolid=/) continue
        if (o[i] ~ /^subvol=/) o[i] = "subvol=/@" name
        out = out (out == "" ? "" : ",") o[i]
      }
      $4 = out; print $0; next
    }
    { print }'
}
fstab_ok() {        # stdin: rewritten fstab; the ESP mount (and with SEPARATE_LOGS=1 the log mount) must be absent
  awk -v name="$NAME" -v esp="$ESP_MNT" -v logdir="$LOG_DIR" -v droplog="$SEPARATE_LOGS" '
    $0 !~ /^[[:space:]]*#/ && $2 == "/" && $3 == "btrfs" {
      n = split($4, o, ","); sv = 0; good = 0
      for (i = 1; i <= n; i++) { if (o[i] ~ /^subvol=/) sv++; if (o[i] == "subvol=/@" name) good++ }
      if (sv == 1 && good == 1) r = 1; else bad = 1
    }
    $0 !~ /^[[:space:]]*#/ && $2 == esp { e = 1 }
    $0 !~ /^[[:space:]]*#/ && droplog == 1 && $2 == logdir { l = 1 }
    END { exit !(r && !bad && !e && !l) }'
}
rewrite_fstab < "$FSTAB" | fstab_ok \
  || die "Could not rewrite $FSTAB (root line needs a subvol= option; ESP and log mount lines must be removed)."
NEW_FSTAB=$(rewrite_fstab < "$FSTAB")
fstab_has_target() {   # is <mount point> mounted by a line of the side root's (rewritten) fstab?
  awk -v t="$1" '$0 !~ /^[[:space:]]*#/ && NF >= 4 && $2 == t { f = 1 } END { exit !f }' <<<"$NEW_FSTAB"
}

# Is the log directory a separate mount that the side root will not inherit?
if (( SEPARATE_LOGS == 1 )) \
   && awk -v t="$LOG_DIR" '$0 !~ /^[[:space:]]*#/ && NF >= 4 && $2 == t { f = 1 } END { exit !f }' "$FSTAB"; then
  LOG_MOUNT_DROPPED=1
  [[ -d "$LOG_DIR" ]] || die "$LOG_DIR does not exist; cannot copy its directory skeleton."
fi

# Mount points whose systemd units are masked in the side root: the ESP's own and the extra ones
# the gpt-auto-generator may use, unless the side root's fstab mounts something else there.
MASK_MOUNT_POINTS=("$ESP_MNT")
for p in "${ESP_EXTRA_MOUNT_POINTS[@]}"; do
  [[ "$p" != "$ESP_MNT" ]] || continue
  if fstab_has_target "$p"; then
    info "$p has its own line in the side root's fstab; its systemd mount units are not masked."
    continue
  fi
  MASK_MOUNT_POINTS+=("$p")
done
MASK_ALL=("${MASK_UNITS[@]}")
for p in "${MASK_MOUNT_POINTS[@]}"; do
  MASK_ALL+=("$(systemd-escape --path --suffix=mount "$p")" "$(systemd-escape --path --suffix=automount "$p")")
done
MASK_POINTS_TXT="${MASK_MOUNT_POINTS[*]}"

# What the side root shares with the main system: every other (non-tmpfs, non-swap) mount of the fstab.
SHARED_MOUNTS_TXT=$(awk '$0 !~ /^[[:space:]]*#/ && NF >= 4 && $2 != "/" && $2 != "none" && $3 != "tmpfs" && $3 != "swap" { printf "  %s  (%s)\n", $2, $3 }' <<<"$NEW_FSTAB")
SNAPSHOTS_SHARED=0
if fstab_has_target /.snapshots; then SNAPSHOTS_SHARED=1; fi

copy_log_skeleton() {   # directories only, with their owner and mode, from the main $LOG_DIR into the side root
  local mode uid gid rel root="$S$LOG_DIR" n_src n_dst
  [[ -d "$root" ]] || mkdir -p -- "$root" || return 1
  if [[ -n "$(ls -A -- "$root")" ]]; then
    warn "$root inside $SUBVOL already contains files (hidden by the log mount on the main system); they stay."
  fi
  while IFS=$'\t' read -r -d '' mode uid gid rel; do
    [[ -d "$root/$rel" ]] || mkdir -- "$root/$rel" || return 1
    chown "$uid:$gid" -- "$root/$rel" && chmod "$mode" -- "$root/$rel" || return 1
  done < <(find -P "$LOG_DIR" -xdev -type d -printf '%m\t%U\t%G\t%P\0')
  n_src=$(find -P "$LOG_DIR" -xdev -type d | wc -l)
  n_dst=$(find -P "$root" -type d | wc -l)
  (( n_dst >= n_src )) || return 1
}

# Find the entry for the running kernel whose command line selects plain @.
# This parser intentionally supports only flat Limine entries with simple
# key:value directives; unsupported syntax is rejected below rather than
# silently normalized or partially copied.
select_entry() {   # prints the entry block of the running kernel, then @@MATCHES=<n>
  awk -v ver="$KVER" '
  function check() { if (vs && co) { nm++; if (!done) { printf "%s", blk; done = 1 } } }
  /^[[:space:]]*\/+[^[:space:]]/ { check(); blk = $0 "\n"; vs = 0; co = 0; next }
  {
    blk = blk $0 "\n"
    line = $0; sub(/[[:space:]]+$/, "", line)
    if (line ~ /Kernel version: /) { sub(/.*Kernel version: /, "", line); if (line == ver) vs = 1 }
    if (tolower($0) ~ /^[[:space:]]*(kernel_)?cmdline:/ && $0 ~ /subvol=\/?@([, "]|$)/) co = 1
  }
  END { check(); print "@@MATCHES=" nm + 0 }' "$LIMINE_CONF"
}
RAW=$(select_entry)
MATCHES=$(sed -n 's/^@@MATCHES=//p' <<<"$RAW")
BLOCK=$(sed '/^@@MATCHES=/d' <<<"$RAW")
if [[ "${MATCHES:-0}" -ne 1 || -z "$BLOCK" ]]; then
  echo "cmdline lines found in $LIMINE_CONF:" >&2
  grep -nE 'cmdline:' "$LIMINE_CONF" >&2 || true
  die "Expected exactly one flat Limine entry for kernel $KVER with root subvol=/@ and comment 'Kernel version: $KVER'; found ${MATCHES:-0}."
fi
ENTRY_SRC=$(sed -n '1s/^[[:space:]]*//p' <<<"$BLOCK")

OPTS=$(printf '%s\n' "$BLOCK" | sed '1d' | grep -Eiv '^[[:space:]]*comment:' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' | grep -Ev '^(#|$)' || true)

declare -A USED_DST=() SRC_TO_DST=() SRC_TO_HASH=()
TOTAL_B=0
NEWOPTS=""
KERNEL_COUNT=0 MODULE_COUNT=0 INITRD_COUNT=0 PROTOCOL_FOUND=0
ESP_REAL=$(readlink -f -- "$ESP_MNT")
while IFS= read -r line; do
  if [[ -z "$line" ]]; then NEWOPTS+=$'\n'; continue; fi
  if [[ "$line" == \#* ]]; then NEWOPTS+="$line"$'\n'; continue; fi
  [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*):[[:space:]]*(.*)$ ]] \
    || die "Unsupported Limine entry syntax (expected a simple key: value directive): $line"
  key=${BASH_REMATCH[1]}; val=${BASH_REMATCH[2]}
  key=${key,,}
  line="$key: $val"
  [[ -n "$val" ]] || die "Empty Limine directive value: $line"
  case "$key" in
    protocol)
      [[ "${val,,}" == "linux" ]] || die "Selected Limine entry uses protocol '$val'; only explicit protocol: linux entries are supported."
      val=linux; line="protocol: linux"
      PROTOCOL_FOUND=1
      ;;
    path|kernel_path|module_path|dtb_path)
      [[ "$val" =~ ^boot\(\):/([^#[:space:]]+)(#([[:xdigit:]]*))?$ ]] \
        || die "Unsupported or malformed boot-file path (whitespace, arguments, control characters, and non-boot() paths are rejected): $val"
      rel=${BASH_REMATCH[1]}
      hash=${BASH_REMATCH[3]:-}
      [[ "$rel" != *//* && "$rel" != */ && "$rel" != *\\* && "$rel" != *'$'* && ! "$rel" =~ [[:cntrl:]] ]] \
        || die "Ambiguous boot-file path: $val"
      IFS='/' read -r -a path_parts <<< "$rel"
      for part in "${path_parts[@]}"; do
        [[ -n "$part" && "$part" != "." && "$part" != ".." ]] || die "Unsafe path component in Limine boot-file path: $val"
      done
      if [[ "$val" == *"#"* ]]; then
        [[ -n "$hash" ]] || die "Empty BLAKE2b hash fragment in Limine boot-file path: $val"
        validate_blake2_hash "$hash"
        hash=${hash,,}
      fi
      src="$ESP_MNT/$rel"
      [[ -f "$src" ]] || die "Boot file missing: $src"
      src_real=$(readlink -f -- "$src")
      [[ "$src_real" == "$ESP_REAL/"* ]] || die "Resolved boot file escapes the ESP mount: $src -> $src_real"
      if [[ -n "${SRC_TO_DST[$src_real]:-}" ]]; then
        [[ "${SRC_TO_HASH[$src_real]}" == "$hash" ]] || die "The same source file is referenced with inconsistent hash fragments: $src"
        dst=${SRC_TO_DST[$src_real]}
      else
        if [[ -n "$hash" ]]; then
          got=$(b2sum -l "$(( ${#hash} * 4 ))" -- "$src_real" | cut -d' ' -f1)
          [[ "$got" == "$hash" ]] || die "Hash of $src_real does not match $LIMINE_CONF (the main entry is out of date; run limine-update first)."
        fi
        src_digest=$(b2sum -- "$src_real" | cut -d' ' -f1)
        dst=${rel##*/}; n=2
        while [[ -n "${USED_DST[$dst]:-}" ]]; do dst="${n}_${rel##*/}"; n=$((n + 1)); done
        USED_DST[$dst]=1
        SRC_TO_DST[$src_real]=$dst
        SRC_TO_HASH[$src_real]=$hash
        size=$(stat -c %s -- "$src_real")
        TOTAL_B=$((TOTAL_B + size))
        SRC_FILES+=("$src_real"); DST_NAMES+=("$dst"); HASHES+=("$hash"); SIZES+=("$size"); SRC_DIGESTS+=("$src_digest")
      fi
      case "$key" in
        path|kernel_path) KERNEL_COUNT=$((KERNEL_COUNT + 1)) ;;
        module_path)
          MODULE_COUNT=$((MODULE_COUNT + 1))
          base=${rel##*/}
          [[ "${base,,}" =~ (initramfs|initrd) ]] && INITRD_COUNT=$((INITRD_COUNT + 1))
          ;;
      esac
      line="$key: boot():/$ESP_SUBDIR/$NAME/$dst${hash:+#$hash}"
      ;;
  esac
  NEWOPTS+="$line"$'\n'
done <<< "$OPTS"
NEWOPTS=${NEWOPTS%$'\n'}
(( PROTOCOL_FOUND == 1 )) || die "Selected Limine entry does not explicitly declare protocol: linux."
(( KERNEL_COUNT == 1 )) || die "Expected exactly one kernel path directive; found $KERNEL_COUNT."
(( MODULE_COUNT >= 1 && INITRD_COUNT >= 1 )) || die "Expected at least one module_path whose filename identifies an initramfs/initrd; module_path and dtb_path are not interchangeable."
(( ${#SRC_FILES[@]} >= 2 )) || die "The entry resolves to fewer than two distinct boot files."

CMDLINE_LINES=$(grep -Eic '^(kernel_)?cmdline:' <<<"$NEWOPTS" || true)
(( CMDLINE_LINES == 1 )) || die "Expected exactly one cmdline directive in the cloned entry; found $CMDLINE_LINES."
if grep -Eq 'subvolid=' < <(grep -Ei '^(kernel_)?cmdline:' <<<"$NEWOPTS"); then
  die "The cloned kernel command line contains subvolid=; refusing to guess how it should change. Remove it from the source entry or use an entry without it."
fi
SUBVOL_PARAMS=$(grep -Ei '^(kernel_)?cmdline:' <<<"$NEWOPTS" | grep -o 'subvol=' | wc -l)
(( SUBVOL_PARAMS == 1 )) || die "The cloned kernel command line has $SUBVOL_PARAMS subvol= parameters; expected exactly one. Refusing to guess which one to rewrite."
NEWOPTS=$(sed -E 's#^((kernel_)?cmdline:.*subvol=)/?@([, "]|$)#\1/@'"$NAME"'\3#' <<<"$NEWOPTS")
NEW_SUBVOL_PARAMS=$(grep -Ei '^(kernel_)?cmdline:' <<<"$NEWOPTS" | grep -o 'subvol=[^, "]*' || true)
[[ "$NEW_SUBVOL_PARAMS" == "subvol=/@$NAME" ]] || die "Could not build the new kernel command line."
AVAIL_B=$(df -B1 --output=avail "$ESP_MNT" | tail -n1 | tr -d ' ')
NEED_B=$(( TOTAL_B + ESP_MARGIN_MIB * 1048576 ))
[[ "$AVAIL_B" =~ ^[0-9]+$ ]] || die "Cannot determine free space on $ESP_MNT."
(( AVAIL_B >= NEED_B )) || die "Not enough free space on $ESP_MNT: need $((NEED_B / 1048576)) MiB (files + ${ESP_MARGIN_MIB} MiB margin), have $((AVAIL_B / 1048576)) MiB."
ESP_SIZE_B=$(df -B1 --output=size "$ESP_MNT" | tail -n1 | tr -d ' ')
ESP_USED_B=$(df -B1 --output=used "$ESP_MNT" | tail -n1 | tr -d ' ')
if [[ "$ESP_SIZE_B" =~ ^[0-9]+$ && "$ESP_USED_B" =~ ^[0-9]+$ ]] && (( ESP_SIZE_B > 0 )); then
  ESP_PCT_AFTER=$(( (ESP_USED_B + TOTAL_B) * 100 / ESP_SIZE_B ))
  (( ESP_PCT_AFTER <= ESP_WARN_PERCENT )) \
    || warn "$ESP_MNT would be ${ESP_PCT_AFTER}% full after copying (limit for this warning: ${ESP_WARN_PERCENT}%). limine-snapper-sync stops adding snapshot entries at about 85%."
fi

REMEMBER=$(grep -Eic '^remember_last_entry:[[:space:]]*yes' "$LIMINE_CONF" || true)

if (( LOG_MOUNT_DROPPED )); then
  LOGS_PLAN="own $LOG_DIR (empty directory skeleton, removed together with the side root)"
elif (( SEPARATE_LOGS )); then
  LOGS_PLAN="own $LOG_DIR ($LOG_DIR is not a separate mount here, so the snapshot carries the main system's logs up to now)"
else
  LOGS_PLAN="shared with the main system (SEPARATE_LOGS=0)"
fi

# ---- 3. plan + confirmation ---------------------------------------------------
cat <<EOF

All sanity checks passed.

Plan:
  - Snapper restore point of @        : $( ((HAVE_SNAPPER)) && echo "yes (config '$SNAPPER_CONFIG')" || echo "skipped (no Snapper config '$SNAPPER_CONFIG')")
  - New writable snapshot             : @ -> $SUBVOL   (device $DEV)
  - Frozen boot files                 : kernel $KVER copied to $COPY_DIR  ($(( TOTAL_B / 1048576 )) MiB, hashes verified)
  - Boot partition usage after copy   : ${ESP_PCT_AFTER}% of $ESP_MNT
  - fstab inside the side root        : root line -> subvol=/$SUBVOL ; real ESP entry removed
  - Logs inside the side root         : $LOGS_PLAN
  - systemd inside the side root      : mount/automount units masked for: $MASK_POINTS_TXT
  - Kernel packages frozen (IgnorePkg): $FROZEN_STR
    (kernel package, matching headers, module-file owners, existing IgnorePkg and configured extras)
  - Automation inside the side root   : Snapper timers, snap-pac and Limine sync units masked/disabled
  - Limine entry                      : "CachyOS ($NAME)" appended to $LIMINE_CONF
                                        (backup: $LIMINE_CONF.pre-side-root-$NAME)
                                        (copied from entry: $ENTRY_SRC)
  - Records, notes, removal script    : $STATE_DIR/$NAME.info, $NAME.limine, $NAME.notes, $NAME.remove.sh

Files that will be copied:
EOF
for i in "${!SRC_FILES[@]}"; do
  printf '  %s  ->  %s/%s  (%s KiB)\n' "${SRC_FILES[$i]}" "$COPY_DIR" "${DST_NAMES[$i]}" "$(( ${SIZES[$i]} / 1024 ))"
done
echo
echo "Shared with the main system (mounts inherited from fstab):"
if [[ -n "$SHARED_MOUNTS_TXT" ]]; then printf '%s\n' "$SHARED_MOUNTS_TXT"; else echo "  (none)"; fi
if (( SNAPSHOTS_SHARED )); then
  warn "fstab mounts /.snapshots: the main system's snapshots will be visible in the side root. Never restore from them there."
fi

if (( CHECK_ONLY )); then
  echo
  info "--check given: nothing was changed."
  FINISHED=1
  exit 0
fi

echo
ask_yes "Create it now?" || { echo "Aborted, nothing changed."; exit 0; }

# ---- 4. create ------------------------------------------------------------------------
S="$TOPDIR/$SUBVOL"
# Take pacman's own lock (the file pacman checks) for the rest of the run.
if ( set -C; : > "$PACMAN_LOCK" ) 2>/dev/null; then
  LOCK_HELD=1
else
  die "Could not take pacman's lock ($PACMAN_LOCK): pacman started after the initial checks."
fi
# The preflight results must still hold now that no other package transaction can run.
[[ "$(uname -r)" == "$KVER" ]] || die "The running kernel changed since the preflight checks."
[[ -d "$MODULES_DIR/$KVER" ]] || die "Modules for kernel $KVER disappeared since the preflight checks (kernel update in between?)."
[[ "$(pacman -Q "$PKGBASE" 2>/dev/null)" == "$KPKG_VER" ]] \
  || die "Kernel package $PKGBASE changed since the preflight checks (a package transaction ran in between)."
FROZEN_RECHECK=$(compute_frozen | tr '\n' ' ') || die "Could not rebuild the list of packages to freeze."
FROZEN_RECHECK=${FROZEN_RECHECK% }
[[ "$FROZEN_RECHECK" == "$FROZEN_STR" ]] \
  || die "The list of packages to freeze changed since the preflight checks (a package transaction ran in between)."
if [[ ! -d "$STATE_DIR" ]]; then
  mkdir -p "$STATE_DIR" || die "Cannot create $STATE_DIR."
  STATE_DIR_CREATED=1
fi

if (( HAVE_SNAPPER )); then
  info "Creating Snapper restore point of @"
  if SNAP_NUM=$(snapper -c "$SNAPPER_CONFIG" create --type single --cleanup-algorithm number --print-number --description "before side root $NAME"); then
    :
  else
    warn "Snapper restore point failed; continuing without it."
    SNAP_NUM=""
  fi
  if [[ -n "$SNAP_NUM" ]]; then
    info "Waiting for the Limine tools to finish updating limine.conf"
    wait_limine_settled
  fi
fi

info "Copying boot files to $COPY_DIR"
if [[ ! -d "$ESP_MNT/$ESP_SUBDIR" ]]; then
  mkdir "$ESP_MNT/$ESP_SUBDIR"
  ESP_PARENT_CREATED=1
fi
mkdir "$COPY_DIR" || die "Could not create $COPY_DIR."
COPY_DIR_CREATED=1
for i in "${!SRC_FILES[@]}"; do
  dst="$COPY_DIR/${DST_NAMES[$i]}"
  COPY_TMP="$dst.tmp.$$"
  [[ ! -e "$COPY_TMP" ]] || die "Temporary destination already exists: $COPY_TMP"
  cp -- "${SRC_FILES[$i]}" "$COPY_TMP"       # plain cp: the ESP is usually FAT
  copied_digest=$(b2sum -- "$COPY_TMP" | cut -d' ' -f1)
  [[ "$copied_digest" == "${SRC_DIGESTS[$i]}" ]] || die "Source or copy changed since preflight: ${SRC_FILES[$i]} -> $COPY_TMP"
  if [[ -n "${HASHES[$i]}" ]]; then
    got=$(b2sum -l "$(( ${#HASHES[$i]} * 4 ))" -- "$COPY_TMP" | cut -d' ' -f1)
    [[ "$got" == "${HASHES[$i]}" ]] || die "Hash of the copy $COPY_TMP does not match the Limine entry."
  fi
  mv -- "$COPY_TMP" "$dst" || die "Could not finalize copied boot file $dst"
  COPY_TMP=""
done
sync

info "Creating writable snapshot $SUBVOL"
sync
btrfs subvolume snapshot "$TOPDIR/@" "$S"
CREATED_SUBVOL="$S"
rm -f -- "$S$PACMAN_LOCK" || die "Could not remove the copied pacman lock inside $SUBVOL."

info "Rewriting fstab inside $SUBVOL"
cp -a "$S/etc/fstab" "$S/etc/fstab.pre-side-root"
rewrite_fstab < "$S/etc/fstab.pre-side-root" > "$S/etc/fstab.new"
fstab_ok < "$S/etc/fstab.new" || die "fstab rewrite verification failed."
keep_attrs "$S/etc/fstab.pre-side-root" "$S/etc/fstab.new"
mv "$S/etc/fstab.new" "$S/etc/fstab"

if (( LOG_MOUNT_DROPPED )); then
  info "Creating the side root's own $LOG_DIR (directory skeleton only)"
  copy_log_skeleton || die "Could not create the directory skeleton of $LOG_DIR inside $SUBVOL."
fi

info "Freezing the kernel packages inside $SUBVOL"
# Entries the main pacman.conf already ignores are inherited by the snapshot; only add the others.
mapfile -t EXISTING_IGNORE_LIST < <(printf '%s\n' "$EXISTING_IGNORE" | tr '[:space:]' '\n' | sed '/^$/d')
ADD_IGNORE=()
for pkg in "${FROZEN[@]}"; do
  already=0
  for e in "${EXISTING_IGNORE_LIST[@]}"; do [[ "$e" == "$pkg" ]] && { already=1; break; }; done
  (( already )) || ADD_IGNORE+=("$pkg")
done
ADD_STR="${ADD_IGNORE[*]}"
if (( ${#ADD_IGNORE[@]} > 0 )); then
  awk -v pk="$ADD_STR" '
    { print }
    /^\[options\][[:space:]]*$/ && !done {
      print "# side-root: kernel frozen at creation, do not remove (see /etc/side-root)"
      print "IgnorePkg = " pk
      done = 1
    }' "$S/etc/pacman.conf" > "$S/etc/pacman.conf.new"
  keep_attrs "$S/etc/pacman.conf" "$S/etc/pacman.conf.new"
  mv "$S/etc/pacman.conf.new" "$S/etc/pacman.conf"
else
  info "All frozen packages are already on IgnorePkg in pacman.conf; it is left unchanged."
fi
EFFECTIVE_IGNORE=$(pacman-conf --rootdir "$S" --config "$S/etc/pacman.conf" IgnorePkg | tr '\n\t' '  ') \
  || die "Could not parse the side root's pacman IgnorePkg configuration."
read -r -a EFFECTIVE_IGNORE_ITEMS <<< "$EFFECTIVE_IGNORE"
for pkg in "${FROZEN[@]}"; do
  found=0
  for effective_pkg in "${EFFECTIVE_IGNORE_ITEMS[@]}"; do
    [[ "$effective_pkg" == "$pkg" ]] && { found=1; break; }
  done
  (( found == 1 )) || die "pacman-conf does not report '$pkg' in the side root's effective IgnorePkg setting."
done

info "Masking automation and the real ESP mount inside $SUBVOL"
for u in "${MASK_ALL[@]}"; do
  # An existing /etc/systemd/system/<unit> (an alias or an override, e.g. limine-snapper-watcher.service
  # -> limine-snapper-sync.service) makes 'systemctl mask' refuse. Remove it inside the side root
  # only (this is the copy in $SUBVOL, the main system is untouched), then mask.
  UF="$S/etc/systemd/system/$u"
  if [[ -L "$UF" || -e "$UF" ]] && [[ "$(readlink -- "$UF" 2>/dev/null)" != /dev/null ]]; then
    rm -f -- "$UF" || die "Could not remove $UF to mask it."
  fi
  if ! MASK_ERR=$(systemctl --root="$S" mask "$u" 2>&1); then
    die "Could not mask $u inside $SUBVOL: $MASK_ERR"
  fi
done

if [[ -e "$S/usr/share/libalpm/hooks/05-snap-pac-pre.hook" ]]; then
  INI="$S/etc/snap-pac.ini"
  mkdir -p "$(dirname "$INI")"
  [[ -e "$INI" ]] || { : > "$INI"; chmod 644 -- "$INI"; }
  awk '
    BEGIN { inroot=0; section_has_snapshot=0; rootseen=0 }
    /^\[[^]]+\][[:space:]]*$/ {
      if (inroot && !section_has_snapshot) print "snapshot = False"
      inroot = ($0 ~ /^\[root\][[:space:]]*$/)
      if (inroot) { rootseen=1; section_has_snapshot=0 }
      print; next
    }
    inroot && /^[[:space:]]*snapshot[[:space:]]*=/ {
      if (!section_has_snapshot) print "snapshot = False"
      section_has_snapshot=1; next
    }
    { print }
    END {
      if (inroot && !section_has_snapshot) print "snapshot = False"
      if (!rootseen) { print ""; print "[root]"; print "snapshot = False" }
    }
  ' "$INI" > "$INI.new"
  keep_attrs "$INI" "$INI.new"
  mv "$INI.new" "$INI"
  awk '
    /^\[root\][[:space:]]*$/ { inroot=1; rootseen=1; next }
    /^\[[^]]+\][[:space:]]*$/ { inroot=0 }
    inroot && /^[[:space:]]*snapshot[[:space:]]*=/ {
      value=$0; sub(/^[^=]*=[[:space:]]*/, "", value); gsub(/[[:space:]]/, "", value)
      if (tolower(value) != "false") bad=1
      seen=1
    }
    END { exit !(rootseen && seen && !bad) }
  ' "$INI" || die "Could not verify that every [root] snapshot setting is False in $INI."
fi

echo "$NAME" > "$S/etc/side-root"
chmod 644 -- "$S/etc/side-root"

info "Adding Limine entry atomically"
LIMINE_BAK="$LIMINE_CONF.pre-side-root-$NAME"
# Other parts of limine.conf (e.g. the Snapshots section) may legitimately change during the run;
# what must not change is the entry this side root was cloned from.
[[ "$(select_entry)" == "$RAW" ]] || die "The Limine entry cloned during preflight changed or disappeared (kernel update or limine-update?); refusing to continue."
cp -- "$LIMINE_CONF" "$LIMINE_BAK"
cmp -s -- "$LIMINE_CONF" "$LIMINE_BAK" || die "Limine backup verification failed."
ENTRY="# BEGIN side-root:$NAME
# created $(date -Iseconds) by create-side-root.sh, frozen kernel $KVER
/CachyOS ($NAME)
$(printf '%s\n' "$NEWOPTS" | sed 's/^/    /')
# END side-root:$NAME"
LIMINE_TMP=$(mktemp "${LIMINE_CONF}.tmp.XXXXXX")
cp -- "$LIMINE_CONF" "$LIMINE_TMP"
keep_attrs_soft "$LIMINE_CONF" "$LIMINE_TMP"
if [[ -n "$(tail -c1 "$LIMINE_TMP")" ]]; then printf '\n' >> "$LIMINE_TMP"; fi
printf '\n%s\n' "$ENTRY" >> "$LIMINE_TMP"
sync
cmp -s -- "$LIMINE_CONF" "$LIMINE_BAK" || die "Limine configuration changed while preparing the new file; refusing to replace it."
LIMINE_MODIFIED=1
mv -f -- "$LIMINE_TMP" "$LIMINE_CONF" || die "Could not atomically replace $LIMINE_CONF."
LIMINE_TMP=""
sync
grep -q "^# BEGIN side-root:$NAME\$" "$LIMINE_CONF" || die "Limine entry was not written."
grep -q "^# END side-root:$NAME\$"  "$LIMINE_CONF" || die "Limine entry was not written completely."

info "Writing records"
RECORDS_WRITTEN=1
printf '%s\n' "$ENTRY" > "$STATE_DIR/$NAME.limine"
created_value=$(date -Iseconds)
printf 'name=%q\nsubvolume=%q\nfs_uuid=%q\ndevice_at_creation=%q\ncreated=%q\nkernel=%q\nkernel_package=%q\nfrozen_packages=%q\nesp_mount=%q\nboot_files_dir=%q\nlimine_conf=%q\nlimine_backup=%q\nsnapper_config=%q\nsnapper_restore_point=%q\nseparate_logs=%q\nnotes=%q\n' \
  "$NAME" "$SUBVOL" "$FS_UUID" "$DEV" "$created_value" "$KVER" "$PKGBASE" "$FROZEN_STR" \
  "$ESP_MNT" "$COPY_DIR" "$LIMINE_CONF" "$LIMINE_BAK" "$SNAPPER_CONFIG" "${SNAP_NUM:-none}" "$LOG_MOUNT_DROPPED" "$NOTES_FILE" \
  > "$STATE_DIR/$NAME.info"

if [[ -n "$SNAP_NUM" ]]; then
  SNAP_TXT="#$SNAP_NUM (config $SNAPPER_CONFIG)"
  SNAP_NOTE="     (only a restore point of @, independent of $SUBVOL: Snapper's cleanup may delete it, booting $SUBVOL is not affected)"
  SNAP_DEL="snapper -c $SNAPPER_CONFIG delete $SNAP_NUM"
else
  SNAP_TXT="none"
  SNAP_NOTE=""
  SNAP_DEL="(none was created)"
fi

FILES_TXT=""
for i in "${!DST_NAMES[@]}"; do FILES_TXT+="${DST_NAMES[$i]} "; done

write_notes() {
  cat <<EOF
Created side root $SUBVOL   ($(date -Iseconds))

Changes applied:
  1. Snapper restore point of @ .......... $SNAP_TXT
$SNAP_NOTE
  2. Writable snapshot ................... top level /$SUBVOL
  3. Frozen boot files (kernel $KVER) ..... $COPY_DIR
     ($FILES_TXT)
  4. $SUBVOL: /etc/fstab ................. root -> subvol=/$SUBVOL; real ESP entry removed (original: /etc/fstab.pre-side-root)
  5. $SUBVOL: /etc/pacman.conf ........... IgnorePkg (effective): $FROZEN_STR
     (added by this script: ${ADD_STR:-nothing}; the rest was already ignored in the main pacman.conf)
  6. $SUBVOL: known Snapper/Limine units and the mount units of $MASK_POINTS_TXT masked; snap-pac disabled if installed; marker /etc/side-root
  7. Limine entry "CachyOS ($NAME)" ...... appended to $LIMINE_CONF
     (backup: $LIMINE_BAK)
  8. Records, notes, removal script ...... $STATE_DIR/$NAME.info, $NAME.limine, $NAME.notes, $NAME.remove.sh
  9. Logs ................................ $LOGS_PLAN

First boot: choose "CachyOS ($NAME)" in the Limine menu, then verify
  findmnt -no FSROOT /        # must print /$SUBVOL
  uname -r                    # must print $KVER
  for m in $MASK_POINTS_TXT; do findmnt --mountpoint "\$m"; done   # must print nothing: the real boot partition is not mounted
EOF
  if (( LOG_MOUNT_DROPPED )); then
    cat <<EOF
  ls -ld $LOG_DIR/journal && journalctl --list-boots   # the journal is the side root's own: only its boots are listed
EOF
  fi
  if (( REMEMBER > 0 )); then
    cat <<EOF

NOTE: limine.conf has remember_last_entry: yes - the menu preselects the entry you booted
      last. After booting the side root, or after removing its entry, another entry may
      be preselected once; boot your normal entry once to reset it.
EOF
  fi
  cat <<EOF

Frozen kernel (the side root and the main system share the ESP, but use separate boot files):
  - Limine boots the copies in $COPY_DIR. The real ESP is omitted from the side root's
    fstab and the systemd mount/automount units of $MASK_POINTS_TXT are masked there. The
    extra points matter because systemd-gpt-auto-generator can mount the ESP on its own
    (usually at /efi) when no fstab line exists. This is stronger than a read-only mount, but
    it is not a security boundary against root or a custom service that mounts the ESP manually.
  - Package hooks may write to the unmounted $ESP_MNT directory on the side-root filesystem
    or report errors, for example "Boot path '/boot' is not a mounted FAT32 boot partition"
    from the Limine hooks. These messages are valid: nothing in the side root may write to the
    real boot partition. Inspect hook output; do not assume every warning is harmless.
  - Kernel packages, detected module owners, DKMS-pattern packages, existing IgnorePkg
    entries and configured extra matches are frozen inside $SUBVOL. Review third-party
    modules and hardware-specific dependencies; not every kernel-coupled package can be
    identified automatically.
  - Other packages can be updated with pacman -Syu; the frozen ones are held back. Never
    install a kernel package by name in the side root: that would replace the modules of the
    running frozen kernel. Updating the Limine/mkinitcpio packages there is harmless, their
    hooks fail without a mounted boot partition.
  - The initramfs, CPU microcode and early firmware in the frozen boot files are not rebuilt in
    the side root and stay at their versions from creation. Newer firmware and microcode
    packages only affect the root file system there.
  - The script takes pacman's lock after the checks and your confirmation and holds it while it
    creates the side root, so package transactions cannot start during that phase. Before that
    point only your maintenance window protects against package changes.
  - Btrfs free-space figures are estimates; concurrent writes and metadata/CoW growth
    can still exhaust available space.
  - To get a newer kernel in the side root, create a new side root instead.

Keep in mind:
  - These mounts are shared with the main system (inherited from fstab):
${SHARED_MOUNTS_TXT:-  (none)}
    /home holds application profiles, settings and data: different application versions can
    modify shared data in ways that affect the other root. The machine ID is the same in both roots.
  - Several side roots can exist side by side; each one has its own subvolume, boot-file
    directory, Limine block, records and notes.
  - Btrfs Assistant: its Browse/Restore tab lists the main system's snapshots and its target is @
    (the main root), not $SUBVOL. Do not use Restore from inside the side root. Preferably do not
    install btrfs-assistant there (pacman -Rns btrfs-assistant).
EOF
  if (( SNAPSHOTS_SHARED )); then
    cat <<EOF
  - /.snapshots is mounted from fstab, so the main system's Snapper snapshots are visible here.
    Never restore from them inside the side root.
EOF
  fi
  cat <<EOF
  - limine.conf is generated by limine-entry-tool. After a kernel update in the main system
    it may be regenerated and drop the side-root entry. The copied boot files stay, so
    re-add the entry only if its begin marker is absent (avoid duplicates):
      if ! grep -qF '# BEGIN side-root:$NAME' "$LIMINE_CONF"; then
        printf '\n' >> "$LIMINE_CONF"
        cat "$STATE_DIR/$NAME.limine" >> "$LIMINE_CONF"
      else
        echo 'Side-root entry marker already exists; not appending.'
      fi
  - If you use an enrolled Limine config checksum / Secure Boot, re-enroll the config.
  - This script validates BLAKE2b fragments, checks boot-file paths and copied-file digests,
    and accepts only supported flat Linux entries with an initramfs-style module_path.
  - Review custom systemd mount units and scripts that could expose the ESP outside fstab.
  - $SUBVOL is a normal top-level subvolume. Snapper does not know it and its cleanup
    never touches it; the @_backup_* prune timer only matches @_backup_*.

----------------------- HOW TO REMOVE -----------------------
Boot the main system (@) first:
  findmnt -no FSROOT /        # must print /@

Quickest way: run the script that was generated for this side root. It asks before it does
anything, refuses to run inside the side root or while pacman is running, and stops if the
entry's markers look wrong or another Limine entry still uses the boot files:
  sudo $STATE_DIR/$NAME.remove.sh
Or do the same steps by hand:

  1) Boot entry (before the files it points to). First look at its markers:
       grep -nxF -e '# BEGIN side-root:$NAME' -e '# END side-root:$NAME' "$LIMINE_CONF"
     This must print exactly two lines: the BEGIN line first (the smaller line number), then the
     END line. If it prints anything else, do NOT run the sed below; edit limine.conf by hand.
       sed -i '/^# BEGIN side-root:$NAME\$/,/^# END side-root:$NAME\$/d' "$LIMINE_CONF"
       grep -nF 'side-root:$NAME' "$LIMINE_CONF"   # must print nothing; others' side-root entries are listed by their own names
       grep -niF '$ESP_SUBDIR/$NAME/' "$LIMINE_CONF"   # STOP if this prints anything: an entry still uses these files, do not run step 2
       rm -f -- "$LIMINE_BAK"
  2) Frozen boot files:
       rm -rf -- "$COPY_DIR"
       rmdir --ignore-fail-on-non-empty "$ESP_MNT/$ESP_SUBDIR"
  3) Subvolume (a side root with its own $LOG_DIR takes its logs along):
       mkdir -p /mnt/top && mount -o subvolid=5 "UUID=$FS_UUID" /mnt/top
       btrfs subvolume delete "/mnt/top/$SUBVOL"  # if nested subvolumes exist, inspect and delete child-first manually
       umount /mnt/top
  4) Snapper restore point (optional; not needed to boot $SUBVOL; Snapper's cleanup may
     have removed it already, an error here is harmless):
       $SNAP_DEL
  5) Records and these notes:
       rm -f -- "$STATE_DIR/$NAME.info" "$STATE_DIR/$NAME.limine" "$STATE_DIR/$NAME.notes" "$STATE_DIR/$NAME.remove.sh"
  6) Leftovers of the project software in ~/.config, ~/.local/share, ~/.cache
----------------------------------------------------------------------
EOF
}
write_remove_script() {   # prints a standalone removal script for this side root
  printf '#!/usr/bin/env bash\n'
  printf '# Removes the side root %s (created %s by create-side-root.sh). Run it as root from the main system.\n' "$NAME" "$created_value"
  printf 'NAME=%q\nSUBVOL=%q\nFS_UUID=%q\nLIMINE_CONF=%q\nLIMINE_BAK=%q\nCOPY_DIR=%q\nESP_MNT=%q\nESP_UUID=%q\nESP_SUBDIR=%q\nSNAP_NUM=%q\nSNAPPER_CONFIG=%q\nSTATE_DIR=%q\nPACMAN_LOCK=%q\n' \
    "$NAME" "$SUBVOL" "$FS_UUID" "$LIMINE_CONF" "$LIMINE_BAK" "$COPY_DIR" "$ESP_MNT" "$ESP_UUID" "$ESP_SUBDIR" "${SNAP_NUM:-none}" "$SNAPPER_CONFIG" "$STATE_DIR" "$PACMAN_LOCK"
  cat <<'REMOVE_EOF'
set -Eeuo pipefail
export LC_ALL=C

die() { echo "ERROR: $*" >&2; exit 1; }

TOP="" PRE=""
# shellcheck disable=SC2329  # called through the EXIT trap
cleanup() {
  if [[ -n "$PRE" ]]; then rm -f -- "$PRE"; fi
  if [[ -n "$TOP" ]]; then
    if mountpoint -q "$TOP" 2>/dev/null; then umount "$TOP" || echo "WARN: could not unmount $TOP; unmount and remove it by hand." >&2; fi
    rmdir "$TOP" 2>/dev/null || true
  fi
}
trap cleanup EXIT

# Removes the block of this side root from a limine.conf read on stdin.
strip_block() {
  awk -v b="# BEGIN side-root:$NAME" -v e="# END side-root:$NAME" '
    $0 == b { inside = 1; next }
    $0 == e && inside { inside = 0; next }
    !inside { print }
    END { if (inside) exit 2 }'
}

BEGIN_MARK="# BEGIN side-root:$NAME"
END_MARK="# END side-root:$NAME"
# Sets BL and EL to the line numbers of this side root's markers in limine.conf (0 and 0 when the
# entry is absent). Stops when a marker is missing, duplicated or the end marker comes first:
# removing such a "block" would also delete other lines of limine.conf.
marker_lines() {
  local b e
  b=$(grep -cxF -- "$BEGIN_MARK" "$LIMINE_CONF" || true)
  e=$(grep -cxF -- "$END_MARK" "$LIMINE_CONF" || true)
  BL=0 EL=0
  if [[ "$b" == 0 && "$e" == 0 ]]; then return 0; fi
  [[ "$b" == 1 && "$e" == 1 ]] \
    || die "Unexpected markers in $LIMINE_CONF (begin: $b, end: $e); not touching anything. Remove the entry by hand. Nothing was changed."
  BL=$(grep -nxF -- "$BEGIN_MARK" "$LIMINE_CONF" | cut -d: -f1)
  EL=$(grep -nxF -- "$END_MARK" "$LIMINE_CONF" | cut -d: -f1)
  (( BL < EL )) \
    || die "In $LIMINE_CONF the end marker (line $EL) comes before the begin marker (line $BL); not touching anything. Fix the entry by hand. Nothing was changed."
}
no_pacman() {
  [[ ! -e "$PACMAN_LOCK" ]] \
    || die "pacman is running or left a lock ($PACMAN_LOCK); run this script after it has finished. Nothing was changed."
}

# ---- checks: nothing is changed until all of them have passed ------------------------------
[[ $EUID -eq 0 ]] || die "Run this as root (sudo)."
CURRENT_ROOT=$(findmnt -no FSROOT /)
[[ "$CURRENT_ROOT" == "/@" ]] || die "Boot the main system (@) first: / is $CURRENT_ROOT, not /@."
no_pacman
[[ "$COPY_DIR" == "$ESP_MNT/$ESP_SUBDIR/$NAME" ]] || die "Unexpected boot-files path: $COPY_DIR"

# The boot partition must be the mounted original, not an empty directory on the root filesystem.
CURRENT_ESP_UUID=$(findmnt -no UUID --mountpoint "$ESP_MNT" 2>/dev/null || true)
[[ -n "$CURRENT_ESP_UUID" ]] || die "$ESP_MNT is not a mounted partition; mount the boot partition first."
if [[ "$ESP_UUID" != none && "$CURRENT_ESP_UUID" != "$ESP_UUID" ]]; then
  die "The partition mounted at $ESP_MNT ($CURRENT_ESP_UUID) is not the one recorded at creation ($ESP_UUID)."
fi
[[ -f "$LIMINE_CONF" ]] || die "$LIMINE_CONF not found."

marker_lines
PRE=$(mktemp /tmp/side-root-remove.XXXXXX)
strip_block < "$LIMINE_CONF" > "$PRE" || die "Could not read the entries of $LIMINE_CONF. Nothing was changed."
if grep -qiF -- "$ESP_SUBDIR/$NAME/" "$PRE"; then
  grep -niF -- "$ESP_SUBDIR/$NAME/" "$PRE" || true
  die "STOP: another Limine entry still uses the boot files in $COPY_DIR (lines above, numbered as without this side root's own entry). Nothing was changed. Fix limine.conf, then run this script again."
fi

TOP=$(mktemp -d /tmp/side-root-top.XXXXXX)
mount -o subvolid=5 "UUID=$FS_UUID" "$TOP" || die "Cannot mount the btrfs top level."
HAVE_SUBVOL=0
if [[ -e "$TOP/$SUBVOL" ]]; then
  HAVE_SUBVOL=1
  if grep -q . < <(btrfs subvolume list -o "$TOP/$SUBVOL"); then
    die "Nested subvolumes exist below $SUBVOL; inspect them and delete them child-first by hand. Nothing was changed."
  fi
  if grep -qxF -- "/$SUBVOL" < <(findmnt -rn -o FSROOT); then
    die "$SUBVOL is mounted somewhere (is it booted or mounted by hand?). Nothing was changed."
  fi
fi

# ---- confirmation -----------------------------------------------------------------------------
echo "This removes the side root $SUBVOL:"
echo "  - its Limine entry in $LIMINE_CONF"
echo "  - its frozen boot files in $COPY_DIR"
echo "  - the subvolume $SUBVOL with everything stored in it (including its own /var/log, if it has one)"
if [[ "$SNAP_NUM" != none ]]; then echo "  - Snapper restore point #$SNAP_NUM (config $SNAPPER_CONFIG)"; fi
echo "  - its records, notes and this script in $STATE_DIR"
echo
echo "Other shared mounts are not touched."
read -r -p "Remove $SUBVOL now? [y/N] " answer || answer=""
[[ "$answer" == [yY] || "$answer" == [yY][eE][sS] ]] || { echo "Cancelled, nothing was changed."; exit 0; }

# ---- removal -------------------------------------------------------------------------------------
echo "==> 1/5 Limine entry"
# Check again: limine.conf or pacman may have changed while the question was open.
no_pacman
marker_lines
# Another entry may have been added while the question was open: check the references again.
strip_block < "$LIMINE_CONF" > "$PRE" || die "Could not re-read the entries of $LIMINE_CONF. Nothing was changed."
if grep -qiF -- "$ESP_SUBDIR/$NAME/" "$PRE"; then
  grep -niF -- "$ESP_SUBDIR/$NAME/" "$PRE" || true
  die "STOP: another Limine entry now uses the boot files in $COPY_DIR (lines above, numbered as without this side root's own entry). Nothing was changed. Fix limine.conf, then run this script again."
fi
if (( BL > 0 )); then
  tmp=$(mktemp "$LIMINE_CONF.remove.XXXXXX")
  strip_block < "$LIMINE_CONF" > "$tmp" || { rm -f -- "$tmp"; die "Could not prepare the new $LIMINE_CONF. Nothing was changed."; }
  # The new file must differ from the old one by exactly the lines of this block.
  old_lines=$(awk 'END { print NR }' "$LIMINE_CONF")
  new_lines=$(awk 'END { print NR }' "$tmp")
  if (( new_lines != old_lines - (EL - BL + 1) )) || grep -qxF -e "$BEGIN_MARK" -e "$END_MARK" -- "$tmp"; then
    rm -f -- "$tmp"
    die "The new $LIMINE_CONF did not come out as expected (lines: $old_lines -> $new_lines, block: $BL-$EL); it was not replaced. Nothing was changed."
  fi
  chmod --reference="$LIMINE_CONF" -- "$tmp" 2>/dev/null || true
  chown --reference="$LIMINE_CONF" -- "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$LIMINE_CONF" || die "Could not replace $LIMINE_CONF."
  sync
else
  echo "    entry already absent"
fi
if grep -qxF -- "$BEGIN_MARK" "$LIMINE_CONF" || grep -qxF -- "$END_MARK" "$LIMINE_CONF"; then
  die "The entry is still in $LIMINE_CONF."
fi
rm -f -- "$LIMINE_BAK"

echo "==> 2/5 Frozen boot files"
if [[ -d "$COPY_DIR" ]]; then rm -rf -- "$COPY_DIR"; else echo "    already absent"; fi
rmdir --ignore-fail-on-non-empty "$ESP_MNT/$ESP_SUBDIR" 2>/dev/null || true

echo "==> 3/5 Subvolume $SUBVOL"
if (( HAVE_SUBVOL )); then
  btrfs subvolume delete "$TOP/$SUBVOL"
  echo "    waiting for btrfs to release the space"
  btrfs subvolume sync "$TOP" || echo "    (sync did not finish; the space is freed in the background)"
else
  echo "    already absent"
fi

echo "==> 4/5 Snapper restore point"
if [[ "$SNAP_NUM" != none ]]; then
  snapper -c "$SNAPPER_CONFIG" delete "$SNAP_NUM" 2>/dev/null || echo "    restore point #$SNAP_NUM is already gone or could not be deleted (harmless)"
else
  echo "    none was created"
fi

echo "==> 5/5 Records"
rm -f -- "$STATE_DIR/$NAME.info" "$STATE_DIR/$NAME.limine" "$STATE_DIR/$NAME.notes" "$STATE_DIR/$NAME.remove.sh"
rmdir "$STATE_DIR" 2>/dev/null || true

echo "Done: $SUBVOL is removed."
echo "Leftovers of project software in ~/.config, ~/.local/share and ~/.cache are yours to clean."
exit 0
REMOVE_EOF
}
write_notes > "$NOTES_FILE"
write_remove_script > "$STATE_DIR/$NAME.remove.sh"
chmod 700 -- "$STATE_DIR/$NAME.remove.sh"

FINISHED=1

echo
echo "=============================== DONE ==============================="
cat "$NOTES_FILE"
echo "======================================================================"
echo "These notes are saved in $NOTES_FILE. To remove this side root later, run (as root, from the main system): $STATE_DIR/$NAME.remove.sh"
if [[ -e "$S/usr/bin/btrfs-assistant" ]]; then
  warn "btrfs-assistant is installed in $SUBVOL. Its Browse/Restore tab lists the main system's snapshots and targets @ (the main root). Do not use Restore there; consider removing it inside the side root: pacman -Rns btrfs-assistant"
fi
