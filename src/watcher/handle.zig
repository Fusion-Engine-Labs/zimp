const std = @import("std");

const ProjectManifest = @import("../project/manifest.zig").ProjectManifest;
const CookContext = @import("../commands/cook/context.zig").CookContext;
const ShaderToolchain = @import("../shaders/toolchain.zig").ShaderToolchain;
const watcher_mod = @import("watcher.zig");

pub const Options = watcher_mod.Options;
const CookResult = watcher_mod.CookResult;
const Callback = watcher_mod.Callback;

const Watcher = watcher_mod.Watcher;
const WatcherRunResult = @typeInfo(@TypeOf(Watcher.run)).@"fn".return_type.?;

pub const WaitForInitialCookError = error{
    InitialCookFailed,
};

const WatchHandle = @This();

gpa: std.mem.Allocator,
io: std.Io,
project: *const ProjectManifest,
source: std.Io.Dir,
output: std.Io.Dir,
output_path: [:0]const u8,
/// Owned copy of `Options.tools`. The watcher's cook context borrows it, so
/// it is freed only after `stop` has ended the watcher.
tools: ShaderToolchain,
watcher: Watcher,
future: std.Io.Future(WatcherRunResult),

pub fn stop(self: *WatchHandle) void {
    self.watcher.stop();

    _ = self.future.cancel(self.io) catch {};
    self.watcher.deinit();

    self.source.close(self.io);
    self.output.close(self.io);
    self.gpa.free(self.output_path);
    self.tools.deinit(self.gpa);

    const gpa = self.gpa;
    gpa.destroy(self);
}

pub fn waitForInitialCook(self: *const WatchHandle) !void {
    while (true) {
        switch (self.watcher.initialCookState()) {
            .pending => try self.io.sleep(.fromMilliseconds(10), .awake),
            .succeeded => return,
            .failed => return WaitForInitialCookError.InitialCookFailed,
        }
    }
}

pub fn start(
    /// Must be thread-safe: cooking work is dispatched concurrently.
    gpa: std.mem.Allocator,
    io: std.Io,
    project: *const ProjectManifest,
    root_dir: std.Io.Dir,
    /// Copied: the caller may free `options.tools` once this returns.
    options: Options,
    callback: Callback,
) !*WatchHandle {
    const handle = try gpa.create(WatchHandle);
    errdefer gpa.destroy(handle);

    handle.gpa = gpa;
    handle.io = io;
    handle.project = project;

    handle.source = try root_dir.openDir(io, handle.project.assets_dir, .{ .iterate = true });
    errdefer handle.source.close(io);

    handle.output = try root_dir.createDirPathOpen(io, handle.project.cooked_assets_dir, .{ .open_options = .{ .iterate = true } });
    errdefer handle.output.close(io);

    handle.output_path = try root_dir.realPathFileAlloc(io, handle.project.cooked_assets_dir, gpa);
    errdefer gpa.free(handle.output_path);

    handle.tools = try options.tools.clone(gpa);
    errdefer handle.tools.deinit(gpa);

    // Every later cook sees only the handle's copy of the tool strings.
    var watcher_options = options;
    watcher_options.tools = handle.tools;

    const ctx: CookContext = .{
        .io = io,
        .source = handle.source,
        .output = handle.output,
        .output_path = handle.output_path,
        .force = false,
        .target_profile = handle.project.target_profile orelse .host(),
        .tools = handle.tools,
        .project = .{
            .project_id = handle.project.project_id,
            .root_dir = root_dir,
            .manifest_path = handle.project.asset_manifest,
        },
    };

    handle.watcher = Watcher.init(gpa, io, ctx, watcher_options, callback);
    errdefer handle.watcher.deinit();
    handle.future = try std.Io.concurrent(io, Watcher.run, .{&handle.watcher});

    return handle;
}

const testing = std.testing;
const ProjectId = @import("../id/id_types.zig").ProjectId;

const TestObserver = struct {
    calls: std.atomic.Value(usize) = .init(0),

    fn onCook(ctx: ?*anyopaque, result: watcher_mod.CookResult) void {
        _ = result;
        const self: *TestObserver = @ptrCast(@alignCast(ctx.?));
        _ = self.calls.fetchAdd(1, .monotonic);
    }

    fn callback(self: *TestObserver) Callback {
        return .{ .ctx = self, .on_cook = onCook };
    }
};

fn waitForCalls(observer: *const TestObserver, expected: usize) !void {
    var attempt: usize = 0;
    while (attempt < 200) : (attempt += 1) {
        if (observer.calls.load(.acquire) >= expected) return;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TimedOut;
}

fn testProject(tmp: testing.TmpDir) !ProjectManifest {
    const manifest: ProjectManifest = .{
        .project_id = ProjectId.parseComptime("bf5a424f-e93e-4977-9a7a-0c522318dfdc"),
    };
    try manifest.save(testing.allocator, testing.io, tmp.dir);
    try tmp.dir.createDirPath(testing.io, "assets");
    return manifest.cloneOwned(testing.allocator);
}

test "WatchHandle starts an initial cook and creates the output directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var project = try testProject(tmp);
    defer project.deinit(testing.allocator);

    var observer = TestObserver{};
    const handle = try start(testing.allocator, testing.io, &project, tmp.dir, .{
        .poll_interval = .fromMilliseconds(10),
        .debounce = .fromMilliseconds(5),
        .debounce_Max = .fromMilliseconds(100),
    }, observer.callback());

    try handle.waitForInitialCook();
    try testing.expectEqual(@as(usize, 1), observer.calls.load(.acquire));
    try tmp.dir.access(testing.io, ".fusion/cooked", .{});

    handle.stop();
}

test "WatchHandle reports an unsuccessful initial cook" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var project = try testProject(tmp);
    defer project.deinit(testing.allocator);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/bad.jpg", .data = "not a JPEG" });

    const handle = try start(testing.allocator, testing.io, &project, tmp.dir, .{}, .{});
    defer handle.stop();

    try testing.expectError(WaitForInitialCookError.InitialCookFailed, handle.waitForInitialCook());
}

/// Copies the tools each cook reports, since `CookResult.tools` is borrowed.
const ToolObserver = struct {
    const max_cooks = 4;
    const Recorded = struct {
        slangc: [std.Io.Dir.max_path_bytes]u8 = undefined,
        slangc_len: usize = 0,
        spirv_cross: [std.Io.Dir.max_path_bytes]u8 = undefined,
        spirv_cross_len: usize = 0,

        fn slangcPath(self: *const Recorded) []const u8 {
            return self.slangc[0..self.slangc_len];
        }

        fn spirvCrossPath(self: *const Recorded) []const u8 {
            return self.spirv_cross[0..self.spirv_cross_len];
        }
    };

    cooks: [max_cooks]Recorded = @splat(.{}),
    calls: std.atomic.Value(usize) = .init(0),

    fn onCook(ctx: ?*anyopaque, result: CookResult) void {
        const self: *ToolObserver = @ptrCast(@alignCast(ctx.?));
        const index = self.calls.load(.monotonic);
        if (index < max_cooks) {
            const recorded = &self.cooks[index];
            @memcpy(recorded.slangc[0..result.tools.slangc.path.len], result.tools.slangc.path);
            recorded.slangc_len = result.tools.slangc.path.len;
            @memcpy(recorded.spirv_cross[0..result.tools.spirv_cross.path.len], result.tools.spirv_cross.path);
            recorded.spirv_cross_len = result.tools.spirv_cross.path.len;
        }
        // Publishes the recording to the test thread.
        _ = self.calls.fetchAdd(1, .release);
    }

    fn callback(self: *ToolObserver) Callback {
        return .{ .ctx = self, .on_cook = onCook };
    }

    fn waitForCalls(self: *const ToolObserver, expected: usize) !void {
        var attempt: usize = 0;
        while (attempt < 400) : (attempt += 1) {
            if (self.calls.load(.acquire) >= expected) return;
            try testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.TimedOut;
    }
};

test "WatchHandle gives the initial and later cooks the configured shader tools" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var project = try testProject(tmp);
    defer project.deinit(testing.allocator);

    // Absolute paths that need not exist: no GLSL cook spawns the tools.
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const expected_slangc = try std.fs.path.join(testing.allocator, &.{ root, "sdk", "bin", "slangc" });
    defer testing.allocator.free(expected_slangc);
    const expected_spirv_cross = try std.fs.path.join(testing.allocator, &.{ root, "sdk", "bin", "spirv-cross" });
    defer testing.allocator.free(expected_spirv_cross);

    // The caller's strings die as soon as `start` returns, so the cooks can
    // only see the handle's copies.
    const caller_slangc = try testing.allocator.dupe(u8, expected_slangc);
    const caller_spirv_cross = try testing.allocator.dupe(u8, expected_spirv_cross);

    var observer = ToolObserver{};
    const handle = start(testing.allocator, testing.io, &project, tmp.dir, .{
        .poll_interval = .fromMilliseconds(10),
        .debounce = .fromMilliseconds(5),
        .debounce_Max = .fromMilliseconds(100),
        .tools = .{
            .slangc = .{ .path = caller_slangc, .source = .environment },
            .spirv_cross = .{ .path = caller_spirv_cross, .source = .environment },
        },
    }, observer.callback()) catch |err| {
        testing.allocator.free(caller_slangc);
        testing.allocator.free(caller_spirv_cross);
        return err;
    };
    defer handle.stop();

    @memset(caller_slangc, 'x');
    @memset(caller_spirv_cross, 'x');
    testing.allocator.free(caller_slangc);
    testing.allocator.free(caller_spirv_cross);

    try handle.waitForInitialCook();
    try observer.waitForCalls(1);

    // Let run() take its baseline snapshot, then change a source.
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "assets/triangle.obj",
        .data = "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n",
    });
    try observer.waitForCalls(2);

    for (observer.cooks[0..2]) |*cook| {
        try testing.expectEqualStrings(expected_slangc, cook.slangcPath());
        try testing.expectEqualStrings(expected_spirv_cross, cook.spirvCrossPath());
    }
    try testing.expectEqualStrings(expected_slangc, handle.watcher.ctx.tools.slangc.path);
    try testing.expectEqual(.environment, handle.watcher.ctx.tools.slangc.source);
}

test "WatchHandle.stop during the initial cook releases the shader tools" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var project = try testProject(tmp);
    defer project.deinit(testing.allocator);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "assets/triangle.obj",
        .data = "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n",
    });

    var tools = try ShaderToolchain.resolve(testing.allocator, testing.io, .{
        .environment = .{ .slangc = "slangc-from-env" },
    });
    defer tools.deinit(testing.allocator);

    // Stops without waiting; the testing allocator reports leaked or
    // double-freed tool strings.
    const handle = try start(testing.allocator, testing.io, &project, tmp.dir, .{ .tools = tools }, .{});
    handle.stop();
}

test "WatchHandle.start propagates a missing asset directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const manifest: ProjectManifest = .{
        .project_id = ProjectId.parseComptime("bf5a424f-e93e-4977-9a7a-0c522318dfdc"),
    };
    try manifest.save(testing.allocator, testing.io, tmp.dir);

    var project = try manifest.cloneOwned(testing.allocator);
    defer project.deinit(testing.allocator);
    try testing.expectError(error.FileNotFound, start(testing.allocator, testing.io, &project, tmp.dir, .{}, .{}));
}
