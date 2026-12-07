const std = @import("std");
const block = @import("block.zig");
const gpt = @import("gpt.zig");
const slot = @import("slot.zig");
const ufs = @import("ufs.zig");
const discovery = @import("discovery.zig");
const transaction = @import("transaction.zig");
const signals = @import("signals.zig");
const a = std.heap.c_allocator;

const version = @embedFile("version.txt");

const help =
    \\qsg - Qualcomm slot metadata guard
    \\  qsg                         Show running slot and A/B flags
    \\  qsg --version               Show version
    \\  qsg -s|set-active [a|b] [-w] [--journal FILE]
    \\  qsg -m|mark-successful [-w] [--journal FILE]
    \\  qsg recover --journal FILE [-w]
    \\  qsg current | discover | status | verify | preflight | ufs
    \\  qsg repair [--sector-size 512|4096] [DISK...] (diagnose only)
    \\  qsg repair-image [--sector-size 512|4096] IMAGE [-w]
    \\  qsg switch-images a|b --sector-size N --journal FILE [--boot-state FILE] [--stop-after N] IMAGE... [-w]
    \\  qsg mark-image a|b --sector-size N --journal FILE --boot-state FILE IMAGE... [-w]
    \\  qsg rollback-images JOURNAL [--boot-state FILE] IMAGE... [-w]
    \\All modifying commands preview by default. -w/--write explicitly enables writes.
    \\Default set-active target: opposite of the running slot. Mark: running slot only.
    \\Live writes require root and retain a durable recovery journal (default /var/lib/qsg/).
    \\SM8750 policy tested on zhiyu; other OEMs may differ.
    \\
;

pub export fn main(argc: c_int, argv: [*]const [*:0]const u8) c_int {
    run(argv[1..@as(usize, @intCast(argc))]) catch |err| {
        block.output(2, "qsg: ");
        block.output(2, @errorName(err));
        block.output(2, "\n");
        return 1;
    };
    return 0;
}

fn run(args: []const [*:0]const u8) !void {
    var filtered: std.ArrayList([*:0]const u8) = .empty;
    defer filtered.deinit(a);
    var writable = false;
    var value_next = false;
    for (args) |arg| {
        const s = std.mem.span(arg);
        if (!value_next and (eq(s, "-w") or eq(s, "--write"))) {
            if (writable) return error.InvalidArguments;
            writable = true;
            continue;
        }
        try filtered.append(a, arg);
        if (value_next) {
            value_next = false;
        } else value_next = eq(s, "--journal") or eq(s, "--sector-size") or eq(s, "--boot-state") or eq(s, "--stop-after");
    }
    if (value_next) return error.InvalidArguments;
    return dispatch(filtered.items, writable);
}

fn dispatch(args: []const [*:0]const u8, writable: bool) !void {
    if (args.len == 0) {
        if (writable) return error.InvalidArguments;
        return summary();
    }
    const cmd = std.mem.span(args[0]);
    const set_active = eq(cmd, "-s") or eq(cmd, "set-active");
    const mark_live = eq(cmd, "-m") or eq(cmd, "mark-successful");
    if (writable and !set_active and !mark_live and !eq(cmd, "recover") and !eq(cmd, "repair-image") and !eq(cmd, "switch-images") and !eq(cmd, "mark-image") and !eq(cmd, "rollback-images")) return error.InvalidArguments;
    if (set_active or mark_live) {
        var target: ?slot.Slot = null;
        var journal: ?[*:0]const u8 = null;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = std.mem.span(args[i]);
            if (eq(arg, "--journal")) {
                if (journal != null or i+1 >= args.len) return error.InvalidArguments;
                i += 1;
                journal = args[i];
            } else if (set_active and (eq(arg, "a") or eq(arg, "b"))) {
                if (target != null) return error.InvalidArguments;
                target = if (eq(arg, "a")) .a else .b;
            } else return error.InvalidArguments;
        }
        if (mark_live or target == null) {
            const current = try slot.current();
            target = if (mark_live) current else if (current == .a) .b else .a;
        }
        return liveOperation(target.?, mark_live, writable, journal);
    }
    if (eq(cmd, "--version") or eq(cmd, "-V")) {
        if (args.len != 1) return error.InvalidArguments;
        block.output(1, "qsg " ++ version);
        return;
    }
    if (eq(cmd, "--help") or eq(cmd, "-h")) { block.output(1, help); return; }
    if (eq(cmd, "current")) {
        if (args.len != 1) return error.InvalidArguments;
        block.print("{s}\n", .{@tagName(try slot.current())});
        return;
    }
    if (eq(cmd, "discover") or eq(cmd, "ufs")) {
        if (eq(cmd, "ufs") and args.len == 2) {
            block.print("bBootLunEn: {d}\n", .{try ufs.readBootLun(args[1])});
            return;
        }
        if (args.len != 1) return error.InvalidArguments;
        var dev = try discovery.discover(a);
        defer dev.deinit(a);
        if (eq(cmd, "ufs")) {
            block.print("bBootLunEn: {d}\n", .{try ufs.readBootLun(dev.bsg.ptr)});
        } else {
            block.print("UFS host: {s}\nBSG: {s}\n", .{dev.host, dev.bsg});
            for (dev.disks.items) |d| block.print("{s}: boot_lun_id={d}\n", .{d.path, d.boot_lun});
        }
        return;
    }
    if (eq(cmd, "preflight")) {
        if (args.len != 1) return error.InvalidArguments;
        var dev = try discovery.discover(a);
        defer dev.deinit(a);
        const lun = try ufs.readBootLun(dev.bsg.ptr);
        if (lun != 1 and lun != 2) return error.InvalidBootLun;
        const deadline = try block.lockDeadline();
        for (dev.disks.items) |d| {
            const fd = block.open(d.path.ptr, 0 | block.o_nofollow);
            if (fd < 0) return error.OpenFailed;
            defer _ = block.close(fd);
            _ = try block.lockBlockDeviceMode(fd, d.path, false, deadline);
            const geo = try block.checkBlockWritable(fd);
            const id = try block.blockIdentity(fd);
            const info = try gpt.inspectFd(a, fd, geo);
            defer info.deinit(a);
            if (info.health() != .healthy) return error.GptNeedsAttention;
            const p = info.primary.copy.?;
            const bk = info.backup.copy.?;
            for ([_]gpt.Copy{p,bk}) |c| {
                try block.checkMetadataRange(geo, c.header.first, c.header.last, c.header.current*geo.sector, geo.sector);
                try block.checkMetadataRange(geo, c.header.first, c.header.last, c.header.table*geo.sector, c.entries.len);
            }
            block.print("{s}: writable flag OK, sector={d}, bytes={d}, rdev={d}:{d}, GPT metadata aligned\n", .{d.path, geo.sector, geo.size, gpt.le(u32,&id,0), gpt.le(u32,&id,4)});
        }
        block.print("Boot LU={d}; read-only preflight complete.\n", .{lun});
        return;
    }
    if (eq(cmd, "recover")) {
        if (args.len != 3 or !eq(std.mem.span(args[1]), "--journal")) return error.InvalidArguments;
        var dev = try discovery.discover(a);
        defer dev.deinit(a);
        const paths = try a.alloc([*:0]const u8, dev.disks.items.len);
        defer a.free(paths);
        for (dev.disks.items, 0..) |d,i| paths[i] = d.path.ptr;
        const boot = try transaction.Boot.openLive(dev.bsg.ptr, writable);
        defer boot.close();
        return transaction.rollbackWithBoot(args[2], paths, boot, !writable);
    }
    if (eq(cmd, "mark-image")) {
        if (args.len < 9 or !eq(std.mem.span(args[2]), "--sector-size") or !eq(std.mem.span(args[4]), "--journal") or !eq(std.mem.span(args[6]), "--boot-state")) return error.InvalidArguments;
        const name = std.mem.span(args[1]);
        const current: slot.Slot = if (eq(name,"a")) .a else if (eq(name,"b")) .b else return error.InvalidArguments;
        const sec = try std.fmt.parseInt(u32, std.mem.span(args[3]), 10);
        const boot = try transaction.Boot.openSimulated(args[7], writable);
        defer boot.close();
        return transaction.markWithBoot(current, sec, args[5], args[8..], boot, null, !writable);
    }
    if (eq(cmd, "rollback-images")) {
        if (args.len < 3) return error.InvalidArguments;
        if (eq(std.mem.span(args[2]), "--boot-state")) {
            if (args.len < 5) return error.InvalidArguments;
            const boot = try transaction.Boot.openSimulated(args[3], writable);
            defer boot.close();
            return transaction.rollbackWithBoot(args[1], args[4..], boot, !writable);
        }
        return transaction.rollbackWithBoot(args[1], args[2..], .{}, !writable);
    }
    if (eq(cmd, "switch-images")) {
        if (args.len < 7) return error.InvalidArguments;
        const name = std.mem.span(args[1]);
        const target: slot.Slot = if (eq(name,"a")) .a else if (eq(name,"b")) .b else return error.InvalidArguments;
        if (!eq(std.mem.span(args[2]), "--sector-size") or !eq(std.mem.span(args[4]), "--journal")) return error.InvalidArguments;
        const sec = try std.fmt.parseInt(u32, std.mem.span(args[3]), 10);
        var first: usize = 6;
        var stop: ?usize = null;
        var boot: transaction.Boot = .{};
        defer boot.close();
        if (eq(std.mem.span(args[first]), "--boot-state")) {
            if (args.len < first+3) return error.InvalidArguments;
            boot = try transaction.Boot.openSimulated(args[first+1], writable);
            first += 2;
        }
        if (eq(std.mem.span(args[first]), "--stop-after")) {
            if (args.len < first+3) return error.InvalidArguments;
            stop = try std.fmt.parseInt(usize, std.mem.span(args[first+1]), 10);
            first += 2;
        }
        if (stop != null and !writable) return error.InvalidArguments;
        return transaction.applyWithBoot(target, sec, args[5], args[first..], stop, boot, null, !writable);
    }
    const repair = eq(cmd, "repair");
    const repair_image = eq(cmd, "repair-image");
    const status = eq(cmd, "status");
    if (!repair and !repair_image and !status and !eq(cmd, "verify")) return error.InvalidArguments;
    var start: usize = 1;
    var sector: u32 = 512;
    if (start < args.len and eq(std.mem.span(args[start]), "--sector-size")) {
        if (start + 1 >= args.len) return error.InvalidArguments;
        sector = try std.fmt.parseInt(u32, std.mem.span(args[start+1]), 10);
        start += 2;
    }
    if (repair_image) {
        if (args.len - start != 1) return error.InvalidArguments;
        return repairImage(args[start], sector, writable);
    }
    var auto_dev: ?discovery.Device = null;
    defer if (auto_dev) |*dev| dev.deinit(a);
    if (start == args.len) auto_dev = try discovery.discover(a);
    var all: std.ArrayList(gpt.Part) = .empty;
    defer all.deinit(a);
    const count = if (auto_dev) |dev| dev.disks.items.len else args.len - start;
    var repair_failures: usize = 0;
    for (0..count) |i| {
        const disk = if (auto_dev) |dev| dev.disks.items[i].path.ptr else args[start + i];
        const boot_lun: ?u8 = if (auto_dev) |dev| dev.disks.items[i].boot_lun else null;
        if (repair) {
            const inspection = gpt.inspect(a, disk, sector) catch |err| {
                block.print("{s}: inspection failed: {s}\n", .{std.mem.span(disk), @errorName(err)});
                repair_failures += 1;
                continue;
            };
            defer inspection.deinit(a);
            reportHealth(disk, inspection);
            const plan = gpt.recovery(inspection) catch |err| {
                block.print("  no repair candidate: {s}\n", .{@errorName(err)});
                repair_failures += 1;
                continue;
            };
            if (plan) |r| {
                reportRecovery(r);
                repair_failures += 1;
            }
            continue;
        }
        const parts = gpt.load(a, disk, sector) catch |err| {
            block.print("{s}: {s}\n", .{std.mem.span(disk), @errorName(err)});
            return err;
        };
        defer a.free(parts);
        for (parts) |part| {
            var p = part;
            p.boot_lun = boot_lun;
            for (all.items) |q| {
                if (p.len != 0 and eq(p.label(), q.label())) return error.DuplicateLabel;
                if (eq(&p.unique, &q.unique)) return error.DuplicateUniqueGuid;
            }
            try all.append(a, p);
        }
        block.print("{s}: GPT primary/backup CRC and entries OK ({d} partitions)\n", .{std.mem.span(disk), parts.len});
    }
    if (repair) {
        block.output(1, "DIAGNOSIS ONLY: no writes performed.\n");
        if (repair_failures != 0) return error.GptNeedsAttention;
        return;
    }
    var warnings: usize = 0;
    for (all.items) |p| {
        const name = p.label();
        if (status) {
            block.print("{s: <24} ", .{name});
            gpt.printGuid(p.guid);
            block.print(" attr=0x{x:0>16}\n", .{p.attrs});
        }
        if (!std.mem.endsWith(u8, name, "_a") and !std.mem.endsWith(u8, name, "_b")) continue;
        const is_a = name[name.len-1] == 'a';
        var other: ?gpt.Part = null;
        for (all.items) |q| {
            const qname = q.label();
            if (qname.len == name.len and eq(name[0..name.len-1], qname[0..qname.len-1]) and
                qname[qname.len-1] == (if (is_a) @as(u8,'b') else @as(u8,'a'))) {
                other = q;
                break;
            }
        }
        if (other == null) {
            block.print("unpaired: {s}\n", .{name});
            warnings += 1;
            continue;
        }
        if (!is_a) continue;
        const pair: slot.Pair = .{ .a = p, .b = other.? };
        const m = slot.mode(pair);
        const base = name[0..name.len-2];
        block.print("pair {s}: {s}; active a={} b={}\n", .{base, @tagName(m), p.active(), pair.b.active()});
        if (m == .invalid) { warnings += 1; continue; }
        if (p.active() and pair.b.active()) {
            block.output(1, "  WARNING: both active\n");
            warnings += 1;
            continue;
        }
    }
    if (warnings != 0) return error.PolicyWarnings;
}

fn eq(x: []const u8, y: []const u8) bool { return std.mem.eql(u8, x, y); }

fn reportHealth(path: [*:0]const u8, i_: gpt.Inspection) void {
    block.print("{s}: {s}; primary={s}, backup={s}\n", .{
        std.mem.span(path), @tagName(i_.health()),
        if (i_.primary.reason) |e| @errorName(e) else "valid",
        if (i_.backup.reason) |e| @errorName(e) else "valid",
    });
}

fn reportRecovery(r: gpt.Recovery) void {
    block.print("  recovery candidate: header LBA {d}, entries LBA {d}, {d} bytes\n", .{
        r.header_lba, r.table_lba, r.entries.len,
    });
}

fn repairImage(path: [*:0]const u8, sector: u32, writable: bool) !void {
    var guard: ?signals.Guard = null;
    defer if (guard) |g| g.restore();
    // Explicit opt-in for a regular image only. Never write to a block device.
    const fd = block.open(path, (if (writable) @as(c_int, 2) else 0) | block.o_nofollow);
    if (fd < 0) return error.OpenFailed;
    defer _ = block.close(fd);
    try block.lockRegularImageMode(fd, std.mem.span(path), writable, try block.lockDeadline());
    const geometry = try block.geometry(fd, sector);
    const before = try gpt.inspectFd(a, fd, geometry);
    defer before.deinit(a);
    reportHealth(path, before);
    const r = (try gpt.recovery(before)) orelse {
        block.output(1, "No repair needed.\n");
        return;
    };
    reportRecovery(r);
    if (!writable) { block.output(1, "PREVIEW ONLY: no writes performed. Use -w/--write to apply.\n"); return; }
    // The valid copy is never changed. Persist entries before publishing header.
    guard = try signals.Guard.enter();
    try block.writeImageAt(fd, r.entries, r.table_lba * geometry.sector);
    try block.syncImage(fd);
    try block.writeImageAt(fd, r.header[0..geometry.sector], r.header_lba * geometry.sector);
    try block.syncImage(fd);
    const after = try gpt.inspectFd(a, fd, geometry);
    defer after.deinit(a);
    if (after.health() != .healthy) return error.RepairReadbackFailed;
    const source_before = if (before.health() == .primary_bad) before.backup.copy.? else before.primary.copy.?;
    const source_after = if (before.health() == .primary_bad) after.backup.copy.? else after.primary.copy.?;
    if (!eq(&source_before.raw, &source_after.raw) or !eq(source_before.entries, source_after.entries))
        return error.SourceCopyChanged;
    block.output(1, "Image repaired; both GPT copies verified.\n");
}

fn liveOperation(target: slot.Slot, mark: bool, writable: bool, journal: ?[*:0]const u8) !void {
    var dev = try discovery.discover(a);
    defer dev.deinit(a);
    const paths = try a.alloc([*:0]const u8, dev.disks.items.len);
    defer a.free(paths);
    for (dev.disks.items, 0..) |d,i| paths[i] = d.path.ptr;
    const fd = block.open(paths[0], 0 | block.o_nofollow);
    if (fd < 0) return error.OpenFailed;
    defer _ = block.close(fd);
    const geo = try block.blockGeometry(fd);
    const boot = try transaction.Boot.openLive(dev.bsg.ptr, writable);
    defer boot.close();
    if (mark) return transaction.markWithBoot(target, geo.sector, journal, paths, boot, dev.disks.items, !writable);
    return transaction.applyWithBoot(target, geo.sector, journal, paths, null, boot, dev.disks.items, !writable);
}

fn printSlot(name: slot.Slot, part: gpt.Part) void {
    const attrs = part.attrs;
    block.print("Slot {s}: active={} successful={} unbootable={} retry={d} priority={d} attrs=0x{x:0>16}\n", .{
        @tagName(name), part.active(), (attrs >> 54)&1 != 0, (attrs >> 55)&1 != 0, (attrs >> 51)&7, (attrs >> 48)&3, attrs,
    });
}

fn summary() !void {
    const running = try slot.current();
    var dev = try discovery.discover(a);
    defer dev.deinit(a);
    var fds: std.ArrayList(c_int) = .empty;
    defer { for (fds.items) |fd| _ = block.close(fd); fds.deinit(a); }
    var ba: ?gpt.Part = null;
    var bb: ?gpt.Part = null;
    const deadline = try block.lockDeadline();
    for (dev.disks.items) |d| {
        const fd = block.open(d.path.ptr, 0 | block.o_nofollow);
        if (fd < 0) return error.OpenFailed;
        errdefer _ = block.close(fd);
        const geo = try block.lockBlockDeviceMode(fd, d.path, false, deadline);
        const info = try gpt.inspectFd(a, fd, geo);
        defer info.deinit(a);
        if (info.health() != .healthy) return error.GptNeedsAttention;
        const p = info.primary.copy.?;
        const parts = try gpt.parseParts(a, p.header, p.entries);
        defer a.free(parts);
        for (parts) |part| {
            if (eq(part.label(), "boot_a")) {
                if (ba != null) return error.DuplicateLabel;
                ba = part;
            }
            if (eq(part.label(), "boot_b")) {
                if (bb != null) return error.DuplicateLabel;
                bb = part;
            }
        }
        try fds.append(a, fd);
    }
    const pa = ba orelse return error.MissingBootPair;
    const pb = bb orelse return error.MissingBootPair;
    const lun = try ufs.readBootLun(dev.bsg.ptr);
    block.print("Current slot: {s}\n", .{@tagName(running)});
    printSlot(.a, pa);
    printSlot(.b, pb);
    block.print("Boot LU: {d}\n", .{lun});
    if (pa.active() == pb.active() or lun != @as(u32, if (pa.active()) 1 else 2)) return error.BootLunActiveMismatch;
}
