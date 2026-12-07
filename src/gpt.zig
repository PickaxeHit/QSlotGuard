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

pub const Copy = struct {
    header: Header,
    raw: [4096]u8,
    entries: []u8,
    pub fn deinit(self: Copy, a: Allocator) void { a.free(self.entries); }
};

pub const Side = struct {
    copy: ?Copy = null,
    reason: ?anyerror = null,
    pub fn deinit(self: Side, a: Allocator) void {
        if (self.copy) |c| c.deinit(a);
    }
};

pub const Health = enum { healthy, primary_bad, backup_bad, both_bad, conflict };

pub const Inspection = struct {
    primary: Side,
    backup: Side,
    geometry: block.Geometry,
    pub fn deinit(self: Inspection, a: Allocator) void {
        self.primary.deinit(a);
        self.backup.deinit(a);
    }
    pub fn health(self: Inspection) Health {
        if (self.primary.copy) |p| {
            if (self.backup.copy) |b| {
                return if (copiesAgree(p, b)) .healthy else .conflict;
            }
            return .backup_bad;
        }
        return if (self.backup.copy != null) .primary_bad else .both_bad;
    }
};

fn copiesAgree(p: Copy, b: Copy) bool {
    const x = p.header;
    const y = b.header;
    const size = le(u32, &p.raw, 12);
    return x.first == y.first and x.last == y.last and x.count == y.count and
        x.stride == y.stride and x.entries_crc == y.entries_crc and
        size == le(u32, &b.raw, 12) and
        std.mem.eql(u8, &x.disk_guid, &y.disk_guid) and
        std.mem.eql(u8, p.raw[92..size], b.raw[92..size]) and
        std.mem.eql(u8, p.entries, b.entries);
}

fn readCopy(a: Allocator, fd: c_int, g: block.Geometry, lba: u64) !Copy {
    var raw: [4096]u8 = @splat(0);
    try block.readAllAt(fd, raw[0..g.sector], lba * g.sector);
    const h = try parseHeader(raw[0..g.sector], lba, g.size / g.sector);
    const entries = try a.alloc(u8, @as(usize, h.count) * h.stride);
    errdefer a.free(entries);
    try block.readAllAt(fd, entries, h.table * g.sector);
    const parts = try parseParts(a, h, entries);
    a.free(parts);
    return .{ .header = h, .raw = raw, .entries = entries };
}

fn readSide(a: Allocator, fd: c_int, g: block.Geometry, lba: u64) !Side {
    const c = readCopy(a, fd, g, lba) catch |err| switch (err) {
        // I/O failures, unsupported formats and semantic policy failures are
        // not proof that a copy is corrupt; do not authorize recovery from them.
        error.BadSignature, error.BadHeaderCrc, error.BadEntriesCrc,
        error.BadHeaderSize, error.InvalidGeometry => return .{ .reason = err },
        else => return err,
    };
    return .{ .copy = c };
}

pub fn inspectFd(a: Allocator, fd: c_int, g: block.Geometry) !Inspection {
    if (g.sector != 512 and g.sector != 4096) return error.UnsupportedSectorSize;
    if (g.size % g.sector != 0 or g.size / g.sector < 6) return error.InvalidGeometry;
    const p = try readSide(a, fd, g, 1);
    errdefer p.deinit(a);
    const b = try readSide(a, fd, g, g.size / g.sector - 1);
    return .{ .primary = p, .backup = b, .geometry = g };
}

pub fn inspect(a: Allocator, path: [*:0]const u8, image_sector: u32) !Inspection {
    const fd = block.open(path, 0);
    if (fd < 0) return error.OpenFailed;
    defer _ = block.close(fd);
    return inspectFd(a, fd, try block.geometry(fd, image_sector));
}

pub const Recovery = struct {
    header: [4096]u8,
    header_lba: u64,
    table_lba: u64,
    entries: []const u8,
};

// Reconstruct a missing copy using only a fully validated source.
// The returned entries borrow the source allocation.
pub fn rebuild(source: Copy, g: block.Geometry, primary: bool) !Recovery {
    const sec: u64 = g.sector;
    if (sec != 512 and sec != 4096) return error.UnsupportedSectorSize;
    if (g.size % sec != 0 or g.size / sec < 6) return error.InvalidGeometry;
    const sectors = g.size / sec;
    var raw = source.raw;
    if (le(u32, &raw, 12) != 92) return error.UnsupportedHeaderExtension;
    const source_lba: u64 = if (primary) sectors - 1 else 1;
    const h = try parseHeader(raw[0..g.sector], source_lba, sectors);
    if (source.entries.len != @as(usize, h.count) * h.stride or crc(source.entries) != h.entries_crc)
        return error.BadEntriesCrc;
    const span = (@as(u64, source.entries.len) + sec - 1) / sec;
    if (span >= sectors - 1) return error.InvalidGeometry;
    const header_lba: u64 = if (primary) 1 else sectors - 1;
    const table_lba: u64 = if (primary) 2 else sectors - 1 - span;
    put(u64, &raw, 24, header_lba);
    put(u64, &raw, 32, source_lba);
    put(u64, &raw, 72, table_lba);
    put(u32, &raw, 16, 0);
    put(u32, &raw, 16, crc(raw[0..92]));
    _ = try parseHeader(raw[0..g.sector], header_lba, sectors);
    return .{ .header = raw, .header_lba = header_lba, .table_lba = table_lba, .entries = source.entries };
}

pub fn recovery(i_: Inspection) !?Recovery {
    return switch (i_.health()) {
        .healthy => null,
        .primary_bad => try rebuild(i_.backup.copy.?, i_.geometry, true),
        .backup_bad => try rebuild(i_.primary.copy.?, i_.geometry, false),
        .both_bad => error.NoValidGpt,
        .conflict => error.ConflictingGptCopies,
    };
}

pub fn load(a: Allocator, path: [*:0]const u8, image_sector: u32) ![]Part {
    const i_ = try inspect(a, path, image_sector);
    defer i_.deinit(a);
    switch (i_.health()) {
        .healthy => {
            const p = i_.primary.copy.?;
            return parseParts(a, p.header, p.entries);
        },
        .primary_bad => return error.PrimaryGptInvalid,
        .backup_bad => return error.BackupGptInvalid,
        .both_bad => return error.NoValidGpt,
        .conflict => return error.ConflictingGptCopies,
    }
}

pub fn printGuid(g: Guid) void {
    const order = [_]usize{3,2,1,0,5,4,7,6,8,9,10,11,12,13,14,15};
    for (order, 0..) |i,j| {
        if (j == 4 or j == 6 or j == 8 or j == 10) block.output(1, "-");
        block.print("{x:0>2}", .{g[i]});
    }
}
