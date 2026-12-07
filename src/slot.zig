const std = @import("std");
const gpt = @import("gpt.zig");
const block = @import("block.zig");
pub const Slot = enum { a, b };
pub const Mode = enum { same, placeholder, distinct, invalid, boot_lu };
pub const Pair = struct { a: gpt.Part, b: gpt.Part };

pub fn mode(p: Pair) Mode {
    const al = p.a.boot_lun orelse 0;
    const bl = p.b.boot_lun orelse 0;
    if (al != 0 or bl != 0) {
        if (al == 1 and bl == 2) return .boot_lu;
        return .invalid;
    }
    const ai = std.mem.eql(u8, &p.a.guid, &gpt.inactive_guid);
    const bi = std.mem.eql(u8, &p.b.guid, &gpt.inactive_guid);
    if (ai and bi) return .invalid;
    if (std.mem.eql(u8, &p.a.guid, &p.b.guid)) return .same;
    if (ai or bi) return .placeholder;
    return .distinct;
}

// Slot attribute policy follows Qualcomm ABL SetActiveSlot and SM8750 observations.
// The placeholder GUID is descriptive, not authoritative for active identity.
pub const active_mask: u64 = @as(u64, 1) << 50;
pub const boot_byte_mask: u64 = @as(u64, 0xff) << 48;
pub const priority_mask: u64 = @as(u64, 3) << 48;

pub const Plan = struct {
    guids: [2]gpt.Guid,
    attrs: [2]u64,
    skipped: bool = false,
};

pub fn planActive(p: Pair, target: Slot, is_boot: bool) !Plan {
    const m = mode(p);
    if (m == .invalid) return error.InvalidPair;
    const aa = p.a.active();
    const ba = p.b.active();
    var out: Plan = .{ .guids = .{ p.a.guid, p.b.guid }, .attrs = .{ p.a.attrs, p.b.attrs } };
    if (aa and ba) return error.AmbiguousActiveSlot;
    if (!aa and !ba) {
        if (is_boot) return error.UnknownActiveSlot;
        out.skipped = true;
        return out;
    }
    const current_active: Slot = if (aa) .a else .b;
    if (current_active == target and !is_boot) return out;
    if (m == .boot_lu) {
        // Both physical boot LUs must retain their own usable firmware GUID.
        // Reject differing GUIDs until that platform's policy is established.
        if (!std.mem.eql(u8, &p.a.guid, &p.b.guid)) return error.UnknownBootLuGuidPolicy;
        if (is_boot) return error.InvalidPair;
    } else if (current_active != target) {
        out.guids = .{ p.b.guid, p.a.guid };
    }
    const new: usize = if (target == .a) 0 else 1;
    const old: usize = 1 - new;
    if (is_boot) {
        out.attrs[new] = (out.attrs[new] & ~boot_byte_mask) | (@as(u64, 0x3f) << 48);
        out.attrs[old] = (out.attrs[old] & ~(active_mask | priority_mask)) | (@as(u64, 2) << 48);
    } else {
        out.attrs[new] |= active_mask;
        out.attrs[old] &= ~active_mask;
    }
    return out;
}

pub fn planGuid(p: Pair, target: Slot) ![2]gpt.Guid {
    return (try planActive(p, target, false)).guids;
}

pub fn markSuccessful(attrs: u64) !u64 {
    if (attrs & (@as(u64, 1) << 55) != 0) return error.UnbootableSlot;
    return attrs | (@as(u64, 1) << 54);
}

pub fn parseSlot(text: []const u8) !?Slot {
    var result: ?Slot = null;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        // cmdline is tokenized by whitespace; bootconfig may have spaces around '='.
        var words = std.mem.tokenizeAny(u8, line, " \t");
        while (words.next()) |word| {
            const key = "androidboot.slot_suffix";
            const le_key = "systemd.setenv=";
            var value: []const u8 = undefined;
            if (std.mem.startsWith(u8, word, le_key)) {
                const env = std.mem.trim(u8, word[le_key.len..], "\"");
                if (!std.mem.startsWith(u8, env, "SLOT_SUFFIX=")) continue;
                value = env["SLOT_SUFFIX".len..];
            } else if (std.mem.startsWith(u8, word, key)) {
                value = word[key.len..];
            } else continue;
            if (value.len == 0) {
                const eq = words.next() orelse return error.BadSlotSuffix;
                if (!std.mem.eql(u8, eq, "=")) return error.BadSlotSuffix;
                value = words.next() orelse return error.BadSlotSuffix;
            } else {
                if (value[0] != '=') continue;
                value = value[1..];
            }
            value = std.mem.trim(u8, value, "\"");
            const s: Slot = if (std.mem.eql(u8, value, "_a")) .a else if (std.mem.eql(u8, value, "_b")) .b else return error.BadSlotSuffix;
            if (result != null and result.? != s) return error.ConflictingSlotSuffix;
            result = s;
        }
    }
    return result;
}

pub fn current() !Slot {
    var cmd: [16384]u8 = undefined;
    var cfg: [65536]u8 = undefined;
    const c = try parseSlot(try block.readText("/proc/cmdline", &cmd));
    const bootconfig = block.readText("/proc/bootconfig", &cfg) catch |err| switch (err) {
        error.OpenFailed => "",
        else => return err,
    };
    const b = try parseSlot(bootconfig);
    if (c != null and b != null and c.? != b.?) return error.ConflictingSlotSuffix;
    return c orelse b orelse error.UnknownCurrentSlot;
}
