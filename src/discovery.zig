const std = @import("std");
const block = @import("block.zig");
const Allocator = std.mem.Allocator;

// Linux LP64 libc dirent ABI (aarch64 and x86_64).
const Dir = opaque {};
const Dirent = extern struct {
    ino: u64, off: i64, reclen: u16, kind: u8, name: [256]u8,
};
extern "c" fn opendir(path: [*:0]const u8) ?*Dir;
extern "c" fn readdir(dir: *Dir) ?*Dirent;
extern "c" fn closedir(dir: *Dir) c_int;
extern "c" fn realpath(path: [*:0]const u8, result: [*]u8) ?[*:0]u8;
extern "c" fn __errno_location() *c_int;

pub const Disk = struct { path: [:0]const u8, boot_lun: u8 };
pub const Device = struct {
    bsg: [:0]const u8,
    host: []const u8,
    disks: std.ArrayList(Disk) = .empty,
    pub fn deinit(self: *Device, a: Allocator) void {
        for (self.disks.items) |d| a.free(d.path);
        self.disks.deinit(a);
        a.free(self.bsg);
        a.free(self.host);
    }
};

fn next(dir: *Dir) !?[]const u8 {
    __errno_location().* = 0;
    if (readdir(dir)) |e| return std.mem.sliceTo(&e.name, 0);
    if (__errno_location().* != 0) return error.DirectoryReadFailed;
    return null;
}

fn canonical(a: Allocator, path: []const u8) ![]u8 {
    const z = try a.dupeSentinel(u8, path, 0);
    defer a.free(z);
    var buf: [4096]u8 = undefined;
    const ptr = realpath(z.ptr, &buf) orelse return error.SysfsResolveFailed;
    return a.dupe(u8, std.mem.span(ptr));
}

pub fn hostOfBsg(path: []const u8, name: []const u8) ![]const u8 {
    // .../hostN/ufs-bsgN/bsg/ufs-bsgN
    var components = std.mem.splitBackwardsScalar(u8, path, '/');
    const end = components.next() orelse return error.InvalidBsgPath;
    const bsg = components.next() orelse return error.InvalidBsgPath;
    const dev = components.next() orelse return error.InvalidBsgPath;
    const host = components.next() orelse return error.InvalidBsgPath;
    if (!eq(end, name) or !eq(dev, name) or !eq(bsg, "bsg") or
        !std.mem.startsWith(u8, host, "host") or host.len <= 4)
        return error.InvalidBsgPath;
    for (host[4..]) |c| if (!std.ascii.isDigit(c)) return error.InvalidBsgPath;
    return path[0 .. path.len - end.len - bsg.len - dev.len - 3];
}

pub fn belongs(host: []const u8, path: []const u8) bool {
    return path.len > host.len and std.mem.startsWith(u8, path, host) and path[host.len] == '/';
}

pub fn parseBootId(text: []const u8) !u8 {
    const s = std.mem.trim(u8, text, " \t\r\n");
    const n = if (std.mem.startsWith(u8, s, "0x")) try std.fmt.parseInt(u8, s[2..], 16) else try std.fmt.parseInt(u8, s, 10);
    if (n > 2) return error.UnknownBootLun;
    return n;
}

fn isDiskName(name: []const u8) bool {
    if (name.len < 3 or !std.mem.startsWith(u8, name, "sd")) return false;
    for (name[2..]) |c| if (c < 'a' or c > 'z') return false;
    return true;
}

pub fn discover(a: Allocator) !Device {
    const dir = opendir("/sys/class/bsg") orelse return error.NoUfsBsg;
    defer _ = closedir(dir);
    var found: ?Device = null;
    errdefer if (found) |*d| d.deinit(a);
    while (try next(dir)) |name| {
        if (!std.mem.startsWith(u8, name, "ufs-bsg")) continue;
        if (found != null) return error.MultipleUfsControllers;
        const link = try std.fmt.allocPrint(a, "/sys/class/bsg/{s}", .{name});
        defer a.free(link);
        const path = try canonical(a, link);
        defer a.free(path);
        const host = try a.dupe(u8, try hostOfBsg(path, name));
        errdefer a.free(host);
        const dev = try std.fmt.allocPrint(a, "/dev/bsg/{s}", .{name});
        defer a.free(dev);
        found = .{ .bsg = try a.dupeSentinel(u8, dev, 0), .host = host };
    }
    var d = found orelse return error.NoUfsBsg;
    found = null;
    errdefer d.deinit(a);
    const disks = opendir("/sys/block") orelse return error.NoBlockDevices;
    defer _ = closedir(disks);
    var boot_a: usize = 0;
    var boot_b: usize = 0;
    while (try next(disks)) |name| {
        if (!isDiskName(name)) continue;
        const link = try std.fmt.allocPrint(a, "/sys/block/{s}/device", .{name});
        defer a.free(link);
        const path = canonical(a, link) catch continue;
        defer a.free(path);
        if (!belongs(d.host, path)) continue;
        const attr = try std.fmt.allocPrint(a, "{s}/unit_descriptor/boot_lun_id", .{path});
        defer a.free(attr);
        const z = try a.dupeSentinel(u8, attr, 0);
        defer a.free(z);
        var buf: [64]u8 = undefined;
        const id = try parseBootId(try block.readText(z.ptr, &buf));
        if (id == 1) boot_a += 1;
        if (id == 2) boot_b += 1;
        const dev = try std.fmt.allocPrint(a, "/dev/{s}", .{name});
        defer a.free(dev);
        const disk_path = try a.dupeSentinel(u8, dev, 0);
        errdefer a.free(disk_path);
        try d.disks.append(a, .{ .path = disk_path, .boot_lun = id });
    }
    if (d.disks.items.len == 0) return error.NoUfsDisks;
    if (boot_a != 1 or boot_b != 1) return error.AmbiguousBootLuns;
    std.mem.sort(Disk, d.disks.items, {}, struct {
        fn less(_: void, lhs: Disk, rhs: Disk) bool {
            return std.mem.lessThan(u8, lhs.path, rhs.path);
        }
    }.less);
    return d;
}

fn eq(x: []const u8, y: []const u8) bool { return std.mem.eql(u8, x, y); }
