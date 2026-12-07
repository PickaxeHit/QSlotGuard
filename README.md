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
    sudo qsg ufs
    sudo qsg set-active b
    sudo qsg mark-successful

By default discover exactly one UFS BSG controller and its SCSI disks via sysfs, requiring one Boot LU A and one Boot LU B. Other SCSI controllers are excluded. Explicit disk paths remain available for diagnostics and images; they do not establish verified Boot LU topology. Image files may use `--sector-size 512` or `--sector-size 4096` before the paths. Block geometry is read from the kernel. `set-active` and `mark-successful` are **read-only plans**; they never write GPT or UFS attributes. The latter uses the actual running slot from cmdline/bootconfig (including Linux ABL's systemd.setenv SLOT_SUFFIX); never falls back to GPT Active. `-m` is an alias.

GPT validation checks both headers, CRCs, entry arrays, geometry, and partition ranges. GUID plans identify the Qualcomm inactive type GUID (77036cd4-03d5-42bb-8ed1-37e5a88baa34), report equal and unknown GUID pairs separately, and identify Boot LU pairs by unit_descriptor/boot_lun_id rather than a partition-name prefix. Inconsistent placeholder GUID/Active pairs are skipped. Distinct GUID pairs are preserved and flagged for OEM policy validation in planning commands. Success-flag planning is restricted to the ordinary boot pair with verified topology. This is a candidate policy, not yet an OEM-verified complete slot switch. The attribute update policy is still pending per-device differential validation.

The UFS command reads bBootLunEn via SG_IO v4, without invoking external utilities. No ABL runtime service or qbootctl dependency.

No production writes or automatic boot services are provided in this milestone. Future write support needs OEM GPT/UFS before-after captures and fault-injection testing.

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
