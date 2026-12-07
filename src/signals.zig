// Linux libc sigset_t ABI (glibc and musl use 128 bytes).
// QSG's transaction code runs synchronously on the main thread.
const block = @import("block.zig");
const SigSet = extern struct { words: [128 / @sizeOf(c_ulong)]c_ulong };
extern "c" fn sigemptyset(set: *SigSet) c_int;
extern "c" fn sigaddset(set: *SigSet, signal: c_int) c_int;
extern "c" fn pthread_sigmask(how: c_int, set: ?*const SigSet, old: ?*SigSet) c_int;
const termination_signals = [_]c_int{1, 2, 3, 13, 15}; // HUP, INT, QUIT, PIPE, TERM
const sig_block: c_int = 0;
const sig_setmask: c_int = 2;

pub const Guard = struct {
    previous: SigSet,

    pub fn enter() !Guard {
        var set: SigSet = .{ .words = @splat(0) };
        var previous: SigSet = .{ .words = @splat(0) };
        if (sigemptyset(&set) != 0) return error.SignalSetFailed;
        for (termination_signals) |sig| {
            if (sigaddset(&set, sig) != 0) return error.SignalSetFailed;
        }
        if (pthread_sigmask(sig_block, &set, &previous) != 0) return error.SignalMaskFailed;
        return .{ .previous = previous };
    }

    // Restore, never discard pending signals. With default dispositions a
    // pending termination signal may terminate the process here, after cleanup.
    pub fn restore(self: Guard) void {
        if (pthread_sigmask(sig_setmask, &self.previous, null) != 0)
            block.output(2, "qsg: failed to restore signal mask\n");
    }
};
