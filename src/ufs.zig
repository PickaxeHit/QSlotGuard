const std = @import("std");
const block = @import("block.zig");

// Linux sg_io_v4 UAPI, LP64. Query UPIUs are byte arrays in wire order.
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

pub fn readBootLun(path: [*:0]const u8) !u32 {
    const fd = block.open(path, 0); // read-only; some kernels may require O_RDWR for SG_IO
    if (fd < 0) return error.OpenFailed;
    defer _ = block.close(fd);
    var req: Request = .{};
    req.upiu[0] = 0x16; // QUERY_REQ
    req.upiu[5] = 0x01; // standard read
    req.upiu[12] = 0x03; // READ_ATTR
    req.upiu[13] = 0x00; // BOOT_LU_EN
    var reply: Reply = .{};
    var io: SgIoV4 = .{
        .request_len = @sizeOf(Request), .request = @intFromPtr(&req),
        .max_response_len = @sizeOf(Reply), .response = @intFromPtr(&reply),
    };
    if (block.ioctl(fd, 0x2285, &io) < 0) return error.QueryIoctlFailed;
    if (io.driver_status != 0 or io.transport_status != 0 or io.device_status != 0 or
        io.info & 1 != 0 or reply.result != 0 or io.response_len < @sizeOf(Reply))
        return error.QueryFailed;
    if (reply.upiu[0] != 0x36 or reply.upiu[6] != 0 or reply.upiu[7] != 0 or
        reply.upiu[12] != 0x03 or reply.upiu[13] != 0x00) return error.InvalidQueryReply;
    const value = std.mem.readInt(u32, reply.upiu[20..24], .big);
    if (value > 2) return error.UnknownBootLun;
    return value;
}
