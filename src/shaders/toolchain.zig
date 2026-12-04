//! The external shader tools a cook runs: `slangc` compiles Slang to SPIR-V,
//! and `spirv-cross` reflects that SPIR-V and emits GLSL.
//!
//! Each tool is selected independently. The first source that names it wins:
//!
//! 1. its cook flag, `--slangc` or `--spirv-cross` (CLI cooks only);
//! 2. its environment variable, `ZIMP_SLANGC` or `ZIMP_SPIRV_CROSS`;
//! 3. its executable name, searched for on PATH when the tool is spawned.
//!
//! The editor uses the same rules without the flags. Selecting a tool never
//! checks that it exists, so a cook that compiles no Slang needs neither tool.
//! `probe` checks a selection, and `fmtUnavailable` explains a tool that could
//! not run: which executable was tried and how to configure it.

const std = @import("std");
const builtin = @import("builtin");

const log = @import("../logger.zig");

pub const Tool = enum {
    slangc,
    spirv_cross,

    pub const all = std.enums.values(Tool);

    /// The default executable, searched for on PATH.
    pub fn executableName(tool: Tool) []const u8 {
        return switch (tool) {
            .slangc => "slangc",
            .spirv_cross => "spirv-cross",
        };
    }

    /// The `zimp cook` flag that selects the tool.
    pub fn flag(tool: Tool) []const u8 {
        return switch (tool) {
            .slangc => "--slangc",
            .spirv_cross => "--spirv-cross",
        };
    }

    pub fn fromFlag(arg: []const u8) ?Tool {
        for (all) |tool| {
            if (std.mem.eql(u8, tool.flag(), arg)) return tool;
        }
        return null;
    }

    /// The environment variable that selects the tool when its flag is absent.
    pub fn environmentVariable(tool: Tool) []const u8 {
        return switch (tool) {
            .slangc => "ZIMP_SLANGC",
            .spirv_cross => "ZIMP_SPIRV_CROSS",
        };
    }

    /// Makes the tool print its version and exit successfully.
    fn probeArgument(tool: Tool) []const u8 {
        return switch (tool) {
            .slangc => "-v",
            .spirv_cross => "--revision",
        };
    }
};

/// Where a tool's selection came from. Decides the advice when it cannot run.
pub const Source = enum {
    /// Nothing selected the tool: its executable name, searched for on PATH.
    default,
    /// The tool's cook flag.
    flag,
    /// The tool's environment variable.
    environment,
};

pub const Executable = struct {
    /// An absolute path, or a bare executable name (no directory separator)
    /// that is searched for on PATH when the tool is spawned.
    path: []const u8,
    source: Source,

    pub fn default(tool: Tool) Executable {
        return .{ .path = tool.executableName(), .source = .default };
    }

    /// True when `path` is searched for on PATH rather than opened directly.
    pub fn searchesPath(self: Executable) bool {
        return isBareName(self.path);
    }
};

pub const ShaderToolchain = struct {
    slangc: Executable = .default(.slangc),
    spirv_cross: Executable = .default(.spirv_cross),

    /// One configuration layer's value for each tool. Null leaves the choice
    /// to the next layer.
    pub const Settings = struct {
        slangc: ?[]const u8 = null,
        spirv_cross: ?[]const u8 = null,

        pub fn get(self: Settings, tool: Tool) ?[]const u8 {
            return switch (tool) {
                .slangc => self.slangc,
                .spirv_cross => self.spirv_cross,
            };
        }

        pub fn getPtr(self: *Settings, tool: Tool) *?[]const u8 {
            return switch (tool) {
                .slangc => &self.slangc,
                .spirv_cross => &self.spirv_cross,
            };
        }

        /// Reads `ZIMP_SLANGC` and `ZIMP_SPIRV_CROSS`. The result borrows
        /// `environ`'s strings.
        pub fn fromEnviron(environ: *const std.process.Environ.Map) Settings {
            var settings: Settings = .{};
            for (Tool.all) |tool| settings.getPtr(tool).* = environ.get(tool.environmentVariable());
            return settings;
        }
    };

    pub const Layers = struct {
        /// `--slangc` and `--spirv-cross`. Each wins over its environment variable.
        flags: Settings = .{},
        /// `ZIMP_SLANGC` and `ZIMP_SPIRV_CROSS`.
        environment: Settings = .{},
    };

    pub const ResolveError = error{
        /// A flag or environment variable that selects a tool is empty.
        EmptyToolPath,
        /// A relative path could not be made absolute because the current
        /// directory is unavailable.
        CurrentDirUnavailable,
    } || std.mem.Allocator.Error || std.Io.Cancelable;

    /// Selects each tool from `layers`, else its executable name.
    ///
    /// A relative path is made absolute against the current working directory
    /// now, so it names the same file when a tool is later spawned in another
    /// directory. A bare name, like the default, is searched for on PATH. The
    /// result owns its strings; release them with `deinit`.
    pub fn resolve(gpa: std.mem.Allocator, io: std.Io, layers: Layers) ResolveError!ShaderToolchain {
        const slangc = try resolveExecutable(gpa, io, .slangc, layers);
        errdefer gpa.free(slangc.path);
        const spirv_cross = try resolveExecutable(gpa, io, .spirv_cross, layers);
        return .{ .slangc = slangc, .spirv_cross = spirv_cross };
    }

    /// Copies the strings, so the copy outlives `self`'s. Release it with `deinit`.
    pub fn clone(self: ShaderToolchain, gpa: std.mem.Allocator) std.mem.Allocator.Error!ShaderToolchain {
        const slangc = try gpa.dupe(u8, self.slangc.path);
        errdefer gpa.free(slangc);
        const spirv_cross = try gpa.dupe(u8, self.spirv_cross.path);
        return .{
            .slangc = .{ .path = slangc, .source = self.slangc.source },
            .spirv_cross = .{ .path = spirv_cross, .source = self.spirv_cross.source },
        };
    }

    /// Frees a value returned by `resolve` or `clone`. Default-initialized
    /// values own nothing and must not be passed here.
    pub fn deinit(self: *ShaderToolchain, gpa: std.mem.Allocator) void {
        gpa.free(self.slangc.path);
        gpa.free(self.spirv_cross.path);
        self.* = undefined;
    }

    pub fn get(self: ShaderToolchain, tool: Tool) Executable {
        return switch (tool) {
            .slangc => self.slangc,
            .spirv_cross => self.spirv_cross,
        };
    }

    pub const Unavailable = struct {
        tool: Tool,
        executable: Executable,
        err: anyerror,
    };

    /// Explains that `tool` could not run because of `err`: the executable
    /// that was tried, where it came from and how to select another.
    pub fn fmtUnavailable(self: ShaderToolchain, tool: Tool, err: anyerror) std.fmt.Alt(Unavailable, formatUnavailable) {
        return .{ .data = .{ .tool = tool, .executable = self.get(tool), .err = err } };
    }

    fn formatUnavailable(data: Unavailable, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const name = data.tool.executableName();
        const exe = data.executable;
        const where = if (exe.searchesPath()) " on PATH" else "";
        // The executable started, so its path is right; its installation is not.
        const ran = data.err == error.ToolFailed;
        try w.print("{s} {s}: '{s}'{s}", .{ if (ran) "failed to run" else "could not run", name, exe.path, where });
        switch (exe.source) {
            .default => try w.print(" ({s}).", .{@errorName(data.err)}),
            .environment => try w.print(" from {s} ({s}).", .{ data.tool.environmentVariable(), @errorName(data.err) }),
            .flag => try w.print(" from {s} ({s}).", .{ data.tool.flag(), @errorName(data.err) }),
        }
        if (ran) {
            try w.print(" Check that it is a working {s} with its libraries (on Linux, the SDK lib directory on LD_LIBRARY_PATH)", .{name});
            return;
        }
        switch (exe.source) {
            .default => try w.print(" Add the directory containing {s} to PATH, set {s} to its path, or pass {s} <path> to zimp cook", .{
                name, data.tool.environmentVariable(), data.tool.flag(),
            }),
            .environment => try w.print(" Set {s} to the {s} executable, or unset it to search PATH for {s}", .{
                data.tool.environmentVariable(), name, name,
            }),
            .flag => try w.print(" Pass the {s} executable to {s}", .{ name, data.tool.flag() }),
        }
    }

    pub const ProbeError = error{
        /// The executable does not exist, or is not on PATH.
        ToolNotFound,
        /// The executable exists but could not be started.
        ToolUnavailable,
        /// The executable started but its version query failed.
        ToolFailed,
    } || std.mem.Allocator.Error || std.Io.Cancelable;

    /// Runs `tool`'s version query to check that the selected executable
    /// works. Logs the reason when it does not.
    pub fn probe(self: ShaderToolchain, gpa: std.mem.Allocator, io: std.Io, tool: Tool) ProbeError!void {
        const exe = self.get(tool);
        const result = std.process.run(gpa, io, .{
            .argv = &.{ exe.path, tool.probeArgument() },
            .stdout_limit = .limited(probe_output_limit),
            .stderr_limit = .limited(probe_output_limit),
        }) catch |err| {
            switch (err) {
                error.Canceled => return error.Canceled,
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
            log.err("{f}", .{self.fmtUnavailable(tool, err)});
            return if (err == error.FileNotFound) error.ToolNotFound else error.ToolUnavailable;
        };
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);

        if (result.term.success()) return;
        log.err("{f}", .{self.fmtUnavailable(tool, error.ToolFailed)});
        log.err("'{s} {s}' ended with {any}: {s}", .{ exe.path, tool.probeArgument(), result.term, result.stderr });
        return error.ToolFailed;
    }
};

const probe_output_limit = 64 * 1024;

fn resolveExecutable(gpa: std.mem.Allocator, io: std.Io, tool: Tool, layers: ShaderToolchain.Layers) ShaderToolchain.ResolveError!Executable {
    const value: []const u8, const source: Source = if (layers.flags.get(tool)) |value|
        .{ value, .flag }
    else if (layers.environment.get(tool)) |value|
        .{ value, .environment }
    else
        return .{ .path = try gpa.dupe(u8, tool.executableName()), .source = .default };

    if (value.len == 0) {
        switch (source) {
            .flag => log.err("{s} is empty; pass the path of the {s} executable", .{ tool.flag(), tool.executableName() }),
            .environment => log.err("{s} is set but empty; set it to the {s} executable, or unset it to search PATH", .{
                tool.environmentVariable(), tool.executableName(),
            }),
            .default => unreachable,
        }
        return error.EmptyToolPath;
    }

    if (std.fs.path.isAbsolute(value) or isBareName(value)) {
        return .{ .path = try gpa.dupe(u8, value), .source = source };
    }

    const cwd = std.process.currentPathAlloc(io, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => {
            log.err("cannot resolve relative {s} path '{s}': current directory unavailable ({s})", .{
                tool.executableName(), value, @errorName(err),
            });
            return error.CurrentDirUnavailable;
        },
    };
    defer gpa.free(cwd);
    return .{ .path = try std.fs.path.resolveAlloc(gpa, &.{ cwd, value }), .source = source };
}

/// A name with no directory separator, which spawning searches for on PATH.
fn isBareName(path: []const u8) bool {
    for (path) |byte| {
        if (std.fs.path.isSep(byte)) return false;
    }
    return true;
}

const testing = std.testing;

fn expectExecutable(expected_path: []const u8, expected_source: Source, actual: Executable) !void {
    try testing.expectEqualStrings(expected_path, actual.path);
    try testing.expectEqual(expected_source, actual.source);
}

fn testAbsolutePath(comptime name: []const u8) []const u8 {
    return if (builtin.os.tag == .windows) "C:\\sdk\\bin\\" ++ name ++ ".exe" else "/opt/sdk/bin/" ++ name;
}

test "resolve defaults each tool to its executable name on PATH" {
    var tools = try ShaderToolchain.resolve(testing.allocator, testing.io, .{});
    defer tools.deinit(testing.allocator);

    try expectExecutable("slangc", .default, tools.slangc);
    try expectExecutable("spirv-cross", .default, tools.spirv_cross);
    try testing.expect(tools.slangc.searchesPath());
    try testing.expect(tools.spirv_cross.searchesPath());
}

test "resolve selects each tool independently" {
    const slangc_flag = testAbsolutePath("slangc-flag");
    const spirv_cross_env = testAbsolutePath("spirv-cross-env");

    var tools = try ShaderToolchain.resolve(testing.allocator, testing.io, .{
        .flags = .{ .slangc = slangc_flag },
        .environment = .{ .spirv_cross = spirv_cross_env },
    });
    defer tools.deinit(testing.allocator);
    try expectExecutable(slangc_flag, .flag, tools.slangc);
    try expectExecutable(spirv_cross_env, .environment, tools.spirv_cross);

    var only_spirv_cross = try ShaderToolchain.resolve(testing.allocator, testing.io, .{
        .flags = .{ .spirv_cross = spirv_cross_env },
    });
    defer only_spirv_cross.deinit(testing.allocator);
    try expectExecutable("slangc", .default, only_spirv_cross.slangc);
    try expectExecutable(spirv_cross_env, .flag, only_spirv_cross.spirv_cross);
}

test "resolve prefers flags over the environment" {
    const slangc_flag = testAbsolutePath("slangc-flag");
    const spirv_cross_flag = testAbsolutePath("spirv-cross-flag");

    var tools = try ShaderToolchain.resolve(testing.allocator, testing.io, .{
        .flags = .{ .slangc = slangc_flag, .spirv_cross = spirv_cross_flag },
        .environment = .{ .slangc = testAbsolutePath("slangc-env"), .spirv_cross = testAbsolutePath("spirv-cross-env") },
    });
    defer tools.deinit(testing.allocator);

    try expectExecutable(slangc_flag, .flag, tools.slangc);
    try expectExecutable(spirv_cross_flag, .flag, tools.spirv_cross);
}

test "resolve rejects empty flags and environment variables" {
    try testing.expectError(error.EmptyToolPath, ShaderToolchain.resolve(testing.allocator, testing.io, .{
        .flags = .{ .slangc = "" },
    }));
    try testing.expectError(error.EmptyToolPath, ShaderToolchain.resolve(testing.allocator, testing.io, .{
        .environment = .{ .spirv_cross = "" },
    }));
    // An empty value for one tool fails after the other already resolved.
    try testing.expectError(error.EmptyToolPath, ShaderToolchain.resolve(testing.allocator, testing.io, .{
        .flags = .{ .slangc = testAbsolutePath("slangc") },
        .environment = .{ .spirv_cross = "" },
    }));

    // A flag shadows its environment variable, even an empty one.
    var tools = try ShaderToolchain.resolve(testing.allocator, testing.io, .{
        .flags = .{ .slangc = testAbsolutePath("slangc") },
        .environment = .{ .slangc = "" },
    });
    tools.deinit(testing.allocator);
}

test "resolve makes relative paths absolute against the current directory" {
    const cwd = try std.process.currentPathAlloc(testing.io, testing.allocator);
    defer testing.allocator.free(cwd);
    const relative = try std.fs.path.join(testing.allocator, &.{ "tools", "bin", "slangc" });
    defer testing.allocator.free(relative);
    const expected = try std.fs.path.resolveAlloc(testing.allocator, &.{ cwd, relative });
    defer testing.allocator.free(expected);

    var tools = try ShaderToolchain.resolve(testing.allocator, testing.io, .{
        .flags = .{ .slangc = relative },
        // A bare name is searched for on PATH, like the default.
        .environment = .{ .spirv_cross = "spirv-cross-2025" },
    });
    defer tools.deinit(testing.allocator);

    try expectExecutable(expected, .flag, tools.slangc);
    try testing.expect(std.fs.path.isAbsolute(tools.slangc.path));
    try testing.expect(!tools.slangc.searchesPath());
    try expectExecutable("spirv-cross-2025", .environment, tools.spirv_cross);
    try testing.expect(tools.spirv_cross.searchesPath());
}

test "Settings.fromEnviron reads each tool's variable" {
    var environ = std.process.Environ.Map.init(testing.allocator);
    defer environ.deinit();
    try testing.expectEqual(ShaderToolchain.Settings{}, ShaderToolchain.Settings.fromEnviron(&environ));

    try environ.put("ZIMP_SPIRV_CROSS", "/env/spirv-cross");
    try environ.put("ZIMP_SLANGC_EXTRA", "ignored");
    const settings = ShaderToolchain.Settings.fromEnviron(&environ);
    try testing.expect(settings.slangc == null);
    try testing.expectEqualStrings("/env/spirv-cross", settings.spirv_cross.?);
}

test "Tool.fromFlag recognizes only the tool flags" {
    try testing.expectEqual(Tool.slangc, Tool.fromFlag("--slangc").?);
    try testing.expectEqual(Tool.spirv_cross, Tool.fromFlag("--spirv-cross").?);
    try testing.expect(Tool.fromFlag("--spirv_cross") == null);
    try testing.expect(Tool.fromFlag("slangc") == null);
}

test "clone owns copies that outlive the original strings" {
    const slangc = try testing.allocator.dupe(u8, testAbsolutePath("slangc"));
    const borrowed: ShaderToolchain = .{ .slangc = .{ .path = slangc, .source = .environment } };
    var owned = try borrowed.clone(testing.allocator);
    defer owned.deinit(testing.allocator);

    @memset(slangc, 'x');
    testing.allocator.free(slangc);

    try expectExecutable(testAbsolutePath("slangc"), .environment, owned.slangc);
    try expectExecutable("spirv-cross", .default, owned.spirv_cross);
}

test "fmtUnavailable names the executable and how to configure it" {
    const tools: ShaderToolchain = .{
        .slangc = .{ .path = testAbsolutePath("slangc"), .source = .environment },
        .spirv_cross = .{ .path = testAbsolutePath("spirv-cross"), .source = .flag },
    };
    var buf: [512]u8 = undefined;

    const from_env = try std.fmt.bufPrint(&buf, "{f}", .{tools.fmtUnavailable(.slangc, error.FileNotFound)});
    try testing.expect(std.mem.indexOf(u8, from_env, testAbsolutePath("slangc")) != null);
    try testing.expect(std.mem.indexOf(u8, from_env, "from ZIMP_SLANGC (FileNotFound)") != null);
    try testing.expect(std.mem.indexOf(u8, from_env, "unset it to search PATH") != null);

    const from_flag = try std.fmt.bufPrint(&buf, "{f}", .{tools.fmtUnavailable(.spirv_cross, error.AccessDenied)});
    try testing.expect(std.mem.indexOf(u8, from_flag, testAbsolutePath("spirv-cross")) != null);
    try testing.expect(std.mem.indexOf(u8, from_flag, "from --spirv-cross (AccessDenied)") != null);

    const defaults: ShaderToolchain = .{};
    const from_path = try std.fmt.bufPrint(&buf, "{f}", .{defaults.fmtUnavailable(.spirv_cross, error.FileNotFound)});
    try testing.expectEqualStrings(
        "could not run spirv-cross: 'spirv-cross' on PATH (FileNotFound). Add the directory containing spirv-cross " ++
            "to PATH, set ZIMP_SPIRV_CROSS to its path, or pass --spirv-cross <path> to zimp cook",
        from_path,
    );

    // A tool that starts but fails is installed wrong, not selected wrong.
    const failed = try std.fmt.bufPrint(&buf, "{f}", .{tools.fmtUnavailable(.slangc, error.ToolFailed)});
    try testing.expect(std.mem.startsWith(u8, failed, "failed to run slangc: '" ++ comptime testAbsolutePath("slangc") ++ "' from ZIMP_SLANGC (ToolFailed)."));
    try testing.expect(std.mem.indexOf(u8, failed, "LD_LIBRARY_PATH") != null);
    try testing.expect(std.mem.indexOf(u8, failed, "Set ZIMP_SLANGC") == null);
}

test "probe reports a missing executable" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const missing = try std.fs.path.join(testing.allocator, &.{ root, "missing-slangc" });
    defer testing.allocator.free(missing);

    const tools: ShaderToolchain = .{ .slangc = .{ .path = missing, .source = .flag } };
    try testing.expectError(error.ToolNotFound, tools.probe(testing.allocator, testing.io, .slangc));
}

test "probe rejects a file that cannot be executed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "spirv-cross", .data = "not a program\n" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const not_executable = try std.fs.path.join(testing.allocator, &.{ root, "spirv-cross" });
    defer testing.allocator.free(not_executable);

    const tools: ShaderToolchain = .{ .spirv_cross = .{ .path = not_executable, .source = .environment } };
    try testing.expectError(error.ToolUnavailable, tools.probe(testing.allocator, testing.io, .spirv_cross));
}

/// CI sets this to "1" so a tool-backed test fails, instead of skipping, when
/// the configured shader tools are absent. build.zig reads it too.
const require_tools_variable = "ZIMP_REQUIRE_SHADER_TOOLS";

test "probe runs the shader tools selected by the test environment" {
    var environ = try testing.environ.createMap(testing.allocator);
    defer environ.deinit();
    const required = if (environ.get(require_tools_variable)) |value| std.mem.eql(u8, value, "1") else false;

    var tools = try ShaderToolchain.resolve(testing.allocator, testing.io, .{
        .environment = .fromEnviron(&environ),
    });
    defer tools.deinit(testing.allocator);

    for (Tool.all) |tool| {
        tools.probe(testing.allocator, testing.io, tool) catch |err| {
            // Only a default tool that is not installed may skip. A configured
            // path that does not work is a broken setup.
            if (err == error.ToolNotFound and tools.get(tool).source == .default and !required) return error.SkipZigTest;
            std.debug.print("{f}\n", .{tools.fmtUnavailable(tool, err)});
            return err;
        };
    }
}
