# QSlotGuard

Qualcomm-specific A/B boot metadata inspection and maintenance, written in Zig.
CLI: `qsg`. Initial target: Qualcomm UFS devices on Linux.

## Build

Requires Zig 0.17.1. No Meson/CMake.

    zig build -Doptimize=ReleaseSafe
    zig build test
    zig-out/bin/qsg --help

## Current milestone (read-only)

    qsg current
    sudo qsg status /dev/sda /dev/sdb /dev/sdc
    sudo qsg verify /dev/sda /dev/sdb /dev/sdc
    sudo qsg ufs /dev/bsg/ufs-bsg0
    sudo qsg set-active b /dev/sda /dev/sdb /dev/sdc
    sudo qsg mark-successful /dev/sda /dev/sdb /dev/sdc

Supply all relevant GPT LUNs explicitly. Image files may use `--sector-size 512` or `--sector-size 4096` before the paths. Block geometry is read from the kernel. `set-active` and `mark-successful` are **read-only plans**; they never write GPT or UFS attributes. The latter uses the actual running slot from cmdline/bootconfig; never falls back to GPT Active. `-m` is an alias.

GPT validation checks both headers, CRCs, entry arrays, geometry, and partition ranges. GUID plans identify the Qualcomm inactive type GUID (77036cd4-03d5-42bb-8ed1-37e5a88baa34), report equal and unknown GUID pairs separately, and exclude XBL-prefixed partitions from automatic GUID changes. This is a candidate policy, not yet an OEM-verified complete slot switch. The attribute update policy is still pending per-device differential validation.

The UFS command reads bBootLunEn via SG_IO v4, without invoking external utilities. No ABL runtime service or qbootctl dependency.

No production writes or automatic boot services are provided in this milestone. Future write support needs OEM GPT/UFS before-after captures and fault-injection testing.

## References

- https://android.googlesource.com/platform/hardware/qcom/bootctrl/
- https://www.kernel.org/doc/html/latest/scsi/ufs.html
- https://uefi.org/specifications
