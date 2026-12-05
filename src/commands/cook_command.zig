const std = @import("std");
const builtin = @import("builtin");

const cook_pipeline = @import("cook/pipeline.zig");
const CookContext = @import("cook/context.zig").CookContext;
const ProjectCookInfo = @import("cook/context.zig").ProjectCookInfo;
const ProjectRoot = @import("../project/project_root.zig").ProjectRoot;
const TargetProfile = @import("../assets/cooked/target_profile.zig").TargetProfile;
const cook_metrics = @import("cook_metrics.zig");
const CountingAllocator = @import("../shared/counting_allocator.zig").CountingAllocator;
const log = @import("../logger.zig");
const Cache = @import("../cache/cache.zig").Cache;
const toolchain = @import("../shaders/toolchain.zig");
const ShaderToolchain = toolchain.ShaderToolchain;

pub const CookError = error{
    NotEnoughArguments,
    SourceDirNotFound,
    OutputDirNotFound,
    MissingFlagValue,
    ConflictingFlags,
    ProjectOpenFailed,
    OutOfMemory,
    UnknownFlag,
    DuplicateFlag,
    UnknownTargetProfile,
    /// `--slangc`, `--spirv-cross` or their environment variable is empty.
    EmptyToolPath,
    /// A relative tool path could not be made absolute.
    InvalidToolPath,
    Canceled,
};

pub const usage =
    \\Usage: zimp cook --source <source_dir> --output <output_dir> [options]
    \\       zimp cook --project <root> [options]
    \\
    \\Options:
    \\  --force                 Recook every asset, ignoring the incremental cache
    \\  --profile <gl41|desktop>
    \\                          Texture target profile (default: the project's, else the host's)
    \\  --slangc <path>         slangc executable (default: $ZIMP_SLANGC, else slangc on PATH)
    \\  --spirv-cross <path>    spirv-cross executable (default: $ZIMP_SPIRV_CROSS, else spirv-cross on PATH)
    \\
    \\A relative tool path is resolved against the current directory; a bare name is searched for on PATH.
;

pub const CookCommand = struct {
    source: std.Io.Dir,
    output: std.Io.Dir,
    output_path: []const u8 = ".",
    io: std.Io,
    allocator: std.mem.Allocator,
    force: bool = false,
    /// `--profile`; overrides the project's `target_profile`.
    target_profile: ?TargetProfile = null,
    /// Set in `--project` mode; owns the manifest strings that
    /// `source`/`output`/`output_path` were derived from.
    project_root: ?*ProjectRoot = null,
    /// Set by `parseFromArgs` from `--slangc`/`--spirv-cross`, then the
    /// environment, then PATH; owned. Null cooks with the PATH defaults.
    tools: ?ShaderToolchain = null,

    /// `environ` is the process environment; it supplies the shader tools
    /// that no flag selects.
    pub fn parseFromArgs(
        allocator: std.mem.Allocator,
        io: std.Io,
        args: []const [:0]const u8,
        environ: *const std.process.Environ.Map,
    ) CookError!CookCommand {
        const cwd = std.Io.Dir.cwd();
        var command: CookCommand = .{
            .source = cwd,
            .output = cwd,
            .io = io,
            .allocator = allocator,
        };

        var source_arg: ?[]const u8 = null;
        var output_arg: ?[]const u8 = null;
        var project_arg: ?[]const u8 = null;
        var tool_flags: ShaderToolchain.Settings = .{};

        var i: usize = 2;
        while (i < args.len) {
            if (std.mem.eql(u8, "--source", args[i])) {
                if (source_arg != null) return CookError.DuplicateFlag;
                if (i + 1 >= args.len) {
                    log.err("cook: missing value for --source", .{});
                    return CookError.MissingFlagValue;
                }
                source_arg = args[i + 1];
                i += 1;
            } else if (std.mem.eql(u8, "--output", args[i])) {
                if (output_arg != null) return CookError.DuplicateFlag;
                if (i + 1 >= args.len) {
                    log.err("cook: missing value for --output", .{});
                    return CookError.MissingFlagValue;
                }
                output_arg = args[i + 1];
                i += 1;
            } else if (std.mem.eql(u8, "--project", args[i])) {
                if (project_arg != null) return CookError.DuplicateFlag;
                if (i + 1 >= args.len) {
                    log.err("cook: missing value for --project", .{});
                    return CookError.MissingFlagValue;
                }
                project_arg = args[i + 1];
                i += 1;
            } else if (std.mem.eql(u8, "--profile", args[i])) {
                if (command.target_profile != null) return CookError.DuplicateFlag;
                if (i + 1 >= args.len) {
                    log.err("cook: missing value for --profile", .{});
                    return CookError.MissingFlagValue;
                }
                command.target_profile = TargetProfile.parse(args[i + 1]) orelse {
                    log.err("cook: unknown --profile '{s}'; expected gl41 or desktop", .{args[i + 1]});
                    return CookError.UnknownTargetProfile;
                };
                i += 1;
            } else if (toolchain.Tool.fromFlag(args[i])) |tool| {
                const value = tool_flags.getPtr(tool);
                if (value.* != null) {
                    log.err("cook: {s} given more than once", .{args[i]});
                    return CookError.DuplicateFlag;
                }
                if (i + 1 >= args.len) {
                    log.err("cook: missing value for {s}", .{args[i]});
                    return CookError.MissingFlagValue;
                }
                value.* = args[i + 1];
                i += 1;
            } else if (std.mem.eql(u8, "--force", args[i])) {
                if (command.force) return CookError.DuplicateFlag;
                command.force = true;
            } else {
                log.err("cook: unknown flag '{s}'\n{s}", .{ args[i], usage });
                return CookError.UnknownFlag;
            }

            i += 1;
        }

        if (project_arg != null and (source_arg != null or output_arg != null)) {
            log.err("cook: --project is mutually exclusive with --source/--output; the project manifest declares the directories", .{});
            return CookError.ConflictingFlags;
        }
        if (project_arg == null and (source_arg == null or output_arg == null)) {
            log.err("cook: both --source and --output are required\n{s}", .{usage});
            return CookError.NotEnoughArguments;
        }

        // Resolved before any directory opens, and before a cook could spawn a
        // tool in another working directory.
        var tools = ShaderToolchain.resolve(allocator, io, .{
            .flags = tool_flags,
            .environment = .fromEnviron(environ),
        }) catch |err| return switch (err) {
            error.EmptyToolPath => CookError.EmptyToolPath,
            error.OutOfMemory => CookError.OutOfMemory,
            error.CurrentDirUnavailable => CookError.InvalidToolPath,
            error.Canceled => CookError.Canceled,
        };
        errdefer tools.deinit(allocator);
        command.tools = tools;

        if (project_arg) |project_path| {
            return parseProjectMode(&command, allocator, io, project_path);
        }

        if (source_arg) |source_path| {
            command.source = std.Io.Dir.openDir(cwd, io, source_path, .{ .iterate = true }) catch |err| {
                log.err("cook: failed to open source directory '{s}': {s}. Ensure the directory exists and has the correct permissions", .{ source_path, @errorName(err) });
                return CookError.SourceDirNotFound;
            };
        }
        if (output_arg) |output_path| {
            command.output = std.Io.Dir.openDir(cwd, io, output_path, .{ .iterate = true }) catch |err| {
                command.source.close(io);
                log.err("cook: failed to open output directory '{s}': {s}. Ensure the directory exists and has the correct permissions", .{ output_path, @errorName(err) });
                return CookError.OutputDirNotFound;
            };
            command.output_path = output_path;
        }

        return command;
    }

    fn parseProjectMode(command: *CookCommand, allocator: std.mem.Allocator, io: std.Io, project_path: []const u8) CookError!CookCommand {
        const pr = try allocator.create(ProjectRoot);
        errdefer allocator.destroy(pr);

        pr.* = ProjectRoot.open(allocator, io, project_path) catch |err| {
            log.err("cook: failed to open project '{s}': {s}. The directory must contain .fusion/fusion.proj", .{ project_path, @errorName(err) });
            return CookError.ProjectOpenFailed;
        };
        errdefer pr.deinit();

        command.project_root = pr;
        command.source = pr.openDir(pr.manifest.assets_dir, .{ .iterate = true }) catch |err| {
            log.err("cook: failed to open project assets dir '{s}': {s}", .{ pr.manifest.assets_dir, @errorName(err) });
            return CookError.SourceDirNotFound;
        };
        command.output = pr.makeOpenDir(pr.manifest.cooked_assets_dir) catch |err| {
            command.source.close(io);
            log.err("cook: failed to open project cooked dir '{s}': {s}", .{ pr.manifest.cooked_assets_dir, @errorName(err) });
            return CookError.OutputDirNotFound;
        };
        command.output_path = pr.resolve(pr.arena.allocator(), pr.manifest.cooked_assets_dir) catch {
            return CookError.OutOfMemory;
        };

        return command.*;
    }

    pub fn run(self: *const CookCommand, progress: std.Progress.Node) !void {
        const MetricsAllocator = std.heap.DebugAllocator(.{
            .enable_memory_limit = true,
            .thread_safe = true,
            .safety = false,
        });

        if (builtin.mode == .debug) {
            var debug_allocator: MetricsAllocator = .{
                .backing_allocator = self.allocator,
            };
            defer _ = debug_allocator.deinit();

            var counting = CountingAllocator.init(debug_allocator.allocator());
            return self.runWithAllocator(counting.allocator(), &counting, progress);
        }

        var counting = CountingAllocator.init(self.allocator);
        return self.runWithAllocator(counting.allocator(), &counting, progress);
    }

    fn runWithAllocator(
        self: *const CookCommand,
        allocator: std.mem.Allocator,
        counting: *CountingAllocator,
        progress: std.Progress.Node,
    ) !void {
        const context: CookContext = .{
            .io = self.io,
            .source = self.source,
            .output = self.output,
            .output_path = self.output_path,
            .force = self.force,
            .target_profile = self.resolvedTargetProfile(),
            .tools = self.tools orelse .{},
            .project = if (self.project_root) |pr| ProjectCookInfo{
                .project_id = pr.manifest.project_id,
                .root_dir = pr.root_dir,
                .manifest_path = pr.manifest.asset_manifest,
            } else null,
        };

        const metrics = try cook_pipeline.run(allocator, counting, &context, progress);

        var total_duration_buf: [32]u8 = undefined;
        log.info("Cooked {d} assets in {s} ({d} cooked, {d} cached, {d} errored)", .{
            metrics.assets_total,
            cook_metrics.fmtDuration(metrics.total_ns, &total_duration_buf),
            metrics.assets_cooked,
            metrics.assets_cached,
            metrics.assets_errored,
        });
        cook_metrics.logSummary(&metrics);
        if (metrics.assets_errored > 0) return error.AssetCookFailed;
    }

    /// `--profile`, then the project's `target_profile`, then the host's.
    pub fn resolvedTargetProfile(self: *const CookCommand) TargetProfile {
        if (self.target_profile) |profile| return profile;
        if (self.project_root) |pr| if (pr.manifest.target_profile) |profile| return profile;
        return .host();
    }

    pub fn deinit(self: *const CookCommand) void {
        self.source.close(self.io);
        self.output.close(self.io);
        if (self.project_root) |pr| {
            pr.deinit();
            self.allocator.destroy(pr);
        }
        if (self.tools) |tools| {
            var owned = tools;
            owned.deinit(self.allocator);
        }
    }
};

const testing = std.testing;
const no_environ: std.process.Environ.Map = .init(testing.allocator);

test "CookCommand.parseFromArgs errors with NotEnoughArguments when no flags provided" {
    const args: []const [:0]const u8 = &.{ "zimp", "cook" };
    const result = CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ);
    try testing.expectError(CookError.NotEnoughArguments, result);
}

test "CookCommand.parseFromArgs errors with NotEnoughArguments with only --source" {
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--source", "." };
    const result = CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ);
    try testing.expectError(CookError.NotEnoughArguments, result);
}

test "CookCommand.parseFromArgs errors with NotEnoughArguments with only --output" {
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--output", "." };
    const result = CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ);
    try testing.expectError(CookError.NotEnoughArguments, result);
}

test "CookCommand.parseFromArgs errors with SourceDirNotFound for nonexistent source" {
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--source", "nonexistent_dir_abc123", "--output", "." };
    const result = CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ);
    try testing.expectError(CookError.SourceDirNotFound, result);
}

test "CookCommand.parseFromArgs errors with OutputDirNotFound for nonexistent output" {
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--output", "nonexistent_dir_abc123" };
    const result = CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ);
    try testing.expectError(CookError.OutputDirNotFound, result);
}

test "CookCommand.parseFromArgs succeeds with valid args" {
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--output", "." };
    const cmd = try CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ);
    defer cmd.deinit();

    try testing.expect((try cmd.source.stat(testing.io)).kind == .directory);
    try testing.expect((try cmd.output.stat(testing.io)).kind == .directory);
}

test "CookCommand.parseFromArgs succeeds with force arg" {
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--output", ".", "--force" };
    const cmd = try CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ);
    defer cmd.deinit();

    try testing.expect(cmd.force == true);
    try testing.expect((try cmd.source.stat(testing.io)).kind == .directory);
    try testing.expect((try cmd.output.stat(testing.io)).kind == .directory);
}

test "CookCommand.parseFromArgs accepts flags in any order" {
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--output", ".", "--source", "." };
    const cmd = try CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ);
    defer cmd.deinit();

    try testing.expect(cmd.force == false);
    try testing.expect((try cmd.source.stat(testing.io)).kind == .directory);
    try testing.expect((try cmd.output.stat(testing.io)).kind == .directory);
}

test "CookCommand.parseFromArgs rejects unknown flags even when argument count is sufficient" {
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--foo", "a", "--bar", "b" };
    try testing.expectError(CookError.UnknownFlag, CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ));
}

test "CookCommand.parseFromArgs rejects duplicate flags" {
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--source", ".", "--output", "." };
    try testing.expectError(CookError.DuplicateFlag, CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ));
}

test "CookCommand.run executes without error" {
    var source_tmp = testing.tmpDir(.{});
    defer source_tmp.cleanup();
    var output_tmp = testing.tmpDir(.{});
    defer output_tmp.cleanup();
    const source_dir = try std.Io.Dir.openDir(source_tmp.dir, testing.io, ".", .{ .iterate = true });
    defer source_dir.close(testing.io);
    const output_dir = try std.Io.Dir.openDir(output_tmp.dir, testing.io, ".", .{ .iterate = true });
    defer output_dir.close(testing.io);

    const cmd: CookCommand = .{
        .source = source_dir,
        .output = output_dir,
        .io = testing.io,
        .allocator = testing.allocator,
    };
    try cmd.run(.none);

    const cache_file = try output_tmp.dir.openFile(testing.io, ".zcache", .{});
    cache_file.close(testing.io);
    try testing.expectError(error.FileNotFound, source_tmp.dir.openFile(testing.io, ".zcache", .{}));
}

test "CookCommand.run reports failures without leaving stale output" {
    var source_tmp = testing.tmpDir(.{});
    defer source_tmp.cleanup();
    var output_tmp = testing.tmpDir(.{});
    defer output_tmp.cleanup();

    const source_file = try source_tmp.dir.createFile(testing.io, "bad.zamat", .{});
    var source_buf: [64]u8 = undefined;
    var source_writer = source_file.writer(testing.io, &source_buf);
    try source_writer.interface.writeAll("this is not valid material toml");
    try source_writer.interface.flush();
    source_file.close(testing.io);

    const stale_file = try output_tmp.dir.createFile(testing.io, "bad.zamat", .{});
    var stale_buf: [16]u8 = undefined;
    var stale_writer = stale_file.writer(testing.io, &stale_buf);
    try stale_writer.interface.writeAll("stale");
    try stale_writer.interface.flush();
    stale_file.close(testing.io);

    const source_dir = try std.Io.Dir.openDir(source_tmp.dir, testing.io, ".", .{ .iterate = true });
    defer source_dir.close(testing.io);
    const output_dir = try std.Io.Dir.openDir(output_tmp.dir, testing.io, ".", .{ .iterate = true });
    defer output_dir.close(testing.io);

    const cmd: CookCommand = .{
        .source = source_dir,
        .output = output_dir,
        .io = testing.io,
        .allocator = testing.allocator,
    };
    try testing.expectError(error.AssetCookFailed, cmd.run(.none));
    try testing.expectError(error.FileNotFound, output_tmp.dir.openFile(testing.io, "bad.zamat", .{}));

    const cache_file = try output_tmp.dir.openFile(testing.io, ".zcache", .{});
    cache_file.close(testing.io);
}

test "CookCommand.run recooks after sources before others were deleted" {
    var source_tmp = testing.tmpDir(.{});
    defer source_tmp.cleanup();
    var output_tmp = testing.tmpDir(.{});
    defer output_tmp.cleanup();

    // Materials that fail to cook still get cache entries, in path order, so
    // the first cook leaves one entry per file: a, b, c, d, e.
    const names = [_][]const u8{ "a.zamat", "b.zamat", "c.zamat", "d.zamat", "e.zamat" };
    for (names) |name| {
        const file = try source_tmp.dir.createFile(testing.io, name, .{});
        var buf: [64]u8 = undefined;
        var writer = file.writer(testing.io, &buf);
        try writer.interface.writeAll("not a material");
        try writer.interface.flush();
        file.close(testing.io);
    }

    const source_dir = try std.Io.Dir.openDir(source_tmp.dir, testing.io, ".", .{ .iterate = true });
    defer source_dir.close(testing.io);
    const output_dir = try std.Io.Dir.openDir(output_tmp.dir, testing.io, ".", .{ .iterate = true });
    defer output_dir.close(testing.io);
    const cmd: CookCommand = .{
        .source = source_dir,
        .output = output_dir,
        .io = testing.io,
        .allocator = testing.allocator,
    };
    try testing.expectError(error.AssetCookFailed, cmd.run(.none));

    // Deleting the first two shifts every remaining cache entry down by two.
    // Cache lookups for c, d, and e must follow, not reuse their old slots.
    try source_tmp.dir.deleteFile(testing.io, "a.zamat");
    try source_tmp.dir.deleteFile(testing.io, "b.zamat");
    try testing.expectError(error.AssetCookFailed, cmd.run(.none));

    var cache = try Cache.readFile(testing.allocator, testing.io, output_tmp.dir, ".zcache");
    defer cache.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), cache.entries.items.len);
    for (cache.entries.items, [_][]const u8{ "c.zamat", "d.zamat", "e.zamat" }) |entry, name| {
        try testing.expectEqualStrings(name, entry.source_path);
    }
}

test "CookCommand.deinit cleans up without error" {
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--output", "." };
    const cmd = try CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ);
    cmd.deinit();
}

test "CookCommand.parseFromArgs rejects --project combined with --source/--output" {
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--project", ".", "--source", "." };
    const result = CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ);
    try testing.expectError(CookError.ConflictingFlags, result);
}

test "CookCommand.parseFromArgs rejects --project without a manifest" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var real_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPathFile(testing.io, ".", &real_path_buf);

    const root_z = try testing.allocator.dupeSentinel(u8, real_path_buf[0..len], '\x00');
    defer testing.allocator.free(root_z);
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--project", root_z };
    const result = CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ);
    try testing.expectError(CookError.ProjectOpenFailed, result);
}

const project_manifest_mod = @import("../project/manifest.zig");
const builtin_registry = @import("../builtin/registry.zig");
const manifest_derive = @import("../manifest/derive.zig");
const manifest_codec = @import("../manifest/codec.zig");

fn runProjectCook(root_path: [:0]const u8) !void {
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--project", root_path };
    const cmd = try CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ);
    defer cmd.deinit();
    try cmd.run(.none);
}

test "project cook derives stable ids" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A minimal project: manifest + one authored shader source.
    const project: project_manifest_mod.ProjectManifest = .{
        .project_id = .parseComptime("bf5a424f-e93e-4977-9a7a-0c522318dfdc"),
    };
    try project.save(testing.allocator, testing.io, tmp.dir);
    try tmp.dir.createDirPath(testing.io, "assets/shaders");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "assets/shaders/tri.vert",
        .data = "#version 460 core\nvoid main() { gl_Position = vec4(0.0); }\n",
    });

    var real_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPathFile(testing.io, ".", &real_path_buf);
    const root_path = try testing.allocator.dupeSentinel(u8, real_path_buf[0..len], '\x00');
    defer testing.allocator.free(root_path);

    try runProjectCook(root_path);

    const manifest_bytes_1 = try tmp.dir.readFileAlloc(testing.io, ".fusion/assets.zmanifest", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(manifest_bytes_1);

    var m1 = try manifest_codec.decode(testing.allocator, manifest_bytes_1);
    defer m1.deinit();
    try testing.expectEqual(builtin_registry.assets.len + 1, m1.entries.len);
    const authored_entry = m1.findBySourcePath(
        "shaders/tri.vert",
    ).?;
    const expected_id = manifest_derive.assetIdForPath(
        project.project_id,
        "shaders/tri.vert",
    );

    try testing.expect(authored_entry.id.eql(expected_id));
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.access(
            testing.io,
            "assets/shaders/tri.vert.zmeta",
            .{},
        ),
    );

    for (builtin_registry.assets) |builtin_source| {
        const entry = m1.findBySourcePath(builtin_source.path).?;
        try testing.expect(entry.id.eql(builtin_registry.idFor(builtin_source.path)));
        try testing.expectEqual(builtin_source.hashBytes(), entry.content_hash);
        try testing.expectEqual(@as(u64, builtin_source.bytes.len), entry.source_size);
        try testing.expect(!entry.generated);
        const cooked_path = try std.fs.path.join(testing.allocator, &.{ ".fusion/cooked", entry.cooked_path });
        defer testing.allocator.free(cooked_path);
        try tmp.dir.access(testing.io, cooked_path, .{});
    }

    try runProjectCook(root_path);
    const manifest_bytes_2 = try tmp.dir.readFileAlloc(testing.io, ".fusion/assets.zmanifest", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(manifest_bytes_2);
    try testing.expectEqualStrings(manifest_bytes_1, manifest_bytes_2);

    try tmp.dir.deleteFile(testing.io, ".fusion/assets.zmanifest");
    try tmp.dir.deleteTree(testing.io, ".fusion/cooked");
    try runProjectCook(root_path);
    const manifest_bytes_3 = try tmp.dir.readFileAlloc(testing.io, ".fusion/assets.zmanifest", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(manifest_bytes_3);
    var m3 = try manifest_codec.decode(testing.allocator, manifest_bytes_3);
    defer m3.deinit();
    try testing.expect(m3.findBySourcePath("shaders/tri.vert").?.id.eql(authored_entry.id));

    const source = try tmp.dir.readFileAlloc(
        testing.io,
        "assets/shaders/tri.vert",
        testing.allocator,
        .limited(4096),
    );
    defer testing.allocator.free(source);

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "assets/shaders/tri2.vert",
        .data = source,
    });
    try runProjectCook(root_path);

    const manifest_bytes_4 = try tmp.dir.readFileAlloc(
        testing.io,
        ".fusion/assets.zmanifest",
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(manifest_bytes_4);

    var m4 = try manifest_codec.decode(
        testing.allocator,
        manifest_bytes_4,
    );
    defer m4.deinit();

    const copied = m4.findBySourcePath("shaders/tri2.vert").?;
    try testing.expect(!copied.id.eql(expected_id));
    try testing.expect(copied.id.eql(
        manifest_derive.assetIdForPath(
            project.project_id,
            "shaders/tri2.vert",
        ),
    ));
}

test "CookCommand.parseFromArgs reads --profile" {
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--output", ".", "--profile", "gl41" };
    const cmd = try CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ);
    defer cmd.deinit();

    try testing.expectEqual(TargetProfile.gl41, cmd.resolvedTargetProfile());
}

test "CookCommand.parseFromArgs defaults to the host profile" {
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--output", "." };
    const cmd = try CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ);
    defer cmd.deinit();

    try testing.expectEqual(TargetProfile.host(), cmd.resolvedTargetProfile());
}

test "CookCommand.parseFromArgs rejects unknown and duplicate --profile" {
    const unknown: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--output", ".", "--profile", "metal" };
    try testing.expectError(CookError.UnknownTargetProfile, CookCommand.parseFromArgs(testing.allocator, testing.io, unknown, &no_environ));
    const duplicate: []const [:0]const u8 = &.{ "zimp", "cook", "--profile", "gl41", "--profile", "desktop" };
    try testing.expectError(CookError.DuplicateFlag, CookCommand.parseFromArgs(testing.allocator, testing.io, duplicate, &no_environ));
}

fn testEnviron(slangc: ?[]const u8, spirv_cross: ?[]const u8) !std.process.Environ.Map {
    var environ = std.process.Environ.Map.init(testing.allocator);
    errdefer environ.deinit();
    try environ.put("PATH", "/usr/bin");
    if (slangc) |value| try environ.put("ZIMP_SLANGC", value);
    if (spirv_cross) |value| try environ.put("ZIMP_SPIRV_CROSS", value);
    return environ;
}

fn testToolPath(comptime name: []const u8) [:0]const u8 {
    return if (builtin.os.tag == .windows) "C:\\sdk\\" ++ name ++ ".exe" else "/opt/sdk/" ++ name;
}

fn expectTool(expected_path: []const u8, expected_source: toolchain.Source, actual: toolchain.Executable) !void {
    try testing.expectEqualStrings(expected_path, actual.path);
    try testing.expectEqual(expected_source, actual.source);
}

test "CookCommand.parseFromArgs defaults the shader tools to PATH" {
    var environ = try testEnviron(null, null);
    defer environ.deinit();
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--output", "." };
    const cmd = try CookCommand.parseFromArgs(testing.allocator, testing.io, args, &environ);
    defer cmd.deinit();

    try expectTool("slangc", .default, cmd.tools.?.slangc);
    try expectTool("spirv-cross", .default, cmd.tools.?.spirv_cross);
}

test "CookCommand.parseFromArgs selects each shader tool independently" {
    var environ = try testEnviron(null, testToolPath("env-spirv-cross"));
    defer environ.deinit();

    const slangc_only: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--output", ".", "--slangc", testToolPath("flag-slangc") };
    const first = try CookCommand.parseFromArgs(testing.allocator, testing.io, slangc_only, &environ);
    defer first.deinit();
    try expectTool(testToolPath("flag-slangc"), .flag, first.tools.?.slangc);
    try expectTool(testToolPath("env-spirv-cross"), .environment, first.tools.?.spirv_cross);

    const spirv_cross_only: []const [:0]const u8 = &.{ "zimp", "cook", "--spirv-cross", testToolPath("flag-spirv-cross"), "--source", ".", "--output", "." };
    const second = try CookCommand.parseFromArgs(testing.allocator, testing.io, spirv_cross_only, &no_environ);
    defer second.deinit();
    try expectTool("slangc", .default, second.tools.?.slangc);
    try expectTool(testToolPath("flag-spirv-cross"), .flag, second.tools.?.spirv_cross);
}

test "CookCommand.parseFromArgs prefers tool flags over the environment" {
    var environ = try testEnviron(testToolPath("env-slangc"), testToolPath("env-spirv-cross"));
    defer environ.deinit();

    const env_only: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--output", "." };
    const from_env = try CookCommand.parseFromArgs(testing.allocator, testing.io, env_only, &environ);
    defer from_env.deinit();
    try expectTool(testToolPath("env-slangc"), .environment, from_env.tools.?.slangc);
    try expectTool(testToolPath("env-spirv-cross"), .environment, from_env.tools.?.spirv_cross);

    const both: []const [:0]const u8 = &.{
        "zimp",     "cook",                      "--source",      ".",                              "--output", ".",
        "--slangc", testToolPath("flag-slangc"), "--spirv-cross", testToolPath("flag-spirv-cross"),
    };
    const from_flags = try CookCommand.parseFromArgs(testing.allocator, testing.io, both, &environ);
    defer from_flags.deinit();
    try expectTool(testToolPath("flag-slangc"), .flag, from_flags.tools.?.slangc);
    try expectTool(testToolPath("flag-spirv-cross"), .flag, from_flags.tools.?.spirv_cross);
}

test "CookCommand.parseFromArgs resolves a relative tool flag against the launching directory" {
    const relative = if (builtin.os.tag == .windows) "tools\\slangc.exe" else "tools/slangc";
    const cwd = try std.process.currentPathAlloc(testing.io, testing.allocator);
    defer testing.allocator.free(cwd);
    const expected = try std.fs.path.resolveAlloc(testing.allocator, &.{ cwd, relative });
    defer testing.allocator.free(expected);

    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--output", ".", "--slangc", relative };
    const cmd = try CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ);
    defer cmd.deinit();
    try expectTool(expected, .flag, cmd.tools.?.slangc);
}

test "CookCommand.parseFromArgs rejects empty, missing and duplicate tool values" {
    const empty_flag: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--output", ".", "--slangc", "" };
    try testing.expectError(CookError.EmptyToolPath, CookCommand.parseFromArgs(testing.allocator, testing.io, empty_flag, &no_environ));

    var empty_env = try testEnviron(null, "");
    defer empty_env.deinit();
    const plain: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--output", "." };
    try testing.expectError(CookError.EmptyToolPath, CookCommand.parseFromArgs(testing.allocator, testing.io, plain, &empty_env));
    // A flag shadows its empty environment variable.
    const shadowed: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--output", ".", "--spirv-cross", testToolPath("spirv-cross") };
    const cmd = try CookCommand.parseFromArgs(testing.allocator, testing.io, shadowed, &empty_env);
    cmd.deinit();

    const missing_slangc: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--output", ".", "--slangc" };
    try testing.expectError(CookError.MissingFlagValue, CookCommand.parseFromArgs(testing.allocator, testing.io, missing_slangc, &no_environ));
    const missing_spirv_cross: []const [:0]const u8 = &.{ "zimp", "cook", "--source", ".", "--output", ".", "--spirv-cross" };
    try testing.expectError(CookError.MissingFlagValue, CookCommand.parseFromArgs(testing.allocator, testing.io, missing_spirv_cross, &no_environ));

    const duplicate_slangc: []const [:0]const u8 = &.{ "zimp", "cook", "--slangc", testToolPath("a"), "--source", ".", "--output", ".", "--slangc", testToolPath("b") };
    try testing.expectError(CookError.DuplicateFlag, CookCommand.parseFromArgs(testing.allocator, testing.io, duplicate_slangc, &no_environ));
    const duplicate_spirv_cross: []const [:0]const u8 = &.{ "zimp", "cook", "--spirv-cross", testToolPath("a"), "--spirv-cross", testToolPath("a") };
    try testing.expectError(CookError.DuplicateFlag, CookCommand.parseFromArgs(testing.allocator, testing.io, duplicate_spirv_cross, &no_environ));
}

test "CookCommand.parseFromArgs releases resolved tools when a directory fails to open" {
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--source", "nonexistent_dir_abc123", "--output", ".", "--slangc", testToolPath("slangc") };
    // The testing allocator reports the tool strings if they leak.
    try testing.expectError(CookError.SourceDirNotFound, CookCommand.parseFromArgs(testing.allocator, testing.io, args, &no_environ));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const project_args: []const [:0]const u8 = &.{ "zimp", "cook", "--project", root, "--spirv-cross", testToolPath("spirv-cross") };
    try testing.expectError(CookError.ProjectOpenFailed, CookCommand.parseFromArgs(testing.allocator, testing.io, project_args, &no_environ));
}

test "CookCommand.run cooks GLSL with shader tools that do not exist" {
    var source_tmp = testing.tmpDir(.{});
    defer source_tmp.cleanup();
    var output_tmp = testing.tmpDir(.{});
    defer output_tmp.cleanup();
    try source_tmp.dir.writeFile(testing.io, .{
        .sub_path = "tri.vert",
        .data = "#version 460 core\nvoid main() { gl_Position = vec4(0.0); }\n",
    });
    const root = try output_tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const missing_slangc = try std.fs.path.join(testing.allocator, &.{ root, "missing", "slangc" });
    defer testing.allocator.free(missing_slangc);

    const source_dir = try std.Io.Dir.openDir(source_tmp.dir, testing.io, ".", .{ .iterate = true });
    defer source_dir.close(testing.io);
    const output_dir = try std.Io.Dir.openDir(output_tmp.dir, testing.io, ".", .{ .iterate = true });
    defer output_dir.close(testing.io);
    const cmd: CookCommand = .{
        .source = source_dir,
        .output = output_dir,
        .io = testing.io,
        .allocator = testing.allocator,
        .tools = try ShaderToolchain.clone(.{ .slangc = .{ .path = missing_slangc, .source = .flag } }, testing.allocator),
    };
    defer if (cmd.tools) |tools| {
        var owned = tools;
        owned.deinit(testing.allocator);
    };

    try cmd.run(.none);
    try output_tmp.dir.access(testing.io, "tri.vert.zshdr", .{});
}

test "loose project cook succeeds when the configured shader tools are missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const project: project_manifest_mod.ProjectManifest = .{
        .project_id = .parseComptime("bf5a424f-e93e-4977-9a7a-0c522318dfdc"),
    };
    try project.save(testing.allocator, testing.io, tmp.dir);
    try tmp.dir.createDirPath(testing.io, "assets/shaders");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "assets/shaders/tri.vert",
        .data = "#version 410 core\nvoid main() { gl_Position = vec4(0.0); }\n",
    });

    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const missing_slangc = try std.fs.path.join(testing.allocator, &.{ root, "no-sdk", "slangc" });
    defer testing.allocator.free(missing_slangc);
    const missing_spirv_cross = try std.fs.path.join(testing.allocator, &.{ root, "no-sdk", "spirv-cross" });
    defer testing.allocator.free(missing_spirv_cross);
    var environ = try testEnviron(missing_slangc, missing_spirv_cross);
    defer environ.deinit();

    // No GLSL or builtin asset spawns a tool, so selecting absent ones is fine
    // until a Slang shader needs them.
    const args: []const [:0]const u8 = &.{ "zimp", "cook", "--project", root };
    const cmd = try CookCommand.parseFromArgs(testing.allocator, testing.io, args, &environ);
    defer cmd.deinit();
    try expectTool(missing_slangc, .environment, cmd.tools.?.slangc);
    try cmd.run(.none);

    try tmp.dir.access(testing.io, ".fusion/cooked/shaders/tri.vert.zshdr", .{});
    try tmp.dir.access(testing.io, ".fusion/assets.zmanifest", .{});
}
