const std = @import("std");

/// A background run of `function` that its owner restarts only after the previous run finishes. `is_running` clears as
/// soon as `function` returns, so the owner polls it instead of waiting on a running pass.
pub fn BackgroundTask(comptime function: anytype) type {
    const Args = std.meta.ArgsTuple(@TypeOf(function));
    const Result = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
    return struct {
        is_running: std.atomic.Value(bool) = .init(false),
        future: ?std.Io.Future(Result) = null,

        /// Reaps the finished previous run, returning its error, and starts the next one with `is_running` set.
        pub fn start(task: *@This(), io: std.Io, args: Args) !void {
            if (task.future) |*f| {
                // Clear it even on error, or the next start awaits the same future again.
                defer task.future = null;
                try f.await(io);
            }
            task.is_running.store(true, .seq_cst);
            task.future = io.concurrent(run, .{ task, args }) catch io.async(run, .{ task, args });
        }

        fn run(task: *@This(), args: Args) Result {
            defer task.is_running.store(false, .seq_cst);
            return @call(.auto, function, args);
        }

        /// Cancels the run and waits for it. A run that ended because of the cancel is not a fault.
        pub fn cancel(task: *@This(), io: std.Io) void {
            if (task.future) |*f| {
                _ = f.cancel(io) catch |err| {
                    if (@intFromError(err) != @intFromError(error.Canceled)) std.log.err("background task failed: {any}", .{err});
                };
            }
            task.future = null;
        }
    };
}

test {
    std.testing.refAllDecls(@This());
}
