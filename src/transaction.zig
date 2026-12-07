const std = @import("std");
const gpt = @import("gpt.zig");
const block = @import("block.zig");
const slot = @import("slot.zig");
const ufs = @import("ufs.zig");
const discovery = @import("discovery.zig");
const signals = @import("signals.zig");
const a = std.heap.c_allocator;
const magic = "QSGIMG01";
const boot_magic = "QSGTXN02";
const max_journal: usize = 128 * 1024 * 1024;
const Region = struct { disk: usize, off: u64, old: []u8, new: []u8 };
const Disk = struct { fd: c_int, info: gpt.Inspection };
const Located = struct { disk: usize, part: gpt.Part };
const List = std.ArrayList(Region);
pub const BootKind = enum(u32) { image = 0, simulated = 1, live = 2 };
pub const Boot = struct {
    kind: BootKind = .image,
    fd: c_int = -1,
    id: [16]u8 = @splat(0),
    initial: u32 = 0,
    target: u32 = 0,

    pub fn openSimulated(path: [*:0]const u8, writable: bool) !Boot {
        const fd = block.open(path, (if (writable) @as(c_int, 2) else 0) | block.o_nofollow);
        if (fd < 0) return error.OpenFailed;
        errdefer _ = block.close(fd);
        try block.lockRegularImageMode(fd, std.mem.span(path), writable, try block.lockDeadline());
        if ((try block.geometry(fd, 512)).size != 1) return error.InvalidSimulatedBootState;
        return .{ .kind = .simulated, .fd = fd, .id = try block.imageIdentity(fd) };
    }

    pub fn openLive(path: [*:0]const u8, writable: bool) !Boot {
        const fd = block.open(path, (if (writable) @as(c_int, 2) else 0) | block.o_nofollow);
        if (fd < 0) return error.OpenFailed;
        errdefer _ = block.close(fd);
        return .{ .kind = .live, .fd = fd, .id = try block.charIdentity(fd) };
    }

    pub fn close(self: Boot) void { if (self.fd >= 0) _ = block.close(self.fd); }

    pub fn read(self: Boot) !u32 {
        const value: u32 = switch (self.kind) {
            .image => return error.NoBootBackend,
            .live => try ufs.readBootLunFd(self.fd),
            .simulated => v: {
                var byte: [1]u8 = undefined;
                try block.readAllAt(self.fd, &byte, 0);
                if (byte[0] != '1' and byte[0] != '2') return error.InvalidSimulatedBootState;
                break :v byte[0] - '0';
            },
        };
        if (value != 1 and value != 2) return error.InvalidBootLun;
        return value;
    }

    pub fn change(self: Boot, expected: u32, target: u32) !void {
        if (try self.read() != expected) return error.BootLunChanged;
        if (expected == target) return;
        switch (self.kind) {
            .image => return error.NoBootBackend,
            .live => try ufs.writeBootLunFd(self.fd, expected, target),
            .simulated => {
                const value: [1]u8 = .{@intCast(target + '0')};
                try block.writeImageAt(self.fd, &value, 0);
                try block.syncImage(self.fd);
            },
        }
        if (try self.read() != target) return error.BootLunReadbackMismatch;
    }
};

fn deviceGeometry(fd: c_int, path: []const u8, sec: u32, kind: BootKind, exclusive: bool, deadline: u64) !block.Geometry {
    if (kind == .live) {
        const g = try block.lockBlockDeviceMode(fd, path, exclusive, deadline);
        if (g.sector != sec) return error.MixedSectorSizes;
        return g;
    }
    try block.lockRegularImageMode(fd, path, exclusive, deadline);
    return block.geometry(fd, sec);
}

fn identity(fd: c_int, kind: BootKind) ![16]u8 {
    return if (kind == .live) block.blockIdentity(fd) else block.imageIdentity(fd);
}

fn commitRegion(fd: c_int, g: block.Geometry, h: gpt.Header, off: u64, bytes: []const u8, kind: BootKind) !void {
    if (kind == .live) {
        try block.writeBlockMetadata(fd, g, h.first, h.last, off, bytes);
    } else {
        try block.writeImageAt(fd, bytes, off);
        try block.syncImage(fd);
    }
    try checkRegion(fd, off, bytes);
}


fn eq(x: []const u8, y: []const u8) bool { return std.mem.eql(u8, x, y); }
fn freeRegions(regions: *List) void {
    for (regions.items) |r| { a.free(r.old); a.free(r.new); }
    regions.deinit(a);
}
fn closeDisks(disks: *std.ArrayList(Disk)) void {
    for (disks.items) |d| { d.info.deinit(a); _ = block.close(d.fd); }
    disks.deinit(a);
}
fn addRegion(regions: *List, disk: usize, off: u64, old: []const u8, new: []const u8, retain_equal: bool) !void {
    if (old.len != new.len) return error.InvalidRegion;
    if (!retain_equal and eq(old, new)) return;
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
fn addCopy(regions: *List, disk: usize, c: gpt.Copy, sec: u32, entries: []const u8, retain_equal: bool) !void {
    var raw = c.raw;
    const size = gpt.le(u32, &raw, 12);
    if (size != 92) return error.UnsupportedHeaderExtension;
    gpt.put(u32, &raw, 88, gpt.crc(entries));
    gpt.put(u32, &raw, 16, 0);
    gpt.put(u32, &raw, 16, gpt.crc(raw[0..size]));
    try addRegion(regions, disk, c.header.table * sec, c.entries, entries, retain_equal);
    try addRegion(regions, disk, c.header.current * sec, c.raw[0..@as(usize, @intCast(sec))], raw[0..@as(usize, @intCast(sec))], retain_equal);
}
fn persistJournal(path: [*:0]const u8, disks: []const Disk, regions: List, sec: u32, boot: Boot) !c_int {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    try bytes.appendSlice(a, if (boot.kind == .image) magic else boot_magic);
    try appendInt(&bytes, u32, sec);
    try appendInt(&bytes, u32, @intCast(disks.len));
    try appendInt(&bytes, u32, @intCast(regions.items.len));
    if (boot.kind != .image) {
        try appendInt(&bytes, u32, @intFromEnum(boot.kind));
        try appendInt(&bytes, u32, boot.initial);
        try appendInt(&bytes, u32, boot.target);
        try bytes.appendSlice(a, &boot.id);
    }
    for (disks) |d| {
        try appendInt(&bytes, u64, d.info.geometry.size);
        try bytes.appendSlice(a, &d.info.primary.copy.?.header.disk_guid);
        const id = try identity(d.fd, boot.kind);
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
    errdefer _ = block.close(fd);
    try block.lockRegularImage(fd);
    try block.writeImageAt(fd, bytes.items, 0);
    try block.syncImage(fd);
    try block.syncParent(path);
    return fd;
}

pub fn apply(target: slot.Slot, sec: u32, journal: [*:0]const u8, paths: []const [*:0]const u8, stop: ?usize) !void {
    return applyWithBoot(target, sec, journal, paths, stop, .{}, null, false);
}

pub fn applyWithBoot(target: slot.Slot, sec: u32, journal: ?[*:0]const u8, paths: []const [*:0]const u8, stop: ?usize, backend: Boot, topology: ?[]const discovery.Disk, preview_only: bool) !void {
    return applyOperation(target, sec, journal, paths, stop, backend, topology, preview_only, false);
}

pub fn markWithBoot(current: slot.Slot, sec: u32, journal: ?[*:0]const u8, paths: []const [*:0]const u8, backend: Boot, topology: ?[]const discovery.Disk, preview_only: bool) !void {
    if (backend.kind == .image) return error.NoBootBackend;
    return applyOperation(current, sec, journal, paths, null, backend, topology, preview_only, true);
}

fn applyOperation(target: slot.Slot, sec: u32, journal: ?[*:0]const u8, paths: []const [*:0]const u8, stop: ?usize, backend: Boot, topology: ?[]const discovery.Disk, preview_only: bool, mark: bool) !void {
    // Register first so restoration runs after every fd/lock cleanup.
    var guard: ?signals.Guard = null;
    defer if (guard) |g| g.restore();
    var boot = backend;
    if (boot.kind == .live and (topology == null or topology.?.len != paths.len or stop != null)) return error.InvalidArguments;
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
    const deadline = try block.lockDeadline();
    for (paths, 0..) |path, index| {
        const fd = block.open(path, (if (preview_only) @as(c_int, 0) else 2) | block.o_nofollow);
        if (fd < 0) return error.OpenFailed;
        errdefer _ = block.close(fd);
        const geo = try deviceGeometry(fd, std.mem.span(path), sec, boot.kind, !preview_only, deadline);
        const info = try gpt.inspectFd(a, fd, geo);
        errdefer info.deinit(a);
        if (info.health() != .healthy) return error.GptNeedsAttention;
        const p = info.primary.copy.?;
        for (disks.items) |d| if (eq(&d.info.primary.copy.?.header.disk_guid, &p.header.disk_guid)) return error.DuplicateDiskGuid;
        const entries = try gpt.parseParts(a, p.header, p.entries);
        defer a.free(entries);
        for (entries) |entry| {
            var part = entry;
            if (topology) |ds| part.boot_lun = ds[index].boot_lun;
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
    if (boot.kind != .image) {
        boot.initial = try boot.read();
        boot.target = if (target == .a) 1 else 2;
        if (boot.initial != @as(u32, if (ba.part.active()) 1 else 2)) return error.BootLunActiveMismatch;
    }
    if (mark) {
        // Mark only the actual running boot partition, and only when the
        // GPT and hardware Boot LU still select that slot.
        const selected = if (target == .a) ba else bb;
        if (!selected.part.active() or boot.initial != boot.target) return error.RunningSlotNotActive;
        if (selected.part.boot_lun) |id| if (id != 0) return error.InvalidBootPair;
        const attrs = try slot.markSuccessful(selected.part.attrs);
        try updateEntry(changed.items[selected.disk], disks.items[selected.disk].info.primary.copy.?.header, selected.part, selected.part.guid, attrs);
    } else {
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
    }
    // Prepare every new table before writing any image.
    for (disks.items, 0..) |d, i| {
        const entries = changed.items[i];
        var h = d.info.primary.copy.?.header;
        h.entries_crc = gpt.crc(entries);
        const validated = try gpt.parseParts(a, h, entries);
        a.free(validated);
        try addCopy(&regions, i, d.info.backup.copy.?, sec, entries, boot.kind != .image);
        try addCopy(&regions, i, d.info.primary.copy.?, sec, entries, boot.kind != .image);
    }
    var any_change = false;
    for (regions.items) |r| {
        if (!eq(r.old, r.new)) any_change = true;
        if (boot.kind == .live) {
            const d = disks.items[r.disk];
            const h = d.info.primary.copy.?.header;
            try block.checkMetadataRange(d.info.geometry, h.first, h.last, r.off, r.old.len);
        }
    }
    if (preview_only) {
        block.print("Preview: {s} slot {s}; Boot LU {d} -> {d}\n", .{if (mark) "mark" else "activate", @tagName(target), boot.initial, boot.target});
        var changed_regions: usize = 0;
        for (regions.items) |r| { if (!eq(r.old, r.new)) changed_regions += 1; }
        block.print("Changed GPT regions: {d}\n", .{changed_regions});
        if (!any_change and boot.initial == boot.target) block.output(1, "No changes needed.\n");
        block.output(1, "PREVIEW ONLY: no writes or journal created. Use -w/--write to apply.\n");
        return;
    }
    if (!any_change and boot.initial == boot.target) { block.output(1, if (mark) "Running slot already successful; no changes needed.\n" else "No image changes needed.\n"); return; }
    const automatic = if (journal == null) try block.defaultJournal() else null;
    defer if (automatic) |p| a.free(p);
    const journal_path = journal orelse automatic.?.ptr;
    const jf = try persistJournal(journal_path, disks.items, regions, sec, boot);
    defer _ = block.close(jf);
    block.print("Recovery journal: {s}\n", .{std.mem.span(journal_path)});
    // The durable journal stays locked throughout the operation.
    for (regions.items) |r| try checkRegion(disks.items[r.disk].fd, r.off, r.old);
    if (boot.kind != .image and try boot.read() != boot.initial) return error.BootLunChanged;
    if (stop == 0) return error.InjectedStop;
    guard = try signals.Guard.enter();
    errdefer block.output(2, "qsg: transaction incomplete; recovery journal retained; check before reboot\n");
    for (regions.items, 0..) |r, i| {
        const d = disks.items[r.disk];
        if (!eq(r.old, r.new)) {
            try checkRegion(d.fd, r.off, r.old);
            try commitRegion(d.fd, d.info.geometry, d.info.primary.copy.?.header, r.off, r.new, boot.kind);
        }
        if (stop == i+1) return error.InjectedStop;
    }
    for (disks.items, 0..) |d, i| {
        const now = try gpt.inspectFd(a, d.fd, d.info.geometry);
        defer now.deinit(a);
        if (now.health() != .healthy or !eq(now.primary.copy.?.entries, changed.items[i])) return error.TransactionReadbackFailed;
    }
    if (boot.kind != .image) {
        if (mark) {
            if (try boot.read() != boot.initial) return error.BootLunChanged;
            block.output(1, "Running slot marked successful; GPT verified, Boot LU unchanged.\n");
            return;
        }
        try boot.change(boot.initial, boot.target);
        if (stop == regions.items.len+1) return error.InjectedStop;
        if (try boot.read() != boot.target) return error.BootLunReadbackMismatch;
        block.output(1, "GPT and Boot LU transaction complete; journal retained for rollback.\n");
    } else block.output(1, "Image transaction complete; journal retained for rollback.\n");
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
    return rollbackWithBoot(journal, paths, .{}, false);
}

pub fn rollbackWithBoot(journal: [*:0]const u8, paths: []const [*:0]const u8, backend: Boot, check_only: bool) !void {
    var guard: ?signals.Guard = null;
    defer if (guard) |g| g.restore();
    var boot = backend;
    const jf = block.open(journal, 0 | block.o_nofollow);
    if (jf < 0) return error.OpenFailed;
    defer _ = block.close(jf);
    const deadline = try block.lockDeadline();
    try block.lockRegularImageMode(jf, std.mem.span(journal), !check_only, deadline);
    const size = (try block.geometry(jf, 512)).size;
    if (size < 52 or size > max_journal + 32) return error.BadJournal;
    const buf = try a.alloc(u8, @intCast(size));
    defer a.free(buf);
    try block.readAllAt(jf, buf, 0);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(buf[0..buf.len-32], &digest, .{});
    if (!eq(&digest, buf[buf.len-32..])) return error.BadJournalDigest;
    var reader: Reader = .{ .bytes = buf[0..buf.len-32] };
    const tag = try reader.take(8);
    if (!eq(tag, if (boot.kind == .image) magic else boot_magic)) return error.BadJournal;
    const sec = try reader.int(u32);
    if (sec != 512 and sec != 4096) return error.BadJournal;
    const count = try reader.int(u32);
    const nregions = try reader.int(u32);
    if (count == 0 or count > 32 or count != paths.len or nregions > count*4) return error.BadJournal;
    if (boot.kind != .image) {
        if (try reader.int(u32) != @intFromEnum(boot.kind)) return error.BadJournal;
        boot.initial = try reader.int(u32);
        boot.target = try reader.int(u32);
        if ((boot.initial != 1 and boot.initial != 2) or (boot.target != 1 and boot.target != 2)) return error.BadJournal;
        if (!eq(try reader.take(16), &boot.id)) return error.BootIdentityMismatch;
        if (nregions != count*4) return error.BadJournal;
    }
    var fds: std.ArrayList(c_int) = .empty;
    defer { for (fds.items) |fd| _ = block.close(fd); fds.deinit(a); }
    var sizes: std.ArrayList(u64) = .empty;
    defer sizes.deinit(a);
    var guids: std.ArrayList(gpt.Guid) = .empty;
    defer guids.deinit(a);
    for (paths) |path| {
        const expected_size = try reader.int(u64);
        const guid = (try reader.take(16))[0..16].*;
        const id = try reader.take(16);
        const fd = block.open(path, (if (check_only) @as(c_int, 0) else 2) | block.o_nofollow);
        if (fd < 0) return error.OpenFailed;
        errdefer _ = block.close(fd);
        const geo = try deviceGeometry(fd, std.mem.span(path), sec, boot.kind, !check_only, deadline);
        if (!eq(&(try identity(fd, boot.kind)), id) or geo.size != expected_size) return error.ImageIdentityMismatch;
        try guids.append(a, guid);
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
        try addRegion(&regions, disk, off, old, new, boot.kind != .image);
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
    if (boot.kind != .image) {
        const lun = try boot.read();
        if (lun != boot.initial and lun != boot.target) return error.BootLunChanged;
        // For v2, all four regions of every disk are recorded, even unchanged.
        // Validate both old and new GPT layouts before performing any rollback.
        for (0..count) |disk| {
            const geo: block.Geometry = .{ .sector = sec, .size = sizes.items[disk] };
            _ = try validateRecordedDisk(regions.items[disk*4..][0..4], disk, geo, guids.items[disk]);
            const now = try gpt.inspectFd(a, fds.items[disk], geo);
            defer now.deinit(a);
            if (now.health() == .both_bad) return error.NoValidGpt;
        }
        if (check_only) {
            block.output(1, "Journal and current metadata recognized; no writes performed.\n");
            return;
        }
        guard = try signals.Guard.enter();
        errdefer block.output(2, "qsg: rollback incomplete; recovery journal retained; check before reboot\n");
        for (0..count) |disk| {
            const geo: block.Geometry = .{ .sector = sec, .size = sizes.items[disk] };
            const rs = regions.items[disk*4..][0..4];
            const h = try validateRecordedDisk(rs, disk, geo, guids.items[disk]);
            // Repair an invalid side first; if both are valid, restore backup first.
            const now = try gpt.inspectFd(a, fds.items[disk], geo);
            defer now.deinit(a);
            if (now.health() == .both_bad) return error.NoValidGpt;
            const order: [4]usize = if (now.health() == .primary_bad) .{2,3,0,1} else .{0,1,2,3};
            for (order) |i| {
                const r = rs[i];
                const bytes = try a.alloc(u8, r.old.len);
                defer a.free(bytes);
                try block.readAllAt(fds.items[disk], bytes, r.off);
                if (!eq(bytes, r.old)) try commitRegion(fds.items[disk], geo, h, r.off, r.old, boot.kind);
            }
            const after = try gpt.inspectFd(a, fds.items[disk], geo);
            defer after.deinit(a);
            if (after.health() != .healthy or !eq(after.primary.copy.?.entries, rs[2].old)) return error.RollbackReadbackFailed;
        }
        try boot.change(lun, boot.initial);
        block.output(1, "GPT and Boot LU rollback complete.\n");
        return;
    }
    if (check_only) {
        block.output(1, "Journal and current metadata recognized; no writes performed.\n");
        return;
    }
    guard = try signals.Guard.enter();
    errdefer block.output(2, "qsg: rollback incomplete; recovery journal retained; check before reboot\n");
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

fn validateRecordedDisk(rs: []const Region, disk: usize, geo: block.Geometry, guid: gpt.Guid) !gpt.Header {
    const sec: u64 = geo.sector;
    if ((sec != 512 and sec != 4096) or geo.size % sec != 0 or geo.size / sec < 6) return error.BadJournal;
    const last = geo.size / sec - 1;
    for (rs) |r| {
        if (r.disk != disk or r.old.len != r.new.len) return error.BadJournal;
    }
    if (rs[1].off != last*sec or rs[3].off != sec or rs[1].old.len != sec or rs[3].old.len != sec) return error.BadJournal;
    var out: ?gpt.Header = null;
    for ([_]bool{false,true}) |new| {
        var p: [4096]u8 = @splat(0);
        var b: [4096]u8 = @splat(0);
        @memcpy(p[0..@as(usize, @intCast(sec))], if (new) rs[3].new else rs[3].old);
        @memcpy(b[0..@as(usize, @intCast(sec))], if (new) rs[1].new else rs[1].old);
        const ph = try gpt.parseHeader(p[0..@as(usize, @intCast(sec))], 1, last+1);
        const bh = try gpt.parseHeader(b[0..@as(usize, @intCast(sec))], last, last+1);
        const pe = if (new) rs[2].new else rs[2].old;
        const be = if (new) rs[0].new else rs[0].old;
        if (!eq(&ph.disk_guid, &guid) or !eq(&bh.disk_guid, &guid) or ph.first != bh.first or ph.last != bh.last or
            ph.count != bh.count or ph.stride != bh.stride or ph.table*sec != rs[2].off or bh.table*sec != rs[0].off or !eq(pe,be))
            return error.BadJournal;
        const pp = try gpt.parseParts(a, ph, pe);
        defer a.free(pp);
        const bp = try gpt.parseParts(a, bh, be);
        defer a.free(bp);
        if (out) |old| {
            if (old.first != ph.first or old.last != ph.last or old.table != ph.table or old.count != ph.count or old.stride != ph.stride) return error.BadJournal;
        } else out = ph;
        for (rs) |r| try block.checkMetadataRange(geo, ph.first, ph.last, r.off, r.old.len);
    }
    // Only Type GUID and Attributes may differ in a transaction's entry arrays.
    const h = out.?;
    for (0..h.count) |i| {
        const old = rs[2].old[i*h.stride..][0..h.stride];
        const new = rs[2].new[i*h.stride..][0..h.stride];
        if (!eq(old[16..48], new[16..48]) or !eq(old[56..], new[56..])) return error.BadJournal;
    }
    for ([_]usize{1,3}) |i| {
        if (!eq(rs[i].old[0..16], rs[i].new[0..16]) or !eq(rs[i].old[20..88], rs[i].new[20..88]) or !eq(rs[i].old[92..], rs[i].new[92..])) return error.BadJournal;
    }
    return h;
}
