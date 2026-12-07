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
test "active flags determine GUID direction, including active placeholder" {
    const real: gpt.Guid = @splat(1);
    var p: gpt.Part = .{ .guid = gpt.inactive_guid, .unique = @splat(2), .first = 1, .last = 2, .attrs = 0x1004000000000000 };
    var q = p;
    q.guid = real;
    q.attrs = 0x1000000000000000;
    const first = try slot.planActive(.{ .a = p, .b = q }, .b, false);
    try std.testing.expectEqual(real, first.guids[0]);
    try std.testing.expectEqual(gpt.inactive_guid, first.guids[1]);
    try std.testing.expectEqual(q.attrs, first.attrs[0]);
    try std.testing.expectEqual(p.attrs, first.attrs[1]);
    p.guid = first.guids[0]; p.attrs = first.attrs[0];
    q.guid = first.guids[1]; q.attrs = first.attrs[1];
    try std.testing.expectEqual(first, try slot.planActive(.{ .a = p, .b = q }, .b, false));
}
test "distinct GUID and boot retry transition preserve unrelated bits" {
    const p: gpt.Part = .{ .guid = @splat(1), .unique = @splat(2), .first = 1, .last = 2, .attrs = 0x1077000000000001 };
    var q = p;
    q.guid = @splat(3);
    q.attrs = 0x1072000000000002;
    const plan = try slot.planActive(.{ .a = p, .b = q }, .b, true);
    try std.testing.expectEqual(q.guid, plan.guids[0]);
    try std.testing.expectEqual(p.guid, plan.guids[1]);
    try std.testing.expectEqual(@as(u64, 0x1072000000000001), plan.attrs[0]);
    try std.testing.expectEqual(@as(u64, 0x103f000000000002), plan.attrs[1]);
}
test "boot LU flags retain bit 55, ambiguous and unused pairs" {
    var p: gpt.Part = .{ .guid = @splat(1), .unique = @splat(2), .first = 1, .last = 2, .attrs = 0x10c4000000000000, .boot_lun = 1 };
    var q = p;
    q.boot_lun = 2;
    q.attrs = 0x10c0000000000000;
    const plan = try slot.planActive(.{ .a = p, .b = q }, .b, false);
    try std.testing.expectEqual(p.guid, plan.guids[0]);
    try std.testing.expectEqual(q.attrs, plan.attrs[0]);
    try std.testing.expectEqual(p.attrs, plan.attrs[1]);
    p.attrs &= ~slot.active_mask;
    try std.testing.expect((try slot.planActive(.{ .a = p, .b = q }, .b, false)).skipped);
    try std.testing.expectError(error.UnknownActiveSlot, slot.planActive(.{ .a = p, .b = q }, .b, true));
    p.attrs |= slot.active_mask;
    q.attrs |= slot.active_mask;
    try std.testing.expectError(error.AmbiguousActiveSlot, slot.planActive(.{ .a = p, .b = q }, .b, false));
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

const ufs = @import("ufs.zig");
const block = @import("block.zig");

test "UFS query wire encoding and response validation" {
    const read = try ufs.queryBytes(null);
    const write = try ufs.queryBytes(2);
    try std.testing.expectEqual(@as(u8, 0x01), read[5]);
    try std.testing.expectEqual(@as(u8, 0x03), read[12]);
    try std.testing.expectEqual(@as(u8, 0x81), write[5]);
    try std.testing.expectEqual(@as(u8, 0x04), write[12]);
    try std.testing.expectEqualSlices(u8, &.{0,0,0,2}, write[20..24]);
    try std.testing.expectError(error.InvalidBootLun, ufs.queryBytes(0));
    try std.testing.expectError(error.InvalidBootLun, ufs.queryBytes(3));
    var reply = write;
    reply[0] = 0x36;
    _ = try ufs.decodeReply(reply, 4);
    try std.testing.expectError(error.InvalidQueryReply, ufs.decodeReply(reply, 3));
    reply[6] = 1;
    try std.testing.expectError(error.InvalidQueryReply, ufs.decodeReply(reply, 4));
}
test "block GPT write range cannot touch usable data or protective MBR" {
    const geom: block.Geometry = .{ .sector = 4096, .size = 4096*128 };
    try block.checkMetadataRange(geom, 6, 122, 4096, 4096);
    try block.checkMetadataRange(geom, 6, 122, 123*4096, 5*4096);
    try std.testing.expectError(error.UnalignedMetadataRange, block.checkMetadataRange(geom, 6, 122, 0, 4096));
    try std.testing.expectError(error.UnalignedMetadataRange, block.checkMetadataRange(geom, 6, 122, 4096, 128));
    try std.testing.expectError(error.OverlapsUsableArea, block.checkMetadataRange(geom, 6, 122, 5*4096, 2*4096));
    try std.testing.expectError(error.OverlapsUsableArea, block.checkMetadataRange(geom, 6, 122, 122*4096, 4096));
    try std.testing.expectError(error.UnalignedMetadataRange, block.checkMetadataRange(geom, 6, 122, 128*4096, 4096));
}

test "UFS write transition sequence and refusal paths" {
    const Mock = struct {
        value: u32 = 1,
        reads: usize = 0,
        writes: usize = 0,
        ignore_write: bool = false,
        fail_write: bool = false,
        fn query(self: *@This(), target: ?u32) !u32 {
            if (target) |v| {
                self.writes += 1;
                if (self.fail_write) return error.MockTransportFailure;
                if (!self.ignore_write) self.value = v;
                return 0;
            }
            self.reads += 1;
            return self.value;
        }
    };
    var m: Mock = .{};
    try ufs.transition(&m, 1, 2, Mock.query);
    try std.testing.expectEqual(@as(u32, 2), m.value);
    try std.testing.expectEqual(@as(usize, 2), m.reads);
    try std.testing.expectEqual(@as(usize, 1), m.writes);
    try ufs.transition(&m, 2, 2, Mock.query);
    try std.testing.expectEqual(@as(usize, 1), m.writes);
    try std.testing.expectError(error.BootLunChanged, ufs.transition(&m, 1, 2, Mock.query));
    try std.testing.expectEqual(@as(usize, 1), m.writes);
    m.ignore_write = true;
    try std.testing.expectError(error.BootLunReadbackMismatch, ufs.transition(&m, 2, 1, Mock.query));
    m.fail_write = true;
    try std.testing.expectError(error.MockTransportFailure, ufs.transition(&m, 2, 1, Mock.query));
    try std.testing.expectError(error.InvalidBootLun, ufs.writeBootLun("/dev/null", 0, 2));
}
test "block write primitive rejects non-block targets before pwrite" {
    const fd = block.open("/dev/null", 0);
    if (fd < 0) return error.OpenFailed;
    defer _ = block.close(fd);
    const geo: block.Geometry = .{ .sector = 4096, .size = 4096*128 };
    const bytes: [4096]u8 = @splat(0);
    try std.testing.expectError(error.NotBlockDevice, block.writeBlockMetadata(fd, geo, 6, 122, 4096, &bytes));
    try std.testing.expectError(error.NotBlockDevice, block.lockBlockDevice(fd));
    try std.testing.expectError(error.InvalidGeometry, block.checkMetadataRange(.{.sector=4096,.size=0}, 6, 122, 4096, 4096));
}

test "reactivating boot slot resets retry and success without exchanging GUIDs" {
    const p: gpt.Part = .{ .guid = @splat(1), .unique = @splat(2), .first = 1, .last = 2, .attrs = 0x10c4000000000001 };
    var q = p;
    q.guid = @splat(3);
    q.attrs = 0x1071000000000002;
    const plan = try slot.planActive(.{ .a = p, .b = q }, .a, true);
    try std.testing.expectEqual(p.guid, plan.guids[0]);
    try std.testing.expectEqual(q.guid, plan.guids[1]);
    try std.testing.expectEqual(@as(u64, 0x103f000000000001), plan.attrs[0]);
    try std.testing.expectEqual(@as(u64, 0x1072000000000002), plan.attrs[1]);
    var active = p;
    active.attrs = plan.attrs[0];
    q.attrs = plan.attrs[1];
    try std.testing.expectEqual(plan, try slot.planActive(.{ .a = active, .b = q }, .a, true));
}
