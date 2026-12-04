const std = @import("std");
const builtin = @import("builtin");

const CountingAllocator = @import("../shared/counting_allocator.zig").CountingAllocator;
const CookContext = @import("../commands/cook/context.zig").CookContext;
const CookMetrics = @import("../commands/cook_metrics.zig").CookMetrics;
const cook_metrics = @import("../commands/cook_metrics.zig");
const cook_pipeline = @import("../commands/cook/pipeline.zig");
const Snapshot = @import("snapshot.zig");
const wake_mod = @import("wake.zig");
const ShaderToolchain = @import("../shaders/toolchain.zig").ShaderToolchain;
const log = @import("../logger.zig");

pub const Options = struct {
    poll_interval: std.Io.Duration = .fromMilliseconds(500),
    debounce: std.Io.Duration = .fromMilliseconds(250),
    debounce_Max: std.Io.Duration = .fromSeconds(5),
    /// Shader tools for every cook. `WatchHandle.start` copies the strings,
    /// so the caller may free its own once `start` returns.
    tools: ShaderToolchain = .{},
};

pub const CookResult = struct {
    metrics: CookMetrics,
    ok: bool,
    /// The shader tools this cook was given. Borrowed from the watcher:
    /// valid only during the callback.
    tools: ShaderToolchain = .{},
};

pub const InitialCookState = enum(u8) {
    pending,
    succeeded,
    failed,
};

// optional observer
pub const Callback = struct {
    ctx: ?*anyopaque = null,
    on_cook: ?*const fn (ctx: ?*anyopaque, result: CookResult) void = null,

    fn notify(self: Callback, result: CookResult) void {
        if (self.on_cook) |f| {
            f(self.ctx, result);
        }
    }
};

pub const Watcher = @This();

gpa: std.mem.Allocator,
io: std.Io,
ctx: CookContext,
options: Options,
callback: Callback = .{},
wake: wake_mod.WakeSource,
should_stop: std.atomic.Value(bool) = .init(false),
initial_cook_state: std.atomic.Value(InitialCookState) = .init(.pending),

pub fn init(gpa: std.mem.Allocator, io: std.Io, ctx: CookContext, options: Options, callback: Callback) Watcher {
    return .{
        .gpa = gpa,
        .io = io,
        .ctx = ctx,
        .options = options,
        .callback = callback,
        .wake = wake_mod.WakeSource.init(gpa, io, ctx.source),
    };
}

pub fn deinit(self: *Watcher) void {
    self.wake.deinit();
}

pub fn stop(self: *Watcher) void {
    self.should_stop.store(true, .release);
}

pub fn initialCookState(self: *const Watcher) InitialCookState {
    return self.initial_cook_state.load(.acquire);
}

pub fn run(self: *Watcher) !void {
    log.info("watch: watching for changes (poll {f}, debounce {f})", .{
        self.options.poll_interval, self.options.debounce,
    });

    // ensure everything is cooked before we start watching
    const initial_result = self.cook();
    self.initial_cook_state.store(if (initial_result.ok) .succeeded else .failed, .release);

    var current = try Snapshot.capture(self.gpa, self.io, self.ctx.source);
    defer current.deinit();

    self.wake.sync(&current);

    while (!self.should_stop.load(.acquire)) {
        switch (self.wake.wait(self.io, self.options.poll_interval)) {
            .canceled => return,
            .timeout, .activity => {},
        }

        if (self.should_stop.load(.acquire)) {
            return;
        }

        var next = try Snapshot.capture(self.gpa, self.io, self.ctx.source);
        if (Snapshot.eql(&current, &next)) {
            next.deinit();
            continue;
        }

        next = self.settle(next) catch |err| switch (err) {
            error.Canceled => return,
            else => return err,
        };

        Snapshot.logDiff(&current, &next);
        current.deinit();
        current = next;

        self.wake.sync(&current);
        _ = self.cook();
    }
}

fn cook(self: *Watcher) CookResult {
    var counting = CountingAllocator.init(self.gpa);
    const progress = if (builtin.is_test)
        std.Progress.Node.none
    else
        std.Progress.start(self.io, .{ .root_name = "Cooking project assets" });
    defer progress.end();

    const metrics = cook_pipeline.run(counting.allocator(), &counting, &self.ctx, progress) catch |err| {
        log.err("watch: cook failed: {s}", .{@errorName(err)});
        const result: CookResult = .{ .metrics = .{}, .ok = false, .tools = self.ctx.tools };
        self.callback.notify(result);
        return result;
    };
    self.ctx.force = false;

    const ok = metrics.assets_errored == 0;
    if (ok) {
        var total_duration_buf: [32]u8 = undefined;
        log.info("watch: cooked {d} assets in {s} ({d} cooked, {d} cached)", .{
            metrics.assets_total,
            cook_metrics.fmtDuration(metrics.total_ns, &total_duration_buf),
            metrics.assets_cooked,
            metrics.assets_cached,
        });
    } else {
        log.warn("watch: cooked finished with {d} error(s); will retry on next change", .{metrics.assets_errored});
    }

    const result: CookResult = .{ .metrics = metrics, .ok = ok, .tools = self.ctx.tools };
    self.callback.notify(result);
    return result;
}

fn settle(self: *Watcher, first: Snapshot) !Snapshot {
    var latest = first;
    errdefer latest.deinit();

    const start = std.Io.Clock.Timestamp.now(self.io, .awake);
    while (true) {
        try self.io.sleep(self.options.debounce, .awake);

        var again = try Snapshot.capture(self.gpa, self.io, self.ctx.source);
        const quiet = Snapshot.eql(&latest, &again);
        latest.deinit();

        latest = again;
        if (quiet) {
            return latest;
        }

        const now = std.Io.Clock.Timestamp.now(self.io, .awake);
        if (start.durationTo(now).raw.nanoseconds >= self.options.debounce_Max.nanoseconds) {
            log.warn("watch: tree still changing after {f}; cooking anyway", .{self.options.debounce_Max});
            return latest;
        }
    }
}

const testing = std.testing;

const Observer = struct {
    calls: std.atomic.Value(usize) = .init(0),
    successful_calls: std.atomic.Value(usize) = .init(0),
    failed_calls: std.atomic.Value(usize) = .init(0),
    last_cooked: std.atomic.Value(u32) = .init(0),

    fn onCook(ctx: ?*anyopaque, result: CookResult) void {
        const self: *Observer = @ptrCast(@alignCast(ctx.?));
        _ = self.calls.fetchAdd(1, .monotonic);
        if (result.ok) {
            _ = self.successful_calls.fetchAdd(1, .monotonic);
        } else {
            _ = self.failed_calls.fetchAdd(1, .monotonic);
        }
        self.last_cooked.store(result.metrics.assets_cooked, .release);
    }

    fn callback(self: *Observer) Callback {
        return .{ .ctx = self, .on_cook = onCook };
    }
};

fn testContext(source: std.Io.Dir, output: std.Io.Dir) CookContext {
    return .{
        .io = testing.io,
        .source = source,
        .output = output,
        .output_path = ".",
        .force = false,
    };
}

fn waitForCalls(observer: *const Observer, expected: usize) !void {
    var attempt: usize = 0;
    while (attempt < 200) : (attempt += 1) {
        if (observer.calls.load(.acquire) >= expected) return;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TimedOut;
}

test "Watcher stop records a cooperative stop request" {
    var source_tmp = testing.tmpDir(.{});
    defer source_tmp.cleanup();
    var output_tmp = testing.tmpDir(.{});
    defer output_tmp.cleanup();

    const source = try source_tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer source.close(testing.io);
    const output = try output_tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer output.close(testing.io);
    var watcher = Watcher.init(testing.allocator, testing.io, testContext(source, output), .{}, .{});
    defer watcher.deinit();

    try testing.expect(!watcher.should_stop.load(.acquire));
    watcher.stop();
    try testing.expect(watcher.should_stop.load(.acquire));
}

test "Watcher settle returns a stable snapshot" {
    var source_tmp = testing.tmpDir(.{});
    defer source_tmp.cleanup();
    var output_tmp = testing.tmpDir(.{});
    defer output_tmp.cleanup();
    try source_tmp.dir.writeFile(testing.io, .{ .sub_path = "mesh.obj", .data = "v 0 0 0\n" });

    const source = try source_tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer source.close(testing.io);
    const output = try output_tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer output.close(testing.io);

    var watcher = Watcher.init(testing.allocator, testing.io, testContext(source, output), .{
        .debounce = .fromMilliseconds(1),
    }, .{});
    defer watcher.deinit();

    const first = try Snapshot.capture(testing.allocator, testing.io, source);
    var settled = try watcher.settle(first);
    defer settled.deinit();

    try testing.expectEqual(@as(usize, 1), settled.files.count());
    try testing.expect(settled.files.contains("mesh.obj"));
}

test "Watcher cook reports successful empty source trees" {
    var source_tmp = testing.tmpDir(.{});
    defer source_tmp.cleanup();
    var output_tmp = testing.tmpDir(.{});
    defer output_tmp.cleanup();

    const source = try source_tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer source.close(testing.io);
    const output = try output_tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer output.close(testing.io);
    var observer = Observer{};
    var watcher = Watcher.init(testing.allocator, testing.io, testContext(source, output), .{}, observer.callback());
    defer watcher.deinit();

    _ = watcher.cook();

    try testing.expectEqual(@as(usize, 1), observer.calls.load(.acquire));
    try testing.expectEqual(@as(usize, 1), observer.successful_calls.load(.acquire));
    try testing.expectEqual(@as(usize, 0), observer.failed_calls.load(.acquire));
    try testing.expectEqual(@as(u32, 0), observer.last_cooked.load(.acquire));
}

test "Watcher runs an initial cook and recooks a changed asset" {
    var source_tmp = testing.tmpDir(.{});
    defer source_tmp.cleanup();
    var output_tmp = testing.tmpDir(.{});
    defer output_tmp.cleanup();
    try source_tmp.dir.writeFile(testing.io, .{
        .sub_path = "triangle.obj",
        .data = "v 0 0 0\n" ++
            "v 1 0 0\n" ++
            "v 0 1 0\n" ++
            "f 1 2 3\n",
    });
    try source_tmp.dir.createDirPath(testing.io, "materials");
    try source_tmp.dir.createDirPath(testing.io, "shaders");
    try source_tmp.dir.writeFile(testing.io, .{
        .sub_path = "materials/triangle_DefaultMaterial.zamat",
        .data = "[material]\nshader = \"shaders/basic\"\n",
    });
    try source_tmp.dir.writeFile(testing.io, .{
        .sub_path = "shaders/basic.vert",
        .data = "#version 450\nvoid main() { gl_Position = vec4(0.0); }\n",
    });
    try source_tmp.dir.writeFile(testing.io, .{
        .sub_path = "shaders/basic.frag",
        .data = "#version 450\nlayout(location = 0) out vec4 color;\nvoid main() { color = vec4(1.0); }\n",
    });

    const source = try source_tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer source.close(testing.io);
    const output = try output_tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer output.close(testing.io);

    var observer = Observer{};
    var watcher = Watcher.init(testing.allocator, testing.io, testContext(source, output), .{
        .poll_interval = .fromMilliseconds(10),
        .debounce = .fromMilliseconds(5),
        .debounce_Max = .fromMilliseconds(100),
    }, observer.callback());
    defer watcher.deinit();

    var future = try std.Io.concurrent(testing.io, Watcher.run, .{&watcher});
    errdefer _ = future.cancel(testing.io) catch {};

    try waitForCalls(&observer, 1);
    try output_tmp.dir.access(testing.io, "triangle.zmesh", .{});

    // Give run() time to establish its baseline snapshot after the initial
    // callback, then make a real source change for the next watcher tick.
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try source_tmp.dir.writeFile(testing.io, .{
        .sub_path = "triangle.obj",
        .data = "v 0 0 0\n" ++
            "v 2 0 0\n" ++
            "v 0 2 0\n" ++
            "f 1 2 3\n",
    });
    try waitForCalls(&observer, 2);

    watcher.stop();
    try future.cancel(testing.io);

    try testing.expectEqual(@as(usize, 2), observer.successful_calls.load(.acquire));
    try testing.expectEqual(@as(usize, 0), observer.failed_calls.load(.acquire));
    try testing.expect(observer.last_cooked.load(.acquire) >= 1);
}
