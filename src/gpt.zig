const std = @import("std");
const block = @import("block.zig");
pub const Allocator = std.mem.Allocator;
pub const Guid = [16]u8;
pub const inactive_guid: Guid = .{ 0xd4, 0x6c, 0x03, 0x77, 0xd5, 0x03, 0xbb, 0x42, 0x8e, 0xd1, 0x37, 0xe5, 0xa8, 0x8b, 0xaa, 0x34 };
pub const zero_guid: Guid = @splat(0);

pub fn le(comptime T: type, b: []const u8, off: usize) T {
    return std.mem.readInt(T, b[off..][0..@sizeOf(T)], .little);
}
pub fn put(comptime T: type, b: []u8, off: usize, value: T) void {
    std.mem.writeInt(T, b[off..][0..@sizeOf(T)], value, .little);
}
pub fn crc(b: []const u8) u32 {
    return std.hash.Crc32.hash(b);
}

pub const Header = struct {
    current: u64, backup: u64, first: u64, last: u64,
    disk_guid: Guid, table: u64, count: u32, stride: u32, entries_crc: u32,
};

pub fn parseHeader(b: []u8, lba: u64, sectors: u64) !Header {
    if (b.len < 92 or !std.mem.eql(u8, b[0..8], "EFI PART")) return error.BadSignature;
    if (le(u32, b, 8) != 0x10000 or le(u32, b, 20) != 0) return error.UnsupportedHeader;
    const size = le(u32, b, 12);
    if (size < 92 or size > b.len) return error.BadHeaderSize;
    const saved = le(u32, b, 16);
    put(u32, b, 16, 0);
    const calculated = crc(b[0..size]);
    put(u32, b, 16, saved);
    if (saved != calculated) return error.BadHeaderCrc;
    const h: Header = .{
        .current = le(u64, b, 24), .backup = le(u64, b, 32),
        .first = le(u64, b, 40), .last = le(u64, b, 48),
        .disk_guid = b[56..72].*, .table = le(u64, b, 72),
        .count = le(u32, b, 80), .stride = le(u32, b, 84), .entries_crc = le(u32, b, 88),
    };
    if (h.current != lba or h.backup >= sectors or h.backup == lba or
        h.first < 2 or h.first > h.last or h.last >= sectors - 1 or
        h.count == 0 or h.stride < 128 or h.stride % 128 != 0 or h.table < 2)
        return error.InvalidGeometry;
    const bytes = @as(u64, h.count) * h.stride;
    if (bytes > 16 * 1024 * 1024) return error.TableTooLarge;
    const span = (bytes + b.len - 1) / b.len;
    if (h.table >= sectors or span > sectors - h.table) return error.InvalidGeometry;
    if (lba == 1) {
        if (h.backup != sectors - 1 or h.table + span > h.first) return error.InvalidGeometry;
    } else if (lba != sectors - 1 or h.backup != 1 or h.table <= h.last or h.table + span > lba)
        return error.InvalidGeometry;
    return h;
}

pub const Part = struct {
    name: [36]u8 = @splat(0),
    len: usize = 0,
    guid: Guid,
    unique: Guid,
    first: u64,
    last: u64,
    attrs: u64,
    // null for explicit disk/image inputs without verified UFS topology.
    boot_lun: ?u8 = null,
    pub fn label(p: *const Part) []const u8 { return p.name[0..p.len]; }
    pub fn active(p: Part) bool { return p.attrs & (@as(u64, 1) << 50) != 0; }
    pub fn successful(p: Part) bool { return p.attrs & (@as(u64, 1) << 54) != 0; }
    pub fn unbootable(p: Part) bool { return p.attrs & (@as(u64, 1) << 55) != 0; }
    pub fn retries(p: Part) u3 { return @truncate(p.attrs >> 51); }
};

pub fn parseParts(a: Allocator, h: Header, table: []const u8) ![]Part {
    if (table.len != @as(usize, h.count) * h.stride or crc(table) != h.entries_crc)
        return error.BadEntriesCrc;
    const parts = try a.alloc(Part, h.count);
    defer a.free(parts);
    var n: usize = 0;
    for (0..h.count) |i| {
        const e = table[i * h.stride ..][0..h.stride];
        if (std.mem.eql(u8, e[0..16], &zero_guid)) continue;
        var p: Part = .{
            .guid = e[0..16].*, .unique = e[16..32].*,
            .first = le(u64, e, 32), .last = le(u64, e, 40), .attrs = le(u64, e, 48),
        };
        if (p.first < h.first or p.last > h.last or p.first > p.last or
            std.mem.eql(u8, &p.unique, &zero_guid)) return error.InvalidPartition;
        // Qualcomm boot labels are ASCII. Non-ASCII labels are rejected rather than lossy-decoded.
        for (0..36) |j| {
            const ch = le(u16, e, 56 + j * 2);
            if (ch == 0) break;
            if (ch < 32 or ch > 126) return error.UnsupportedLabel;
            p.name[p.len] = @intCast(ch);
            p.len += 1;
        }
        for (parts[0..n]) |q| {
            if (p.first <= q.last and q.first <= p.last) return error.OverlappingPartitions;
            if (std.mem.eql(u8, &p.unique, &q.unique)) return error.DuplicateUniqueGuid;
            if (p.len != 0 and std.mem.eql(u8, p.label(), q.label())) return error.DuplicateLabel;
        }
        parts[n] = p;
        n += 1;
    }
    return a.dupe(Part, parts[0..n]);
}

pub fn load(a: Allocator, path: [*:0]const u8, image_sector: u32) ![]Part {
    const fd = block.open(path, 0);
    if (fd < 0) return error.OpenFailed;
    defer _ = block.close(fd);
    const g = try block.geometry(fd, image_sector);
    const sec: u64 = g.sector;
    if (g.size % sec != 0 or g.size / sec < 6) return error.InvalidGeometry;
    const sectors = g.size / sec;
    var pbuf: [4096]u8 = undefined;
    var bbuf: [4096]u8 = undefined;
    try block.readAllAt(fd, pbuf[0..g.sector], sec);
    try block.readAllAt(fd, bbuf[0..g.sector], (sectors - 1) * sec);
    const p = try parseHeader(pbuf[0..g.sector], 1, sectors);
    const b = try parseHeader(bbuf[0..g.sector], sectors - 1, sectors);
    if (p.first != b.first or p.last != b.last or p.count != b.count or
        p.stride != b.stride or p.entries_crc != b.entries_crc or
        !std.mem.eql(u8, &p.disk_guid, &b.disk_guid)) return error.HeaderMismatch;
    const len = @as(usize, p.count) * p.stride;
    const pt = try a.alloc(u8, len);
    defer a.free(pt);
    const bt = try a.alloc(u8, len);
    defer a.free(bt);
    try block.readAllAt(fd, pt, p.table * sec);
    try block.readAllAt(fd, bt, b.table * sec);
    if (!std.mem.eql(u8, pt, bt)) return error.EntryMismatch;
    return parseParts(a, p, pt);
}

pub fn printGuid(g: Guid) void {
    const order = [_]usize{3,2,1,0,5,4,7,6,8,9,10,11,12,13,14,15};
    for (order, 0..) |i,j| {
        if (j == 4 or j == 6 or j == 8 or j == 10) block.output(1, "-");
        block.print("{x:0>2}", .{g[i]});
    }
}
