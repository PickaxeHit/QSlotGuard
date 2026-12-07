const std = @import("std");
const gpt = @import("gpt.zig");
const block = @import("block.zig");
const slot = @import("slot.zig");
const a = std.heap.c_allocator;
const magic = "QSGIMG01";
const max_journal: usize = 128 * 1024 * 1024;
const Region = struct { disk: usize, off: u64, old: []u8, new: []u8 };
const Disk = struct { fd: c_int, info: gpt.Inspection };
const Located = struct { disk: usize, part: gpt.Part };
const List = std.ArrayList(Region);

fn eq(x: []const u8, y: []const u8) bool { return std.mem.eql(u8, x, y); }
fn freeRegions(regions: *List) void {
    for (regions.items) |r| { a.free(r.old); a.free(r.new); }
    regions.deinit(a);
}
fn closeDisks(disks: *std.ArrayList(Disk)) void {
    for (disks.items) |d| { d.info.deinit(a); _ = block.close(d.fd); }
    disks.deinit(a);
}
fn addRegion(regions: *List, disk: usize, off: u64, old: []const u8, new: []const u8) !void {
    if (old.len != new.len) return error.InvalidRegion;
    if (eq(old, new)) return;
    const x = try a.dupe(u8, old);
    errdefer a.free(x);
    const y = try a.dupe(u8, new);
    errdefer a.free(y);
    try regions.append(a, .{ .disk = disk, .off = off, .old = x, .new = y });
}
fn appendInt(buf: *std.ArrayList(u8), comptime T: type, n: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    gpt.put(T, &bytes, 0, n);
    try buf.appendSlice(a, &bytes);
}
fn updateEntry(entries: []u8, h: gpt.Header, p: gpt.Part, guid: gpt.Guid, attrs: u64) !void {
    for (0..h.count) |i| {
        const e = entries[i*h.stride..][0..h.stride];
        if (eq(e[0..16], &gpt.zero_guid) or !eq(e[16..32], &p.unique)) continue;
        if (!eq(e[0..16], &p.guid) or gpt.le(u64, e, 48) != p.attrs) return error.EntryChanged;
        @memcpy(e[0..16], &guid);
        gpt.put(u64, e, 48, attrs);
        return;
    }
    return error.MissingEntry;
}
fn addCopy(regions: *List, disk: usize, c: gpt.Copy, sec: u32, entries: []const u8) !void {
    var raw = c.raw;
    const size = gpt.le(u32, &raw, 12);
    if (size != 92) return error.UnsupportedHeaderExtension;
    gpt.put(u32, &raw, 88, gpt.crc(entries));
    gpt.put(u32, &raw, 16, 0);
    gpt.put(u32, &raw, 16, gpt.crc(raw[0..size]));
    try addRegion(regions, disk, c.header.table * sec, c.entries, entries);
    try addRegion(regions, disk, c.header.current * sec, c.raw[0..sec], raw[0..sec]);
}
fn persistJournal(path: [*:0]const u8, disks: []const Disk, regions: List, sec: u32) !void {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    try bytes.appendSlice(a, magic);
    try appendInt(&bytes, u32, sec);
    try appendInt(&bytes, u32, @intCast(disks.len));
    try appendInt(&bytes, u32, @intCast(regions.items.len));
    for (disks) |d| {
        try appendInt(&bytes, u64, d.info.geometry.size);
        try bytes.appendSlice(a, &d.info.primary.copy.?.header.disk_guid);
        const id = try block.imageIdentity(d.fd);
        try bytes.appendSlice(a, &id);
    }
    for (regions.items) |r| {
        try appendInt(&bytes, u32, @intCast(r.disk));
        try appendInt(&bytes, u64, r.off);
        try appendInt(&bytes, u32, @intCast(r.old.len));
        if (bytes.items.len > max_journal or r.old.len > (max_journal - bytes.items.len) / 2) return error.JournalTooLarge;
        try bytes.appendSlice(a, r.old);
        try bytes.appendSlice(a, r.new);
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes.items, &digest, .{});
    try bytes.appendSlice(a, &digest);
    // Exclusive creation prevents overwriting an existing recovery record.
    const fd = block.open(path, 2 | 0x40 | 0x80 | block.o_nofollow, @as(c_uint, 0o600));
    if (fd < 0) return error.JournalCreateFailed;
    defer _ = block.close(fd);
    try block.lockRegularImage(fd);
    try block.writeImageAt(fd, bytes.items, 0);
    try block.syncImage(fd);
    try block.syncParent(path);
}

pub fn apply(target: slot.Slot, sec: u32, journal: [*:0]const u8, paths: []const [*:0]const u8, stop: ?usize) !void {
    if (paths.len == 0 or paths.len > 32) return error.InvalidArguments;
    var disks: std.ArrayList(Disk) = .empty;
    defer closeDisks(&disks);
    var parts: std.ArrayList(Located) = .empty;
    defer parts.deinit(a);
    var changed: std.ArrayList([]u8) = .empty;
    defer {
        for (changed.items) |e| a.free(e);
        changed.deinit(a);
    }
    var regions: List = .empty;
    defer freeRegions(&regions);
    for (paths, 0..) |path, index| {
        const fd = block.open(path, 2 | block.o_nofollow);
        if (fd < 0) return error.OpenFailed;
        errdefer _ = block.close(fd);
        try block.lockRegularImage(fd);
        const info = try gpt.inspectFd(a, fd, try block.geometry(fd, sec));
        errdefer info.deinit(a);
        if (info.health() != .healthy) return error.GptNeedsAttention;
        const p = info.primary.copy.?;
        for (disks.items) |d| if (eq(&d.info.primary.copy.?.header.disk_guid, &p.header.disk_guid)) return error.DuplicateDiskGuid;
        const entries = try gpt.parseParts(a, p.header, p.entries);
        defer a.free(entries);
        for (entries) |part| {
            for (parts.items) |q| {
                if (part.len != 0 and eq(part.label(), q.part.label())) return error.DuplicateLabel;
                if (eq(&part.unique, &q.part.unique)) return error.DuplicateUniqueGuid;
            }
            try parts.append(a, .{ .disk = index, .part = part });
        }
        const table = try a.dupe(u8, p.entries);
        errdefer a.free(table);
        try changed.ensureUnusedCapacity(a, 1);
        try disks.ensureUnusedCapacity(a, 1);
        changed.appendAssumeCapacity(table);
        disks.appendAssumeCapacity(.{ .fd = fd, .info = info });
    }
    var boot_a: ?Located = null;
    var boot_b: ?Located = null;
    for (parts.items) |p| {
        if (eq(p.part.label(), "boot_a")) boot_a = p;
        if (eq(p.part.label(), "boot_b")) boot_b = p;
    }
    const ba = boot_a orelse return error.MissingBootPair;
    const bb = boot_b orelse return error.MissingBootPair;
    if (ba.part.active() == bb.part.active()) return error.AmbiguousBootActive;
    for (parts.items) |p| {
        const n = p.part.label();
        if (!std.mem.endsWith(u8, n, "_a") and !std.mem.endsWith(u8, n, "_b")) continue;
        const is_a = n[n.len - 1] == 'a';
        var other: ?Located = null;
        for (parts.items) |q| {
            const qn = q.part.label();
            if (qn.len == n.len and eq(n[0..n.len-1], qn[0..qn.len-1]) and qn[qn.len-1] != n[n.len-1] and (qn[qn.len-1] == 'a' or qn[qn.len-1] == 'b')) {
                other = q;
                break;
            }
        }
        const q = other orelse return error.UnpairedPartition;
        if (!is_a) continue;
        if (p.part.active() != q.part.active() and p.part.active() != ba.part.active()) return error.InconsistentActiveDirection;
        const plan = try slot.planActive(.{ .a = p.part, .b = q.part }, target, eq(n, "boot_a"));
        if (plan.skipped) continue;
        try updateEntry(changed.items[p.disk], disks.items[p.disk].info.primary.copy.?.header, p.part, plan.guids[0], plan.attrs[0]);
        try updateEntry(changed.items[q.disk], disks.items[q.disk].info.primary.copy.?.header, q.part, plan.guids[1], plan.attrs[1]);
    }
    // Prepare every new table before writing any image.
    for (disks.items, 0..) |d, i| {
        const entries = changed.items[i];
        var h = d.info.primary.copy.?.header;
        h.entries_crc = gpt.crc(entries);
        const validated = try gpt.parseParts(a, h, entries);
        a.free(validated);
        try addCopy(&regions, i, d.info.backup.copy.?, sec, entries);
        try addCopy(&regions, i, d.info.primary.copy.?, sec, entries);
    }
    if (regions.items.len == 0) { block.output(1, "No image changes needed.\n"); return; }
    try persistJournal(journal, disks.items, regions, sec);
    if (stop == 0) return error.InjectedStop;
    for (regions.items, 0..) |r, i| {
        const fd = disks.items[r.disk].fd;
        try block.writeImageAt(fd, r.new, r.off);
        try block.syncImage(fd);
        try checkRegion(fd, r.off, r.new);
        if (stop == i+1) return error.InjectedStop;
    }
    for (disks.items, 0..) |d, i| {
        const now = try gpt.inspectFd(a, d.fd, d.info.geometry);
        defer now.deinit(a);
        if (now.health() != .healthy or !eq(now.primary.copy.?.entries, changed.items[i])) return error.TransactionReadbackFailed;
    }
    block.output(1, "Image transaction complete; journal retained for rollback.\n");
}

fn checkRegion(fd: c_int, off: u64, expected: []const u8) !void {
    const bytes = try a.alloc(u8, expected.len);
    defer a.free(bytes);
    try block.readAllAt(fd, bytes, off);
    if (!eq(bytes, expected)) return error.TransactionReadbackFailed;
}

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,
    fn take(self: *Reader, n: usize) ![]const u8 {
        if (n > self.bytes.len - self.pos) return error.BadJournal;
        const out = self.bytes[self.pos..][0..n];
        self.pos += n;
        return out;
    }
    fn int(self: *Reader, comptime T: type) !T {
        return gpt.le(T, try self.take(@sizeOf(T)), 0);
    }
};

pub fn rollback(journal: [*:0]const u8, paths: []const [*:0]const u8) !void {
    const jf = block.open(journal, 0 | block.o_nofollow);
    if (jf < 0) return error.OpenFailed;
    defer _ = block.close(jf);
    try block.lockRegularImage(jf);
    const size = (try block.geometry(jf, 512)).size;
    if (size < 52 or size > max_journal + 32) return error.BadJournal;
    const buf = try a.alloc(u8, @intCast(size));
    defer a.free(buf);
    try block.readAllAt(jf, buf, 0);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(buf[0..buf.len-32], &digest, .{});
    if (!eq(&digest, buf[buf.len-32..])) return error.BadJournalDigest;
    var reader: Reader = .{ .bytes = buf[0..buf.len-32] };
    if (!eq(try reader.take(8), magic)) return error.BadJournal;
    const sec = try reader.int(u32);
    if (sec != 512 and sec != 4096) return error.BadJournal;
    const count = try reader.int(u32);
    const nregions = try reader.int(u32);
    if (count == 0 or count > 32 or count != paths.len or nregions > count*4) return error.BadJournal;
    var fds: std.ArrayList(c_int) = .empty;
    defer { for (fds.items) |fd| _ = block.close(fd); fds.deinit(a); }
    var sizes: std.ArrayList(u64) = .empty;
    defer sizes.deinit(a);
    for (paths) |path| {
        const expected_size = try reader.int(u64);
        _ = try reader.take(16); // disk GUID retained in journal; inode identity checked below
        const id = try reader.take(16);
        const fd = block.open(path, 2 | block.o_nofollow);
        if (fd < 0) return error.OpenFailed;
        errdefer _ = block.close(fd);
        try block.lockRegularImage(fd);
        if (!eq(&(try block.imageIdentity(fd)), id) or (try block.geometry(fd, sec)).size != expected_size) return error.ImageIdentityMismatch;
        try sizes.append(a, expected_size);
        try fds.append(a, fd);
    }
    var regions: List = .empty;
    defer freeRegions(&regions);
    for (0..nregions) |_| {
        const disk = try reader.int(u32);
        const off = try reader.int(u64);
        const n = try reader.int(u32);
        if (disk >= count or n == 0 or n > 16*1024*1024 or off % sec != 0 or off > sizes.items[disk] or n > sizes.items[disk]-off) return error.BadJournal;
        const old = try reader.take(n);
        const new = try reader.take(n);
        for (regions.items) |r| if (r.disk == disk and off < r.off+r.old.len and r.off < off+n) return error.BadJournal;
        try addRegion(&regions, disk, off, old, new);
    }
    if (reader.pos != reader.bytes.len) return error.BadJournal;
    // Check every region before touching any file. Permit only exact old/new
    // states from completed checkpoints; unknown/torn bytes require manual review.
    for (regions.items) |r| {
        const bytes = try a.alloc(u8, r.old.len);
        defer a.free(bytes);
        try block.readAllAt(fds.items[r.disk], bytes, r.off);
        if (!eq(bytes, r.old) and !eq(bytes, r.new)) return error.UnrecognizedImageState;
    }
    // Restore primary copy first (entries then header), then backup copy.
    // Journal creation orders each disk's backup before primary.
    for (0..count) |disk| {
        for ([_]bool{true,false}) |primary| {
            for (regions.items) |r| {
                if (r.disk != disk) continue;
                // A regular GPT's primary metadata is before first usable LBA.
                // Use original header LBA/table location, not a midpoint guess:
                // journal regions are classified by their side's saved header.
                var is_primary = r.off == sec;
                for (regions.items) |h| {
                    if (h.disk != disk or h.off != sec or h.old.len != sec) continue;
                    if (eq(h.old[0..8], "EFI PART") and r.off == gpt.le(u64,h.old,72)*sec) is_primary = true;
                }
                if (is_primary != primary) continue;
                try block.writeImageAt(fds.items[disk], r.old, r.off);
                try block.syncImage(fds.items[disk]);
                try checkRegion(fds.items[disk], r.off, r.old);
            }
        }
    }
    for (fds.items, 0..) |fd, i| {
        const info = try gpt.inspectFd(a, fd, .{ .sector = sec, .size = sizes.items[i] });
        defer info.deinit(a);
        if (info.health() != .healthy) return error.RollbackReadbackFailed;
    }
    block.output(1, "Image rollback complete; both GPT copies verified.\n");
}
