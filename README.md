# QSlotGuard

`qsg` is a Qualcomm-specific A/B boot metadata inspector and maintenance utility, written in Zig. Initial development targets Linux on Qualcomm UFS devices. It does not depend on qbootctl or ABL services.

Development status: experimental; do not use on a production boot device until its OEM slot metadata policy has been verified. The first milestone is read-only GPT/UFS inspection and image-backed tests. Actual hardware writes are deliberately disabled until device-specific behavior is verified.

Build with Zig 0.14.1: `zig build -Doptimize=ReleaseSafe`; tests: `zig build test`.
