# QSlotGuard

Qualcomm-specific A/B boot metadata inspection and maintenance, written in Zig.
CLI: `qsg`. Initial target: Qualcomm UFS devices on Linux.

## Build

Requires Zig 0.17.1. No Meson/CMake.

    zig build -Doptimize=safe
    zig build test
    zig-out/bin/qsg --help

## Current milestone (read-only)

    qsg current
    qsg discover
    sudo qsg status
    sudo qsg verify
    sudo qsg repair
    sudo qsg ufs
    sudo qsg set-active b
    sudo qsg mark-successful

By default discover exactly one UFS BSG controller and its SCSI disks via sysfs, requiring one Boot LU A and one Boot LU B. Other SCSI controllers are excluded. Explicit disk paths remain available for diagnostics and images; they do not establish verified Boot LU topology. Image files may use `--sector-size 512` or `--sector-size 4096` before the paths. Block geometry is read from the kernel. `set-active` and `mark-successful` are **read-only plans**; they never write GPT or UFS attributes. The latter uses the actual running slot from cmdline/bootconfig (including Linux ABL's systemd.setenv SLOT_SUFFIX); never falls back to GPT Active. `-m` is an alias.

GPT validation checks both headers, CRCs, entry arrays, geometry, and partition ranges. The read-only candidate planner uses the active bit, not the placeholder GUID, as the source of GUID identity. Equal GUIDs remain equal; distinct GUIDs are exchanged when the active slot changes. Non-boot pairs preserve all bits except Active. The boot pair candidate follows the OnePlus SM8750 ABL observations (new boot byte 0x3f, old priority lowered to 2 while preserving retries and success). Verified Boot LU pairs retain identical GUIDs and preserve non-active bits. Ambiguous active flags, inconsistent direction, and a GPT/Boot LU mismatch block or warn; pairs with neither active are skipped, except boot, which fails closed. No active-slot fallback or OEM write authority is inferred. Success-flag planning remains restricted to boot. This candidate is not validated against Lenovo ABL.

The UFS command reads bBootLunEn via SG_IO v4, without invoking external utilities. No ABL runtime service or qbootctl dependency.

No block-device writes or automatic boot services are provided in this milestone. `qsg repair` independently validates both GPTs and reports healthy, single-copy corruption, double corruption, or conflict. Single-copy recovery computes a canonical destination outside the usable area and reconstructs the header CRC. Both valid but differing copies are never resolved automatically. I/O failures and unsupported formats are not treated as corruption.

For explicitly selected regular test images, `qsg repair-image --sector-size 4096 disk.img` repairs only a single invalid GPT copy. It locks the file, writes entries and syncs before writing and syncing the header, and independently revalidates both copies. It rejects block devices; use only on disposable images. A healthy image is unchanged. No automatic repair is invoked by set-active or mark-successful. Future write support needs OEM GPT/UFS before-after captures and fault-injection testing.

## References

- https://android.googlesource.com/platform/hardware/qcom/bootctrl/
- https://www.kernel.org/doc/html/latest/scsi/ufs.html
- https://uefi.org/specifications

## Upstream review notes

The following proposals are useful references for evaluating the read-only planner. They are not a verified Lenovo firmware policy:

- [qbootctl #7](https://github.com/linux-msm/qbootctl/pull/7): inactive-GUID heuristic and per-disk grouping.
- [qbootctl #10](https://github.com/linux-msm/qbootctl/pull/10): active-flag-based GUID assignment, including distinct dormant GUIDs.
- [qbootctl #11](https://github.com/linux-msm/qbootctl/pull/11): SM8550 firmware pairs, Linux ABL slot suffix, cross-LUN handling and xbl_config availability.
- [SM8750 differential observations](https://github.com/linux-msm/qbootctl/pull/11#issuecomment-7461903299): OnePlus Pad 3 stock ABL observations; not a Lenovo capture.
- [qbootctl #12](https://github.com/linux-msm/qbootctl/pull/12): validate both GPT copies, safe geometry, pre-resolve paths, and avoid interrupted updates.

Before enabling any live write, compare OEM before/after metadata on the specific platform. Keep boot selection, GUID identity, and attribute interpretation separate. A valid CRC is not sufficient to establish correct OEM policy.

Run GPT recovery integration tests with `python3 tests/gpt_repair.py zig-out/bin/qsg`. Fixtures use disposable regular files and exercise both sector sizes, single-header and entry corruption, illegal backup layout, double corruption, valid-but-conflicting copies, unsupported formats, and non-regular target rejection. Successful recovery must reproduce the original image byte for byte.

## Experimental image transactions

`qsg switch-images b --sector-size 4096 --journal transaction.qsg lun0.img lun4.img` applies the candidate policy to regular images only. All images must have healthy GPTs; all pairs are validated before the journal is created. The journal contains original and proposed GPT metadata, file identity and SHA256; it is persisted before image writes. Each changed copy is written entries first, header second, with fsync/readback after each region. `qsg rollback-images transaction.qsg lun0.img lun4.img` rolls back recorded states only, using the same file order and identity. `--stop-after N` injects a stop after N persisted regions for tests. Journals are never silently overwritten. This models GPT transactions, not UFS hardware state or actual power failure; an unrecognized torn region is refused. Use disposable regular files only. No live block-device write path is enabled.

Run `python3 tests/slot_transaction.py zig-out/bin/qsg` for cross-image A/B transitions, checkpoint rollback, journal corruption, identity mismatch, unknown region refusal, and preflight tests.

## Live backend preparation

`qsg preflight` checks the discovered UFS whole-disk block nodes, strict kernel geometry, BLKROGET, block identity, validated GPT and full logical-sector metadata ranges. It opens read-only. The block metadata write primitive checks bounds and syncs; UFS WRITE_ATTR supports only Boot LU A/B, with expected-value check and independent readback. The standalone write primitives are not exposed as CLI commands. Live apply/rollback still require durable UFS state in the transaction journal and device-specific policy verification. A preflight pass is not proof that live writes succeed.

## Experimental combined GPT + Boot LU transactions

The v2 journal records every GPT copy (including unchanged ones), original/target Boot LU, disk and BSG or simulator identity. GPT is verified across all LUs before the Boot LU transition. Recovery checks old/new recorded bytes and the original/new layouts, then restores GPT before Boot LU. It refuses unrecognized bytes or identities. A SHA256 is an integrity check, not authentication. The lock is advisory only. `switch-images ... --boot-state FILE` models the boot attribute as a one-byte regular file containing 1 or 2. Live `set-active b --prepare --journal FILE` creates a recovery journal without GPT/UFS writes. Live `set-active b --apply --journal FILE --experimental` is an opt-in, not Lenovo-validated; use a fresh durable journal path and an independently available recovery route. `recover --journal FILE` is check-only; `recover --journal FILE --apply --experimental` restores known states. Never reboot if the transaction reports an error. Actual hardware writes and arbitrary torn-sector recovery have not been validated.

Experimental live marking: `qsg -m --apply --journal FILE --experimental` requires the running slot from bootconfig/cmdline to match GPT Active and the hardware Boot LU. It sets only boot's Successful bit, preserves retry count and all other entries, and never sends WRITE_ATTR. `-m --prepare --journal FILE` only prepares a journal. Use a unique journal path. The simulator's `mark-image` exercises the same transaction logic.

### Lock contention

Live transactions acquire whole-LU advisory locks in discovery order, before any metadata write. Contended locks (EAGAIN/EWOULDBLOCK) and interrupted acquisitions (EINTR) retry at 100 ms intervals against one shared 10-second monotonic deadline. Other flock errors fail immediately with the device path and errno. A timeout releases acquired locks without starting the transaction. Live `--prepare` and check-only `recover` open the disks and BSG read-only and take shared disk locks; the journal itself may be written by prepare. Write operations retain exclusive locks. Standalone preflight takes shared locks. These are cooperative locks, not mandatory kernel exclusivity.

### Termination signals

Once the recovery journal is durable and final preflight passes, the synchronous write path temporarily blocks SIGHUP, SIGINT, SIGQUIT, SIGPIPE and SIGTERM with pthread_sigmask. Rollback and regular-image repair also block them before metadata writes. The original mask is restored after verification and fd/lock cleanup, including on error. A pending signal with a terminating disposition can therefore end the process after a completed transaction (check state rather than assuming a signal exit means failure). Preflight remains interruptible. SIGKILL, SIGSTOP, I/O failures, kernel crashes and power loss are not prevented. The journal is retained; automatic recovery is not yet implemented.
