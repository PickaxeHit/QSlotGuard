# QSlotGuard

Version 0.1.0 · [0BSD license](LICENSE)

QSlotGuard (`qsg`) is a Linux command-line utility for inspecting and managing
A/B boot-slot metadata on Qualcomm UFS devices. It operates on GPT entries and
the UFS `bBootLunEn` attribute directly, without qbootctl, Android's boot HAL,
or an ABL runtime service.

Changes are previewed by default. Actual writes require explicit opt-in and
are protected by a durable recovery journal.

## Compatibility

- Tested hardware: Lenovo Legion Tab TB378FC (`zhiyu`), Snapdragon 8 Elite
  (SM8750), running Linux.
- Release architectures: ARMv7 hard-float and AArch64 Linux. Native x86-64 Linux is supported for development and testing.
- Supported GPT logical sector sizes: 512 and 4096 bytes.
- Live operations require a kernel with UFS BSG support, access to the UFS BSG
  node and whole-LU block devices, and a discoverable running-slot suffix in
  the kernel command line or bootconfig.

The slot policy has been exercised on zhiyu, including real A/B transitions
and marking a successful boot. Other Qualcomm platforms and OEM bootloaders
may use different metadata conventions. A valid GPT is not sufficient to
establish compatibility with a particular bootloader.

## Build and install

Requires Zig 0.17.1. No external build system is required.

```sh
zig build -Doptimize=safe
sudo install -m 0755 zig-out/bin/qsg /usr/local/bin/qsg
```

For a standalone, statically linked AArch64 Linux executable:

```sh
zig build -Dtarget=aarch64-linux-musl -Doptimize=safe
```

For ARMv7, use `arm-linux-musleabihf` with `-Dcpu=cortex_a7`. Tagged releases include glibc-linked dynamic and musl-linked static binaries
for both ARM architectures, with SHA-256 checksums. Static linking does not
remove the kernel and device-access requirements.

## Quick start

Run live commands with the privileges required to access the UFS devices.

```sh
sudo qsg                        # Inspect current slot and A/B flags
sudo qsg -s                     # Preview activating the other slot
sudo qsg -s -w                  # Activate the other slot
sudo qsg -s a -w                # Explicitly activate slot A
sudo qsg -m                     # Preview marking the running slot successful
sudo qsg -m -w                  # Mark the running slot successful
```

`set-active` changes the boot selection; it does not reboot the system.
The default target is the opposite of the **running** slot, not the
opposite of the currently selected next-boot slot. Repeating the command
before reboot therefore does not toggle back. Activating any slot sets its
priority to 3 and retry count to 7, sets Active, and clears Successful and
Unbootable, including when the selected slot is already active. The other
slot's priority becomes 2 and its Active bit is cleared; its other boot
flags are preserved.

Example status output:

```text
Current slot: a
Slot a: active=true successful=true unbootable=false retry=6 priority=3 attrs=0x0077000000000000
Slot b: active=false successful=false unbootable=false retry=7 priority=2 attrs=0x003a000000000000
Boot LU: 1
```

## Command reference

| Command | Description |
| --- | --- |
| `qsg` | Show the running slot, both boot partitions' flags and Boot LU. |
| `qsg -s\|set-active [a\|b]` | Preview activating a slot. Defaults to the other running slot. |
| `qsg -m\|mark-successful` | Preview marking the running slot successful. |
| `qsg recover --journal FILE` | Validate a recovery journal against the current device state. |
| `qsg current` | Print the running slot (`a` or `b`). |
| `qsg discover` | Show the discovered UFS controller, BSG node and LU topology. |
| `qsg status` | List GPT partition type GUIDs, attributes and A/B pairs. |
| `qsg verify` | Check both GPT copies and A/B pair consistency. |
| `qsg preflight` | Check live-device geometry, writability and GPT metadata ranges. |
| `qsg ufs [BSG_DEVICE]` | Read the UFS Boot LU attribute. |
| `qsg repair` | Diagnose GPT damage and report a repair candidate; never writes a live device. |
| `qsg -h\|--help` | Display command help. |
| `qsg -V\|--version` | Display version. |

### Options

- `-w`, `--write`: enable actual writes for a modifying command.
  Without this flag, no GPT or UFS metadata is changed and no recovery
  journal is created.
- `--journal FILE`: specify a fresh journal path for a live slot change,
  or the existing journal to inspect or restore with `recover`.
- `--sector-size 512|4096`: logical sector size for image inspection and
  image operations. Live block-device geometry is obtained from the kernel.

The short and long command names may be mixed with either write flag.
Combined short options such as `-sw` are not supported.

## Boot success service

After booting the selected slot, mark it successful once the system has
reached an appropriate operational milestone. Until then, the bootloader may
consume retry attempts and eventually fall back to a previously successful
slot. `mark-successful` validates the running slot, GPT Active flag and Boot
LU before setting Successful. An already successful slot is unchanged.

Optional service files are provided in [contrib/](contrib/). They use
`/usr/bin/qsg` (adjust the executable path for a local installation).
Enable them only on compatible devices, after disabling any other service
that writes slot metadata. The supplied services do not replace application-
specific boot-health checks; systems that require additional checks should
order the mark operation after them.

### systemd

```sh
sudo install -Dm644 contrib/systemd/qsg-mark-successful.service \
  /usr/lib/systemd/system/qsg-mark-successful.service
sudo systemctl daemon-reload
sudo systemctl enable qsg-mark-successful.service
```

The oneshot unit runs on normal multi-user boot after local filesystems are
available. It does not run in the initramfs.

### runit (Void Linux)

```sh
sudo install -Dm755 contrib/runit/qsg-mark-successful/run \
  /etc/sv/qsg-mark-successful/run
sudo install -Dm755 contrib/runit/qsg-mark-successful/finish \
  /etc/sv/qsg-mark-successful/finish
sudo ln -s /etc/sv/qsg-mark-successful /etc/runit/runsvdir/default/
```

The service performs one attempt when the default runlevel starts, then
requests the down state without creating a persistent `down` file. It runs
again on the next boot. Inspect errors and device state before manually
retrying a failed operation. The default runlevel may already be active
when the symlink is created.

## Recovery journal

Normal diagnostic output goes to stdout; errors go to stderr. The recovery
journal is a separate binary write-ahead record, containing the original and
proposed GPT metadata, device identities, original and target Boot LU values,
and a SHA-256 integrity checksum.

Before a live write, QSlotGuard creates a durable journal at:

```text
/var/lib/qsg/txn-XXXXXX/transaction.qsg
```

The path is printed to stdout. A custom path can be supplied:

```sh
sudo qsg set-active b --write --journal /path/to/switch.qsg
```

Use a persistent, writable filesystem and a path that does not already exist.
The default directory is root-owned and private. Journals are retained after
success as well as failure; there is no automatic journal cleanup.

To inspect a recorded transaction or explicitly roll it back:

```sh
sudo qsg recover --journal /path/to/transaction.qsg
sudo qsg recover --journal /path/to/transaction.qsg --write
```

Recovery checks device identity, recorded GPT layouts, checksums and current
metadata before writing. It restores the recorded original state, rather
than performing another slot switch. Unrecognized or partially torn regions
are refused. A journal may no longer match after a subsequent boot or other
metadata changes; do not blindly replay an old journal.

If an actual write fails, do not reboot until the state has been inspected.
Recovery requires an independently accessible Linux environment and the
journal. A journal alone cannot guarantee that a device will remain bootable.

## Transaction model

QSlotGuard discovers the UFS controller and Boot LU topology through sysfs.
Live operations require a single unambiguous UFS controller and validate the
GPT metadata of its discovered LUs before starting a write.

1. Acquire exclusive advisory locks for the participating LUs. Lock contention
   retries at 100 ms intervals with a shared 10-second acquisition deadline.
2. Validate GPT copies, device geometry, partition pairs and Boot LU selection.
3. Calculate the new metadata and persist the recovery journal.
4. Write GPT entries before their corresponding headers, normally updating the
   backup copy before the primary copy. Synchronize and read back each changed
   region.
5. Verify all GPTs, then change and read back the UFS Boot LU attribute when
   required.
6. Release locks and retain the journal.

Type GUIDs follow the active slot for ordinary A/B pairs; the topology-aware
Boot LU pairs retain their firmware GUIDs. Marking a successful boot is
restricted to the actual running, active boot partition and preserves its
retry count, priority, and other flags. It does not write the Boot LU attribute.

During critical writes and rollback, ordinary termination signals (SIGHUP,
SIGINT, SIGQUIT, SIGPIPE and SIGTERM) are temporarily blocked and the original
signal mask is restored afterward. A pending signal can terminate the process
after a successful transaction, so inspect the state rather than treating a
signal exit alone as proof of failure.

These measures do not provide hardware atomicity across LUs. SIGKILL, SIGSTOP,
power loss, kernel crashes and I/O failures remain possible. Automatic
recovery and arbitrary torn-sector recovery are not implemented. Advisory
locks only coordinate cooperating processes.

## Development and testing

```sh
zig build test -Doptimize=safe
zig build -Doptimize=safe
python3 tests/gpt_repair.py zig-out/bin/qsg
python3 tests/slot_transaction.py zig-out/bin/qsg
```

The integration suite uses disposable regular files, including an optional
one-byte Boot LU simulator. Signal-injection tests use a C compiler (or
`zig cc`) and a dynamically linked test executable with LD_PRELOAD.

Image commands are separate from live-device operations:

```sh
qsg repair-image --sector-size 4096 disk.img --write
qsg switch-images b --sector-size 4096 --journal txn.qsg lun0.img lun4.img --write
qsg rollback-images txn.qsg lun0.img lun4.img --write
qsg mark-image b --sector-size 4096 --journal mark.qsg --boot-state boot-lu lun0.img lun4.img --write
```

`--boot-state FILE` models the Boot LU as a single ASCII byte (`1` or `2`).
`--stop-after N` injects a transaction interruption at a specified checkpoint
for image tests and requires the write flag. All image operations preview by
default and reject non-regular targets.

Tests cover both GPT sector sizes, damaged-copy detection and recovery,
A/B transitions, idempotence, journal validation, interrupted transactions,
lock contention, termination signals and explicit write gating. GitHub
Actions runs the native test suite and verifies both dynamic and static ARM
builds with QEMU image tests.

## References

- [Android Qualcomm boot control HAL](https://android.googlesource.com/platform/hardware/qcom/bootctrl/)
- [Qualcomm ABL slot attribute implementation](https://github.com/SHIFTPHONES/android_bootable_bootloader_edk2/blob/sos-3.x/QcomModulePkg/Library/BootLib/PartitionTableUpdate.c#L1379)
- [Linux UFS documentation](https://www.kernel.org/doc/html/latest/scsi/ufs.html)
- [UEFI specifications](https://uefi.org/specifications)
- [linux-msm/qbootctl](https://github.com/linux-msm/qbootctl)
- [SM8750 slot metadata observations](https://github.com/linux-msm/qbootctl/pull/11#issuecomment-7461903299)

The OEM observations and upstream implementation discussions inform the slot
policy and recovery design; they do not establish compatibility with every
Qualcomm device.
