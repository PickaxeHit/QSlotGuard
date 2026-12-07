const std = @import("std");

// Linux LP64 libc ABI. Supported targets: x86_64 and aarch64.
pub extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
pub extern "c" fn close(fd: c_int) c_int;
pub extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern "c" fn pread(fd: c_int, buf: [*]u8, len: usize, offset: i64) isize;
extern "c" fn read(fd: c_int, buf: [*]u8, len: usize) isize;
extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
extern "c" fn write(fd: c_int, buf: [*]const u8, len: usize) isize;

pub fn output(fd: c_int, bytes: []const u8) void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const n = write(fd, bytes[pos..].ptr, bytes.len - pos);
        if (n <= 0) return;
        pos += @intCast(n);
    }
}

pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    output(1, std.fmt.bufPrint(&buf, fmt, args) catch return);
}

pub fn readAllAt(fd: c_int, bytes: []u8, offset: u64) !void {
    if (offset > std.math.maxInt(i64) or bytes.len > @as(u64, std.math.maxInt(i64)) - offset)
        return error.OffsetOverflow;
    var done: usize = 0;
    while (done < bytes.len) {
        const n = pread(fd, bytes[done..].ptr, bytes.len - done, @intCast(offset + done));
        if (n < 0) return error.ReadFailed;
        if (n == 0) return error.UnexpectedEof;
        done += @intCast(n);
    }
}

pub fn readText(path: [*:0]const u8, buf: []u8) ![]const u8 {
    const fd = open(path, 0);
    if (fd < 0) return error.OpenFailed;
    defer _ = close(fd);
    var done: usize = 0;
    while (done < buf.len) {
        const n = read(fd, buf[done..].ptr, buf.len - done);
        if (n < 0) return error.ReadFailed;
        if (n == 0) return buf[0..done];
        done += @intCast(n);
    }
    return error.TextTooLong;
}

pub const Geometry = struct { sector: u32, size: u64 };

pub fn geometry(fd: c_int, image_sector: u32) !Geometry {
    var sector: c_int = 0;
    var size: u64 = 0;
    if (ioctl(fd, 0x1268, &sector) == 0) { // BLKSSZGET
        if (ioctl(fd, 0x80081272, &size) != 0) return error.GeometryFailed; // BLKGETSIZE64
        if (sector != 512 and sector != 4096) return error.UnsupportedSectorSize;
        return .{ .sector = @intCast(sector), .size = size };
    }
    const end = lseek(fd, 0, 2);
    if (end <= 0) return error.GeometryFailed;
    if (image_sector != 512 and image_sector != 4096) return error.UnsupportedSectorSize;
    return .{ .sector = image_sector, .size = @intCast(end) };
}

// Linux arm64 uses different open flag bits than x86_64.
pub const o_directory: c_int = switch (@import("builtin").target.cpu.arch) { .aarch64 => 0x4000, .x86_64 => 0x10000, else => @compileError("unsupported open flags") };
pub const o_nofollow: c_int = switch (@import("builtin").target.cpu.arch) { .aarch64 => 0x8000, .x86_64 => 0x20000, else => @compileError("unsupported open flags") };
extern "c" fn syscall(number: c_long, ...) c_long;
extern "c" fn flock(fd: c_int, operation: c_int) c_int;
extern "c" fn __errno_location() *c_int;
extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern "c" fn geteuid() c_uint;

const Timespec = extern struct { sec: i64, nsec: i64 };
extern "c" fn clock_gettime(clock: c_int, ts: *Timespec) c_int;
extern "c" fn clock_nanosleep(clock: c_int, flags: c_int, request: *const Timespec, remain: ?*Timespec) c_int;

const ns_per_second: u64 = 1_000_000_000;
pub const lock_timeout_ns: u64 = 10 * ns_per_second;
const lock_interval_ns: u64 = 100_000_000;

fn monotonicNs() !u64 {
    var ts: Timespec = undefined;
    if (clock_gettime(1, &ts) != 0) return error.MonotonicClockFailed;
    return @as(u64, @intCast(ts.sec)) * ns_per_second + @as(u64, @intCast(ts.nsec));
}

pub fn lockDeadline() !u64 { return (try monotonicNs()) + lock_timeout_ns; }

fn lockMessage(path: []const u8, comptime fmt: []const u8, args: anytype) void {
    output(2, "qsg: ");
    output(2, path);
    output(2, ": ");
    var buf: [256]u8 = undefined;
    output(2, std.fmt.bufPrint(&buf, fmt, args) catch return);
}

// Linux LP64: LOCK_SH=1, LOCK_EX=2, LOCK_NB=4;
// EAGAIN/EWOULDBLOCK=11, EINTR=4 on both supported architectures.
// Use a shared absolute monotonic deadline across a transaction's LU set.
pub fn lockWithDeadline(fd: c_int, path: []const u8, exclusive: bool, deadline: u64) !void {
    const mode: c_int = (if (exclusive) @as(c_int, 2) else 1) | 4;
    var reported = false;
    while (true) {
        if (flock(fd, mode) == 0) return;
        const errno = __errno_location().*;
        if (errno != 11 and errno != 4) {
            lockMessage(path, "flock failed (errno={d})\n", .{errno});
            return error.LockFailed;
        }
        const now = try monotonicNs();
        if (now >= deadline) {
            lockMessage(path, "lock acquisition timed out (errno={d})\n", .{errno});
            return error.LockTimeout;
        }
        if (!reported and errno == 11) {
            lockMessage(path, "lock busy (errno={d}); retrying\n", .{errno});
            reported = true;
        }
        const wake = @min(deadline, now + lock_interval_ns);
        const ts: Timespec = .{ .sec = @intCast(wake / ns_per_second), .nsec = @intCast(wake % ns_per_second) };
        const sleep_error = clock_nanosleep(1, 1, &ts, null); // CLOCK_MONOTONIC, TIMER_ABSTIME
        if (sleep_error != 0 and sleep_error != 4) {
            lockMessage(path, "lock retry sleep failed (errno={d})\n", .{sleep_error});
            return error.LockRetrySleepFailed;
        }
    }
}

extern "c" fn pwrite(fd: c_int, buf: [*]const u8, len: usize, offset: i64) isize;
extern "c" fn fsync(fd: c_int) c_int;

fn statFd(fd: c_int) ![256]u8 {
    // statx: stx_mask at 0, stx_mode at 28; AT_EMPTY_PATH, STATX_TYPE.
    var st: [256]u8 align(8) = @splat(0);
    // Use the Linux statx syscall directly; musl need not expose a statx wrapper.
    const nr: c_long = switch (@import("builtin").target.cpu.arch) {
        .x86_64 => 332,
        .aarch64 => 291,
        else => @compileError("unsupported statx ABI"),
    };
    const empty: [*:0]const u8 = "";
    if (syscall(nr, @as(c_long, fd), empty, @as(c_long, 0x1000), @as(c_long, 0x10b), &st) != 0)
        return error.StatFailed;
    if (std.mem.readInt(u32, st[0..4], .little) & 1 == 0) return error.StatFailed;
    return st;
}

fn statImage(fd: c_int) ![256]u8 {
    const st = try statFd(fd);
    if (std.mem.readInt(u16, st[28..30], .little) & 0xf000 != 0x8000) return error.NotRegularImage;
    return st;
}

pub fn imageIdentity(fd: c_int) ![16]u8 {
    const st = try statImage(fd);
    // inode + device major/minor from statx. Require inode availability.
    if (std.mem.readInt(u32, st[0..4], .little) & 0x100 == 0) return error.StatFailed;
    var id: [16]u8 = undefined;
    @memcpy(id[0..8], st[32..40]);
    @memcpy(id[8..16], st[136..144]);
    return id;
}

pub fn lockRegularImage(fd: c_int) !void {
    _ = try statImage(fd);
    if (flock(fd, 2 | 4) != 0) return error.ImageLocked;
}

pub fn lockRegularImageMode(fd: c_int, path: []const u8, exclusive: bool, deadline: u64) !void {
    _ = try statImage(fd);
    try lockWithDeadline(fd, path, exclusive, deadline);
}

pub fn syncParent(path: [*:0]const u8) !void {
    const p = std.mem.span(path);
    const index = std.mem.lastIndexOfScalar(u8, p, '/');
    const dir = if (index) |i| (if (i == 0) "/" else p[0..i]) else ".";
    const z = try std.heap.c_allocator.dupeSentinel(u8, dir, 0);
    defer std.heap.c_allocator.free(z);
    const fd = open(z.ptr, o_directory);
    if (fd < 0) return error.OpenParentFailed;
    defer _ = close(fd);
    try syncImage(fd);
}

pub fn writeImageAt(fd: c_int, bytes: []const u8, offset: u64) !void {
    if (offset > std.math.maxInt(i64) or bytes.len > @as(u64, std.math.maxInt(i64)) - offset)
        return error.OffsetOverflow;
    var done: usize = 0;
    while (done < bytes.len) {
        const n = pwrite(fd, bytes[done..].ptr, bytes.len - done, @intCast(offset + done));
        if (n <= 0) return error.WriteFailed;
        done += @intCast(n);
    }
}

pub fn syncImage(fd: c_int) !void {
    if (fsync(fd) != 0) return error.SyncFailed;
}

// Strict block geometry: never fall back to regular-file lseek.
pub fn blockGeometry(fd: c_int) !Geometry {
    const st = try statFd(fd);
    if (std.mem.readInt(u16, st[28..30], .little) & 0xf000 != 0x6000) return error.NotBlockDevice;
    var sector: c_int = 0;
    var size: u64 = 0;
    if (ioctl(fd, 0x1268, &sector) != 0 or ioctl(fd, 0x80081272, &size) != 0)
        return error.GeometryFailed;
    if (sector != 512 and sector != 4096) return error.UnsupportedSectorSize;
    const sec: u32 = @intCast(sector);
    if (size % sec != 0 or size / sec < 6) return error.InvalidGeometry;
    return .{ .sector = sec, .size = size };
}

pub fn blockIdentity(fd: c_int) ![16]u8 {
    const st = try statFd(fd);
    if (std.mem.readInt(u16, st[28..30], .little) & 0xf000 != 0x6000) return error.NotBlockDevice;
    var id: [16]u8 = @splat(0);
    @memcpy(id[0..8], st[128..136]); // stx_rdev_major/minor
    return id;
}

pub fn checkBlockWritable(fd: c_int) !Geometry {
    const g = try blockGeometry(fd);
    var ro: c_int = 1;
    if (ioctl(fd, 0x125e, &ro) != 0) return error.ReadOnlyCheckFailed; // BLKROGET
    if (ro != 0) return error.ReadOnlyBlockDevice;
    return g;
}

pub fn lockBlockDevice(fd: c_int) !Geometry {
    return lockBlockDeviceMode(fd, "block device", true, try lockDeadline());
}

pub fn lockBlockDeviceMode(fd: c_int, path: []const u8, exclusive: bool, deadline: u64) !Geometry {
    _ = try blockGeometry(fd);
    // Advisory coordination with other flock users, including udev.
    try lockWithDeadline(fd, path, exclusive, deadline);
    return if (exclusive) checkBlockWritable(fd) else blockGeometry(fd);
}

pub fn checkMetadataRange(g: Geometry, first: u64, last: u64, off: u64, len: usize) !void {
    const sec: u64 = g.sector;
    if ((sec != 512 and sec != 4096) or g.size % sec != 0 or g.size / sec < 6 or
        first < 2 or first > last or last >= g.size / sec - 1)
        return error.InvalidGeometry;
    if (len == 0 or off % sec != 0 or len % sec != 0 or off < sec or
        off > g.size or len > g.size-off) return error.UnalignedMetadataRange;
    if (off < (last+1)*sec and off+len > first*sec) return error.OverlapsUsableArea;
}

// Writes a full-sector GPT metadata region, only on a validated block device.
// The caller supplies the usable bounds from a validated original GPT.
pub fn writeBlockMetadata(fd: c_int, g: Geometry, first: u64, last: u64, off: u64, bytes: []const u8) !void {
    const now = try checkBlockWritable(fd);
    if (now.sector != g.sector or now.size != g.size) return error.GeometryChanged;
    try checkMetadataRange(g, first, last, off, bytes.len);
    try writeImageAt(fd, bytes, off);
    try syncImage(fd);
}

// For an already discovered BSG node; no ioctl is issued here.
pub fn charIdentity(fd: c_int) ![16]u8 {
    const st = try statFd(fd);
    if (std.mem.readInt(u16, st[28..30], .little) & 0xf000 != 0x2000) return error.NotCharDevice;
    var id: [16]u8 = @splat(0);
    @memcpy(id[0..8], st[128..136]);
    return id;
}

pub fn defaultJournal() ![:0]u8 {
    const allocator = std.heap.c_allocator;
    const base: [*:0]const u8 = "/var/lib/qsg";
    if (geteuid() != 0) return error.RootRequiredForDefaultJournal;
    if (mkdir(base, 0o700) != 0 and __errno_location().* != 17) return error.CreateJournalDirectoryFailed;
    const fd = open(base, o_directory | o_nofollow);
    if (fd < 0) return error.OpenJournalDirectoryFailed;
    defer _ = close(fd);
    const st = try statFd(fd);
    const mask = std.mem.readInt(u32, st[0..4], .little);
    const mode = std.mem.readInt(u16, st[28..30], .little);
    const uid = std.mem.readInt(u32, st[20..24], .little);
    if (mask & 0x0a != 0x0a or uid != 0 or mode & 0xf1ff != 0x41c0) return error.UnsafeJournalDirectory;
    try syncParent(base);
    var template = "/var/lib/qsg/txn-XXXXXX".*;
    const dir = mkdtemp(&template) orelse return error.CreateJournalDirectoryFailed;
    try syncParent(dir);
    const path = try std.fmt.allocPrint(allocator, "{s}/transaction.qsg", .{std.mem.span(dir)});
    defer allocator.free(path);
    return allocator.dupeSentinel(u8, path, 0);
}
