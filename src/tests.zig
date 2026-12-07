const std = @import("std");
const gpt = @import("gpt.zig");
const slot = @import("slot.zig");

test "CRC32 standard vector" {
    try std.testing.expectEqual(@as(u32, 0xcbf43926), gpt.crc("123456789"));
}
test "GPT header CRC and geometry" {
    var buf: [512]u8 = @splat(0);
    @memcpy(buf[0..8], "EFI PART");
    gpt.put(u32, &buf, 8, 0x10000);
    gpt.put(u32, &buf, 12, 92);
    gpt.put(u64, &buf, 24, 1);
    gpt.put(u64, &buf, 32, 999);
    gpt.put(u64, &buf, 40, 34);
    gpt.put(u64, &buf, 48, 966);
    gpt.put(u64, &buf, 72, 2);
    gpt.put(u32, &buf, 80, 128);
    gpt.put(u32, &buf, 84, 128);
    gpt.put(u32, &buf, 16, gpt.crc(buf[0..92]));
    _ = try gpt.parseHeader(&buf, 1, 1000);
    buf[56] ^= 1;
    try std.testing.expectError(error.BadHeaderCrc, gpt.parseHeader(&buf, 1, 1000));
}
test "GUID assignment ignores active bit and is idempotent" {
    const real: gpt.Guid = @splat(1);
    const p: gpt.Part = .{ .guid = real, .unique = @splat(2), .first = 1, .last = 2, .attrs = 0 };
    var q = p;
    q.guid = gpt.inactive_guid;
    const first = try slot.planGuid(.{ .a = p, .b = q }, .b);
    try std.testing.expectEqual(gpt.inactive_guid, first[0]);
    try std.testing.expectEqual(real, first[1]);
    var pa = p;
    pa.guid = first[0];
    q.guid = first[1];
    try std.testing.expectEqual(first, try slot.planGuid(.{ .a = pa, .b = q }, .b));
}
test "mark is idempotent and refuses unbootable" {
    const attrs = @as(u64, 0x3f) << 48;
    const next = try slot.markSuccessful(attrs);
    try std.testing.expectEqual(@as(u64, 0x7f) << 48, next);
    try std.testing.expectEqual(next, try slot.markSuccessful(next));
    try std.testing.expectError(error.UnbootableSlot, slot.markSuccessful(@as(u64, 1) << 55));
}
test "current slot parsing" {
    try std.testing.expectEqual(@as(?slot.Slot, .a), try slot.parseSlot("root=/dev/sda androidboot.slot_suffix=_a"));
    try std.testing.expectEqual(@as(?slot.Slot, .b), try slot.parseSlot("androidboot.slot_suffix = \"_b\"\n"));
    try std.testing.expectEqual(@as(?slot.Slot, null), try slot.parseSlot("root=/dev/sda"));
    try std.testing.expectError(error.ConflictingSlotSuffix, slot.parseSlot("androidboot.slot_suffix=_a androidboot.slot_suffix=_b"));
}

const discovery = @import("discovery.zig");

test "UFS topology boundary excludes other hosts" {
    const host = try discovery.hostOfBsg("/sys/devices/platform/ufs/host0/ufs-bsg0/bsg/ufs-bsg0", "ufs-bsg0");
    try std.testing.expectEqualStrings("/sys/devices/platform/ufs/host0", host);
    try std.testing.expect(discovery.belongs(host, "/sys/devices/platform/ufs/host0/target0:0:0/0:0:0:1"));
    try std.testing.expect(!discovery.belongs(host, "/sys/devices/platform/ufs/host01/target"));
    try std.testing.expect(!discovery.belongs(host, "/sys/devices/usb/host0/target"));
    try std.testing.expectEqual(@as(u8, 2), try discovery.parseBootId("0x02\n"));
    try std.testing.expectError(error.UnknownBootLun, discovery.parseBootId("3"));
}

test "boot LU classification depends on topology, not xbl prefix" {
    var p: gpt.Part = .{ .guid = @splat(1), .unique = @splat(2), .first = 1, .last = 2, .attrs = 0xc4000000000000, .boot_lun = 1 };
    var q = p;
    q.boot_lun = 2;
    try std.testing.expectEqual(slot.Mode.boot_lu, slot.mode(.{ .a = p, .b = q }));
    q.boot_lun = 0;
    try std.testing.expectEqual(slot.Mode.invalid, slot.mode(.{ .a = p, .b = q }));
    p.boot_lun = 0;
    q.guid = gpt.inactive_guid;
    try std.testing.expectEqual(slot.Mode.placeholder, slot.mode(.{ .a = p, .b = q }));
}

test "Linux ABL systemd slot suffix and conflicts" {
    try std.testing.expectEqual(@as(?slot.Slot, .b), try slot.parseSlot("quiet systemd.setenv=\"SLOT_SUFFIX=_b\""));
    try std.testing.expectEqual(@as(?slot.Slot, .a), try slot.parseSlot("systemd.setenv=SLOT_SUFFIX=_a"));
    try std.testing.expectEqual(@as(?slot.Slot, null), try slot.parseSlot("systemd.setenv=OTHER=value"));
    try std.testing.expectError(error.ConflictingSlotSuffix, slot.parseSlot("androidboot.slot_suffix=_a systemd.setenv=\"SLOT_SUFFIX=_b\""));
}
