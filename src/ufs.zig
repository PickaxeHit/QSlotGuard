const std = @import("std");
const block = @import("block.zig");

// Linux sg_io_v4 UAPI (fixed-width fields). Query UPIUs are byte arrays in wire order.
const SgIoV4 = extern struct {
    guard: i32 = 'Q', protocol: u32 = 0, subprotocol: u32 = 2,
    request_len: u32 = 0, request: u64 = 0, request_tag: u64 = 0,
    request_attr: u32 = 0, request_priority: u32 = 0, request_extra: u32 = 0,
    max_response_len: u32 = 0, response: u64 = 0,
    dout_iovec_count: u32 = 0, dout_xfer_len: u32 = 0,
    din_iovec_count: u32 = 0, din_xfer_len: u32 = 0,
    dout_xferp: u64 = 0, din_xferp: u64 = 0,
    timeout: u32 = 5000, flags: u32 = 0, usr_ptr: u64 = 0, spare_in: u32 = 0,
    driver_status: u32 = 0, transport_status: u32 = 0, device_status: u32 = 0,
    retry_delay: u32 = 0, info: u32 = 0, duration: u32 = 0, response_len: u32 = 0,
    din_resid: i32 = 0, dout_resid: i32 = 0, generated_tag: u64 = 0,
    spare_out: u32 = 0, padding: u32 = 0,
};
const Request = extern struct { msgcode: u32 = 0x16, upiu: [32]u8 = @splat(0) };
const Reply = extern struct { result: i32 = 0, payload_len: u32 = 0, upiu: [32]u8 = @splat(0) };
comptime {
    if (@sizeOf(SgIoV4) != 160 or @sizeOf(Request) != 36 or @sizeOf(Reply) != 40)
        @compileError("Unsupported Linux BSG ABI");
}

pub fn queryBytes(write_value: ?u32) ![32]u8 {
    var upiu: [32]u8 = @splat(0);
    upiu[0] = 0x16;
    upiu[5] = if (write_value != null) 0x81 else 0x01;
    upiu[12] = if (write_value != null) 0x04 else 0x03;
    upiu[13] = 0; // BOOT_LU_EN
    if (write_value) |value| {
        if (value != 1 and value != 2) return error.InvalidBootLun;
        std.mem.writeInt(u32, upiu[20..24], value, .big);
    }
    return upiu;
}

fn query(fd: c_int, write_value: ?u32) !u32 {
    var req: Request = .{ .upiu = try queryBytes(write_value) };
    var reply: Reply = .{};
    var io: SgIoV4 = .{
        .request_len = @sizeOf(Request), .request = @intFromPtr(&req),
        .max_response_len = @sizeOf(Reply), .response = @intFromPtr(&reply),
    };
    if (block.ioctl(fd, 0x2285, &io) < 0) return error.QueryIoctlFailed;
    if (io.driver_status != 0 or io.transport_status != 0 or io.device_status != 0 or
        io.info & 1 != 0 or reply.result != 0 or io.response_len < @sizeOf(Reply))
        return error.QueryFailed;
    return decodeReply(reply.upiu, req.upiu[12]);
}

pub fn decodeReply(upiu: [32]u8, opcode: u8) !u32 {
    if (upiu[0] != 0x36 or upiu[6] != 0 or upiu[7] != 0 or
        upiu[12] != opcode or upiu[13] != 0 or upiu[14] != 0 or upiu[15] != 0)
        return error.InvalidQueryReply;
    const value = std.mem.readInt(u32, upiu[20..24], .big);
    // Write replies need not be used as proof of persistence; issue a new read.
    if (opcode == 0x03 and value > 2) return error.UnknownBootLun;
    return value;
}

pub fn readBootLun(path: [*:0]const u8) !u32 {
    const fd = block.open(path, 0 | block.o_nofollow);
    if (fd < 0) return error.OpenFailed;
    defer _ = block.close(fd);
    return readBootLunFd(fd);
}

pub fn readBootLunFd(fd: c_int) !u32 { return query(fd, null); }

// Only called by an explicitly authorized transaction after GPT readback.
// Compare-and-set is a userspace guard, not an atomic device operation.
pub fn writeBootLun(path: [*:0]const u8, expected: u32, target: u32) !void {
    if ((expected != 1 and expected != 2) or (target != 1 and target != 2))
        return error.InvalidBootLun;
    const fd = block.open(path, 2 | block.o_nofollow);
    if (fd < 0) return error.OpenFailed;
    defer _ = block.close(fd);
    return writeBootLunFd(fd, expected, target);
}

pub fn writeBootLunFd(fd: c_int, expected: u32, target: u32) !void {
    return transition(fd, expected, target, query);
}

// Shared transition logic is injectable for transport-independent tests.
pub fn transition(context: anytype, expected: u32, target: u32, query_fn: anytype) !void {
    if ((expected != 1 and expected != 2) or (target != 1 and target != 2))
        return error.InvalidBootLun;
    if (try query_fn(context, null) != expected) return error.BootLunChanged;
    if (expected == target) return;
    _ = try query_fn(context, target);
    if (try query_fn(context, null) != target) return error.BootLunReadbackMismatch;
}
