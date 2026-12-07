const std = @import("std");
const block = @import("block.zig");
const gpt = @import("gpt.zig");
const slot = @import("slot.zig");
const ufs = @import("ufs.zig");
const discovery = @import("discovery.zig");
const transaction = @import("transaction.zig");
const signals = @import("signals.zig");
const a = std.heap.c_allocator;

const help =
    \\qsg - Qualcomm slot metadata guard (read-only development build)
    \\  qsg discover
    \\  qsg current
    \\  qsg status [--sector-size 512|4096] [DISK...]
    \\  qsg verify [--sector-size 512|4096] [DISK...]
    \\  qsg repair [--sector-size 512|4096] [DISK...]   (diagnose only)
    \\  qsg repair-image [--sector-size 512|4096] IMAGE (regular file only)
    \\  qsg ufs [BSG_DEVICE]
    \\  qsg set-active a|b [DISK...]       (plan only)
    \\  qsg mark-successful [DISK...]      (plan only; alias -m)
    \\  qsg switch-images a|b --sector-size N --journal FILE [--stop-after N] IMAGE...
    \\  qsg rollback-images JOURNAL IMAGE...
    \\  qsg preflight                    (read-only live backend checks)
    \\  qsg switch-images a|b --sector-size N --journal FILE --boot-state FILE [--stop-after N] IMAGE...
    \\  qsg rollback-images JOURNAL --boot-state FILE IMAGE...
    \\  qsg set-active a|b --prepare --journal FILE
    \\  qsg set-active a|b --apply --journal FILE --experimental
    \\  qsg recover --journal FILE [--apply --experimental]
    \\  qsg -m --apply --journal FILE --experimental
    \\  qsg mark-image a|b --sector-size N --journal FILE --boot-state FILE IMAGE...
    \\Live apply is experimental; OEM policy is not Lenovo-verified.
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
    if (args.len == 0) { block.output(1, help); return; }
    const cmd = std.mem.span(args[0]);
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
        if (args.len != 3 and args.len != 5) return error.InvalidArguments;
        if (!eq(std.mem.span(args[1]), "--journal")) return error.InvalidArguments;
        const apply = args.len == 5 and eq(std.mem.span(args[3]), "--apply") and eq(std.mem.span(args[4]), "--experimental");
        if (args.len == 5 and !apply) return error.InvalidArguments;
        var dev = try discovery.discover(a);
        defer dev.deinit(a);
        const paths = try a.alloc([*:0]const u8, dev.disks.items.len);
        defer a.free(paths);
        for (dev.disks.items, 0..) |d,i| paths[i] = d.path.ptr;
        const boot = try transaction.Boot.openLive(dev.bsg.ptr, apply);
        defer boot.close();
        return transaction.rollbackWithBoot(args[2], paths, boot, !apply);
    }
    if ((eq(cmd, "-m") or eq(cmd, "mark-successful")) and args.len >= 2 and (eq(std.mem.span(args[1]), "--apply") or eq(std.mem.span(args[1]), "--prepare"))) {
        const prepare = eq(std.mem.span(args[1]), "--prepare");
        if ((prepare and args.len != 4) or (!prepare and args.len != 5)) return error.InvalidArguments;
        if (!eq(std.mem.span(args[2]), "--journal")) return error.InvalidArguments;
        if (!prepare and !eq(std.mem.span(args[4]), "--experimental")) return error.InvalidArguments;
        const current = try slot.current();
        var dev = try discovery.discover(a);
        defer dev.deinit(a);
        const paths = try a.alloc([*:0]const u8, dev.disks.items.len);
        defer a.free(paths);
        for (dev.disks.items, 0..) |d,i| paths[i] = d.path.ptr;
        const fd = block.open(paths[0], 0 | block.o_nofollow);
        if (fd < 0) return error.OpenFailed;
        defer _ = block.close(fd);
        const geo = try block.blockGeometry(fd);
        const boot = try transaction.Boot.openLive(dev.bsg.ptr, !prepare);
        defer boot.close();
        return transaction.markWithBoot(current, geo.sector, args[3], paths, boot, dev.disks.items, prepare);
    }
    if (eq(cmd, "mark-image")) {
        if (args.len < 9 or !eq(std.mem.span(args[2]), "--sector-size") or !eq(std.mem.span(args[4]), "--journal") or !eq(std.mem.span(args[6]), "--boot-state")) return error.InvalidArguments;
        const name = std.mem.span(args[1]);
        const current: slot.Slot = if (eq(name,"a")) .a else if (eq(name,"b")) .b else return error.InvalidArguments;
        const sec = try std.fmt.parseInt(u32, std.mem.span(args[3]), 10);
        const boot = try transaction.Boot.openSimulated(args[7]);
        defer boot.close();
        return transaction.markWithBoot(current, sec, args[5], args[8..], boot, null, false);
    }
    if (eq(cmd, "set-active") and args.len >= 3 and (eq(std.mem.span(args[2]), "--prepare") or eq(std.mem.span(args[2]), "--apply"))) {
        const prepare = eq(std.mem.span(args[2]), "--prepare");
        if ((prepare and args.len != 5) or (!prepare and args.len != 6)) return error.InvalidArguments;
        if (!eq(std.mem.span(args[3]), "--journal")) return error.InvalidArguments;
        if (!prepare and !eq(std.mem.span(args[5]), "--experimental")) return error.InvalidArguments;
        const name = std.mem.span(args[1]);
        const target: slot.Slot = if (eq(name,"a")) .a else if (eq(name,"b")) .b else return error.InvalidArguments;
        var dev = try discovery.discover(a);
        defer dev.deinit(a);
        const paths = try a.alloc([*:0]const u8, dev.disks.items.len);
        defer a.free(paths);
        for (dev.disks.items, 0..) |d,i| paths[i] = d.path.ptr;
        const fd = block.open(paths[0], 0 | block.o_nofollow);
        if (fd < 0) return error.OpenFailed;
        defer _ = block.close(fd);
        const geo = try block.blockGeometry(fd);
        const boot = try transaction.Boot.openLive(dev.bsg.ptr, !prepare);
        defer boot.close();
        return transaction.applyWithBoot(target, geo.sector, args[4], paths, null, boot, dev.disks.items, prepare);
    }
    if (eq(cmd, "rollback-images")) {
        if (args.len < 3) return error.InvalidArguments;
        if (eq(std.mem.span(args[2]), "--boot-state")) {
            if (args.len < 5) return error.InvalidArguments;
            const boot = try transaction.Boot.openSimulated(args[3]);
            defer boot.close();
            return transaction.rollbackWithBoot(args[1], args[4..], boot, false);
        }
        return transaction.rollback(args[1], args[2..]);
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
            boot = try transaction.Boot.openSimulated(args[first+1]);
            first += 2;
        }
        if (eq(std.mem.span(args[first]), "--stop-after")) {
            if (args.len < first+3) return error.InvalidArguments;
            stop = try std.fmt.parseInt(usize, std.mem.span(args[first+1]), 10);
            first += 2;
        }
        return transaction.applyWithBoot(target, sec, args[5], args[first..], stop, boot, null, false);
    }
    const repair = eq(cmd, "repair");
    const repair_image = eq(cmd, "repair-image");
    const active = eq(cmd, "set-active");
    const mark = eq(cmd, "mark-successful") or eq(cmd, "-m");
    const status = eq(cmd, "status");
    if (!repair and !repair_image and !active and !mark and !status and !eq(cmd, "verify")) return error.InvalidArguments;
    var start: usize = 1;
    var target: ?slot.Slot = null;
    if (active) {
        if (args.len < 2) return error.InvalidArguments;
        const s = std.mem.span(args[1]);
        target = if (eq(s, "a")) .a else if (eq(s, "b")) .b else return error.InvalidArguments;
        start += 1;
    } else if (mark) target = try slot.current();
    var sector: u32 = 512;
    if (start < args.len and eq(std.mem.span(args[start]), "--sector-size")) {
        if (start + 1 >= args.len) return error.InvalidArguments;
        sector = try std.fmt.parseInt(u32, std.mem.span(args[start+1]), 10);
        start += 2;
    }
    if (repair_image) {
        if (args.len - start != 1) return error.InvalidArguments;
        return repairImage(args[start], sector);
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
    var boot_pair: ?slot.Pair = null;
    for (all.items) |p| {
        if (!eq(p.label(), "boot_a")) continue;
        for (all.items) |q| {
            if (eq(q.label(), "boot_b")) boot_pair = .{ .a = p, .b = q };
        }
    }
    if (active or mark) {
        const bp = boot_pair orelse return error.MissingBootPair;
        if (bp.a.active() == bp.b.active()) return error.AmbiguousBootActive;
        if (auto_dev) |dev| {
            const lun = try ufs.readBootLun(dev.bsg.ptr);
            const expected: u32 = if (bp.a.active()) 1 else 2;
            if (lun != expected) return error.BootLunActiveMismatch;
            block.print("Boot LU: {d}; GPT active: {s}\n", .{lun, if (bp.a.active()) "a" else "b"});
        }
    }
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
        if (active) {
            const bp = boot_pair.?;
            if (p.active() != pair.b.active() and p.active() != bp.a.active()) {
                block.output(1, "  WARNING: active direction differs from boot; skipped\n");
                warnings += 1;
                continue;
            }
            const plan = slot.planActive(pair, target.?, eq(base, "boot")) catch |err| {
                block.print("  WARNING: {s}\n", .{@errorName(err)});
                warnings += 1;
                continue;
            };
            if (plan.skipped) {
                block.output(1, "  skipped: no active bit on either slot\n");
                continue;
            }
            if (!eq(&plan.guids[0], &p.guid)) block.output(1, "  candidate: exchange type GUIDs\n");
            if (plan.attrs[0] != p.attrs or plan.attrs[1] != pair.b.attrs)
                block.print("  candidate: attrs A 0x{x:0>16} -> 0x{x:0>16}; B 0x{x:0>16} -> 0x{x:0>16}\n", .{p.attrs, plan.attrs[0], pair.b.attrs, plan.attrs[1]});
        } else if (mark) {
            // Only the boot pair is a candidate here; other per-partition flags
            // need OEM differential evidence. Never infer flags from a name alone.
            if (!eq(base, "boot") or p.boot_lun == null or pair.b.boot_lun == null) continue;
            const selected = if (target.? == .a) p else pair.b;
            if (!selected.active()) { warnings += 1; continue; }
            const next = slot.markSuccessful(selected.attrs) catch {
                block.print("  WARNING: unbootable {s}; refuse marking\n", .{selected.label()});
                warnings += 1;
                continue;
            };
            if (next != selected.attrs) block.print("  candidate: {s} attrs 0x{x} -> 0x{x} (policy unverified)\n", .{selected.label(), selected.attrs, next});
        }
    }
    if (active) block.print("Candidate Boot LU: {d}\n", .{@as(u32, if (target.? == .a) 1 else 2)});
    if (active or mark) block.output(1, "PLAN ONLY: SM8750 candidate policy, not Lenovo-verified; no GPT or UFS writes performed.\n");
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

fn repairImage(path: [*:0]const u8, sector: u32) !void {
    var guard: ?signals.Guard = null;
    defer if (guard) |g| g.restore();
    // Explicit opt-in for a regular image only. Never write to a block device.
    const fd = block.open(path, 2);
    if (fd < 0) return error.OpenFailed;
    defer _ = block.close(fd);
    try block.lockRegularImage(fd);
    const geometry = try block.geometry(fd, sector);
    const before = try gpt.inspectFd(a, fd, geometry);
    defer before.deinit(a);
    reportHealth(path, before);
    const r = (try gpt.recovery(before)) orelse {
        block.output(1, "No repair needed.\n");
        return;
    };
    reportRecovery(r);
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
