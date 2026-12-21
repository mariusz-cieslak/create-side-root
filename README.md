<h1 align="center">create-side-root</h1>

<p align="center"><b>A temporary system for testing, next to your real one.</b></p>

<p align="center">
Keep a project's tools, or an experiment that may break, in a bootable fork of your CachyOS root<br>
with its own Limine entry and a frozen kernel, while your main system keeps updating.<br>
When you are done, delete the fork with one script.
</p>

<p align="center">
  <a href="https://youtu.be/LPk9Zyc1X9o"><img alt="Watch the video walkthrough on YouTube (3 min)" src="assets/video-thumbnail.png" width="320"></a><br>
  <sub>Video walkthrough on YouTube (3 min)</sub>
</p>

<p align="center">
  <img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-1c2c6c">
  <img alt="191 test checks" src="https://img.shields.io/badge/tests-191%20checks-1c2c6c">
  <img alt="ShellCheck clean" src="https://img.shields.io/badge/shellcheck-clean-1c2c6c">
</p>

A bash script for **CachyOS** (btrfs root, Limine bootloader) that creates a temporary, bootable,
writable fork of your root subvolume, a "side root", with its own entry in the Limine menu. You
boot it and keep there whatever you want away from your main system: the tools of a project that
will be discarded later, or an experiment with a high chance of breaking things. Meanwhile your
main system carries on with its normal updates. When you are done, you remove the side root and
there is nothing to unwind. What you do in the side root does not change your main root (`@`);
`/home` and other shared mounts are shared (see [What stays shared](#what-stays-shared)).

> **Use at your own risk.** The script changes your bootloader configuration, your boot partition
> and your btrfs filesystem. It is tested against stubs and on one real machine (see
> [Testing](#testing)). Read the plan it prints, keep a backup, and do not run it on a system you
> cannot recover. No warranty, see [LICENSE](LICENSE).

## The idea

<p align="center">
  <img src="assets/why-side-root.png" alt="Diagram: undoing a long-lived or risky test with a snapshot after two months also rolls back every update and config change; a side root is forked off, used and removed while the main system keeps its updates" width="860">
</p>

- **Keep project tools and risky experiments off your main system.** Install the toolchain for a
  project, run a high-risk experiment or do any other messy testing in a fork of your root. If it
  goes wrong, or when you are done, you delete the fork.
- **No long way back.** Undoing software on the main system with a snapshot means rolling back
  everything since the snapshot, including the updates and config changes of the weeks in between
  that you wanted to keep. With a side root there is nothing to roll back: you remove it and the
  main system is as you left it. (Snapshots remain the right tool for undoing one change you made
  a moment ago.)
- **The main system keeps updating.** The side root boots its own copy of the kernel and
  initramfs, so kernel updates in the main system do not break it.
- **Cheap.** A btrfs snapshot shares its data with the original; only what you change takes space
  (plus the copied boot files, about 70 MiB for the kernel and initramfs).
- **Clean removal.** One generated script removes the boot entry, the boot files, the subvolume
  and the records, after checking that it is safe to do so.

## Several side roots can exist next to each other

Each has its own subvolume, boot-file directory,
Limine block, records and removal script; a second run with the same name is refused.

<p align="center">
  <img src="assets/multiple-side-roots.png" alt="Diagram: two side roots forked from the main system at different times; side root 1 is used for a while and removed with one script, side root 2 is kept and used as long as needed" width="860">
</p>

## How it works

<p align="center">
  <img src="assets/how-it-works.png" alt="Diagram: the btrfs root has @ and the snapshot @name, the boot partition has two Limine entries, the main kernel files and a frozen copy for the side root" width="860">
</p>

## What it does

- Takes a **Snapper restore point** of `@` (if a Snapper config exists), then a **writable btrfs
  snapshot** `@<name>` of the root subvolume.
- Adds a Limine entry `CachyOS (<name>)` that boots the snapshot.
- **Freezes the kernel.** The kernel and initramfs the entry uses are *copied* to
  `<boot partition>/side-roots/<name>/`, and the entry boots those copies, so later kernel updates
  in the main system cannot break the side root. Inside the side root the kernel packages (and the
  packages that own files in the kernel's module directory, matching headers, DKMS/NVIDIA
  patterns and your existing `IgnorePkg`) are put on `IgnorePkg`.
- **Keeps the real boot partition out of the side root.** Its fstab line is removed and the
  systemd mount and automount units for the boot partition's mount point and for `/efi`, `/boot`
  and `/boot/efi` are masked (systemd's gpt-auto-generator would otherwise mount it on its own).
- By default gives the side root **its own `/var/log`** (`SEPARATE_LOGS=1`, an empty directory
  skeleton with the original owners and modes), so its journal and `pacman.log` are separate from
  the main system's. Set `SEPARATE_LOGS=0` at the top of the script to share them.
- **Turns off automatic snapshots inside the side root.** The Snapper timers and `limine-snapper-sync`
  are masked and `snap-pac` is set not to take snapshots, so the side root never creates snapshots
  of itself or adds boot entries for them. Snapshots of the main system are unaffected.
- Writes records, notes and a **removal script** to `/var/lib/side-roots/<name>.*`.
- Rolls back everything it did if a step fails.

### What stays shared

What stays **shared** with the main system (inherited from your fstab): `/home` and any other
mounts such as `/var/cache`, `/var/tmp`, `/srv`, `/root` and data disks. The script lists them
in its plan. The machine ID is the same in both roots.

### Test users inside a side root

`/etc/passwd` and `/etc/shadow` are part of the snapshot, so a user account created inside the side
root exists only there. It goes away with the side root, and the main system never sees it. That
makes a side root a convenient place to work as a separate, throwaway user, for example to try a
tool with a clean profile or to keep an experiment away from your normal account.

If the new user's home directory is under the shared `/home`, its files stay on disk after the side
root is removed (only the account itself is gone). To keep everything inside the side root, create
the home somewhere that is not a shared mount, for example (assuming `/opt` is not a separate mount):

```bash
useradd -m -d /opt/testuser testuser
```

This is housekeeping, not a security boundary. The side root shares the kernel, `/home` and the
other shared mounts with the main system, so it is not a sandbox for untrusted code.

## Requirements

- CachyOS (or a similar Arch-based system) with the root on a btrfs subvolume named `@`
- Limine as the bootloader, with a FAT boot partition that Limine reads; `limine.conf` generated by
  `limine-entry-tool` (the default on CachyOS)
- `pacman`, `btrfs-progs`, `systemd`, `util-linux`, `coreutils`, `b2sum` and the usual tools; the
  script checks for them and for the state of the system before it changes anything
- Snapper is optional (the restore point is skipped without a config)
- Root, run from the **main system** (`findmnt -no FSROOT /` must print `/@`), with the system
  fully updated, and with no package or bootloader operations running

## Usage

```bash
sudo ./create-side-root.sh --check   # asks the questions, runs ALL checks, changes nothing
sudo ./create-side-root.sh           # creates the side root after showing the plan
```

`--check` only mounts the btrfs top level temporarily.

<p align="center">
  <img src="assets/create-demo.gif" alt="Terminal demo: creating a side root with create-side-root.sh" width="820">
  <br>
  <sub>Condensed demo of a run (based on real output).</sub>
</p>

The script asks for a name (`a-z`, `0-9`, `-`, `_`), asks you to confirm that you are in the main
system and that package and bootloader operations are stopped, prints the plan (what will be
created, copied, masked and frozen, how full the boot partition will be, what is shared) and
asks for a final confirmation.

After it finishes, **boot the new Limine entry** and run the first-boot checks printed at the end
and saved in `/var/lib/side-roots/<name>.notes`:

```bash
findmnt -no FSROOT /        # /@<name>
uname -r                    # the frozen kernel version
for m in /boot /efi /boot/efi; do findmnt --mountpoint "$m"; done   # prints nothing
ls -ld /var/log/journal && journalctl --list-boots                   # only this side root's boots
```

Inside the side root, `pacman -Syu` works as usual; the frozen packages are held back.
Do not install a kernel package by name there. To get a newer kernel, create a new side root.

## Removing a side root

Removal is never automatic. From the **main system**, run the script that was generated for it:

```bash
sudo /var/lib/side-roots/<name>.remove.sh
```

<p align="center">
  <img src="assets/remove-demo.gif" alt="Terminal demo: removing a side root with its generated removal script" width="820">
  <br>
  <sub>Condensed demo of a removal (based on real output).</sub>
</p>

It runs all its checks first and changes nothing if one fails:

- it must be run from the main system, and pacman must not be running;
- the boot partition must be mounted and be the one recorded at creation;
- the entry's begin and end markers in `limine.conf` must appear once each and in the right order;
- no other Limine entry may use the frozen boot files;
- the subvolume must have no nested subvolumes and must not be mounted.

Then it asks. After your answer it checks pacman, the markers and the references to the boot files
once more, verifies the new `limine.conf` before it replaces the old one, and removes the Limine
entry, the frozen boot files, the subvolume (waiting until btrfs has released the space), the
Snapper restore point and the records. The same steps are written out in `<name>.notes` if you
prefer to do them by hand.

## The Limine boot menu, with and without a side root

<p align="center">
  <img src="assets/limine-menu.png" alt="Illustration: the Limine boot menu with an extra CachyOS (demo) entry at the end after creating a side root, and the original menu without it after removal" width="860">
</p>

## Limits and things to know

- **Not a security boundary.** Masking the boot partition's mount units keeps it unmounted in
  normal use. Root, or a custom service, can still mount it manually.
- **Initramfs, microcode and early firmware** in the frozen boot files are not rebuilt in the side
  root; they stay at their versions from creation. Hooks of Limine/mkinitcpio packages fail inside
  the side root with "Boot path '/boot' is not a mounted FAT32 boot partition". That is expected
  and is deliberately left visible.
- **Other kernels are not frozen.** Only the kernel the side root boots is frozen. If you also
  have, say, an LTS kernel installed, `pacman -Syu` in the side root updates it; that does not
  affect the frozen kernel, and the side root has no boot entry for it.
- **Maintenance window.** The script takes pacman's lock only after the checks and your
  confirmation (and re-checks the kernel and package state at that point). Between the questions
  and the end of the run you must not run package or bootloader operations. `limine.conf` is
  compared with its backup just before it is replaced, but no lock exists that all Limine tools
  honour.
- **Btrfs Assistant / Snapper in the side root.** The Browse/Restore tab of Btrfs Assistant lists
  the main system's snapshots and targets `@`. Do not use Restore there; consider removing the
  package inside the side root. The script warns about it.
- **Boot partition size.** `limine-snapper-sync` stops adding entries at about 85% usage. The
  script warns when the copied boot files would push it above 80% (`ESP_WARN_PERCENT`).
- **Existing `@_backup_*` subvolumes** (usually left by a snapshot restore) are listed in a note and
  never touched; they use disk space until you delete them.
- **Shared data.** Different application versions in the two roots can modify the shared `/home`
  in ways that affect the other root.
- **Locale.** The script forces `LC_ALL=C` because it parses tool output.
- If the script is killed with SIGKILL, remove `/var/lib/pacman/db.lck` and the temporary
  directory `/tmp/side-root-top.*` by hand.
- In testing, the splash screen with the motherboard logo appeared occasionally, after the
  bootloader menu, when booting a side root, and not on every boot. Nothing slow showed up in
  `systemd-analyze blame`, and the cause is unknown.

## Testing

```bash
sudo tests/run-tests.sh          # fake system, stub programs, 191 checks, touches nothing real
shellcheck create-side-root.sh
```

The test runner needs root (it creates device nodes and owners inside a scratch directory),
`python3`, `systemctl`, `systemd-escape`, `b2sum` and `flock`. It builds a fake root tree, btrfs
top level and boot partition in that scratch directory and runs the script against it with stubs
for `btrfs`, `pacman`, `snapper` and friends (the real `systemctl --root ... mask` and
`systemd-escape` are used). It covers a normal run, `--check`, `SEPARATE_LOGS` on and off,
rollback, name collisions, a second side root, changed kernel or packages after the lock,
`subvol=` and `subvolid=` handling, boot-partition mount points, localized pacman messages and the
removal script.

It tests the script's logic, **not** real btrfs, Limine or systemd behaviour. The script was also
exercised on one real CachyOS machine (btrfs, Limine, Snapper, `limine-snapper-sync`): creating,
booting, updating inside the side root, a kernel update in the main system while the side root
kept its frozen kernel, two side roots at once, and removal.

## Prior art

I looked for an existing tool that does this on CachyOS or another btrfs-based distribution and did
not find one. Related, but different problems: `limine-snapper-sync` and `grub-btrfs` add *read-only
snapshots* of the main system to the boot menu for recovery, and dual-root setups install a
second, independent system. This script creates a temporary *writable* branch of the running
system with a frozen kernel and its own boot files.

## AI assistance

The idea, the requirements and the real-world testing are mine. My background is in systems
administration, not software development. The code was written with heavy help from AI (Claude),
and was cross-checked against other AI reviewers. I can read bash at a basic level, so please read
the code and the plan the script prints before you trust it. Bug reports are welcome and I will
answer them as time allows. When you report a problem, please include the output of
`sudo ./create-side-root.sh --check` (it changes nothing).

The diagrams and demo animations in this README were also made with AI help. The terminal demos are
condensed and lightly reworded from real output, with names and IDs replaced.

## License

MIT, see [LICENSE](LICENSE).
