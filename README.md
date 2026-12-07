# QSlotGuard

Qualcomm UFS A/B boot metadata inspection and maintenance, written in Zig.

## Build

Requires Zig 0.17.1.

    zig build -Doptimize=safe
    zig build -Dtarget=aarch64-linux-musl -Doptimize=safe
    zig build test

## CLI

    sudo qsg                    # running slot, both boot flags, Boot LU
    sudo qsg -s                 # preview activating opposite of running slot
    sudo qsg -s b -w            # activate B
    sudo qsg --write set-active # activate opposite of running slot
    sudo qsg -m                 # preview marking running slot successful
    sudo qsg mark-successful -w            # mark running slot successful
    sudo qsg recover --journal FILE
    sudo qsg recover --journal FILE -w

Only -w/--write enables metadata writes. Old --apply/--experimental/--prepare
flags are removed. Mark never marks a non-running slot. All previews are
read-only and create no journal. Actual live writes automatically store a
root-only durable journal under /var/lib/qsg/txn-XXXXXX/transaction.qsg unless
--journal FILE supplies a fresh path. Human-readable output goes to stdout;
errors go to stderr. Keep the journal accessible for recovery.

Diagnostics: current, discover, status, verify, preflight, ufs, repair.
Repair is diagnosis-only on real block devices. Explicit disk paths are
supported for status/verify/repair; live switching uses discovered topology.
Image commands also require -w to actually write. Example:

    qsg repair-image --sector-size 4096 disk.img -w
    qsg switch-images b --sector-size 4096 --journal txn.qsg lun0.img lun4.img -w
    qsg rollback-images txn.qsg lun0.img lun4.img -w

The optional --boot-state FILE models Boot LU as one byte '1' or '2'.
--stop-after N is a test-only interruption option and requires -w.
Live switch and mark have passed basic zhiyu hardware tests; OEM policies
may differ. Unknown/torn regions are refused during recovery. Cross-LU writes
are not hardware-atomic. Never reboot after an incomplete transaction.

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

### Lock contention

Live transactions acquire whole-LU advisory locks in discovery order, before any metadata write. Contended locks (EAGAIN/EWOULDBLOCK) and interrupted acquisitions (EINTR) retry at 100 ms intervals against one shared 10-second monotonic deadline. Other flock errors fail immediately with the device path and errno. A timeout releases acquired locks without starting the transaction. Live previews and check-only `recover` open the disks and BSG read-only and take shared disk locks. Write operations retain exclusive locks. Standalone preflight takes shared locks. These are cooperative locks, not mandatory kernel exclusivity.

### Termination signals

Once the recovery journal is durable and final preflight passes, the synchronous write path temporarily blocks SIGHUP, SIGINT, SIGQUIT, SIGPIPE and SIGTERM with pthread_sigmask. Rollback and regular-image repair also block them before metadata writes. The original mask is restored after verification and fd/lock cleanup, including on error. A pending signal with a terminating disposition can therefore end the process after a completed transaction (check state rather than assuming a signal exit means failure). Preflight remains interruptible. SIGKILL, SIGSTOP, I/O failures, kernel crashes and power loss are not prevented. The journal is retained; automatic recovery is not yet implemented.
