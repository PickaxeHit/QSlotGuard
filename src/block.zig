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
extern "c" fn pwrite(fd: c_int, buf: [*]const u8, len: usize, offset: i64) isize;
extern "c" fn fsync(fd: c_int) c_int;

fn statImage(fd: c_int) ![256]u8 {
    // statx: stx_mask at 0, stx_mode at 28; AT_EMPTY_PATH, STATX_TYPE.
    var st: [256]u8 align(8) = @splat(0);
    // Use the Linux statx syscall directly; musl need not expose a statx wrapper.
    const nr: c_long = switch (@import("builtin").target.cpu.arch) {
        .x86_64 => 332,
        .aarch64 => 291,
        else => @compileError("unsupported statx ABI"),
    };
    const empty: [*:0]const u8 = "";
    if (syscall(nr, @as(c_long, fd), empty, @as(c_long, 0x1000), @as(c_long, 0x101), &st) != 0)
        return error.StatFailed;
    if (std.mem.readInt(u32, st[0..4], .little) & 1 == 0 or
        std.mem.readInt(u16, st[28..30], .little) & 0xf000 != 0x8000)
        return error.NotRegularImage;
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
