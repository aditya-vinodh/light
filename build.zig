const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // Compile Lua 5.5.1 directly into the binary
    mod.addIncludePath(b.path("vendor/lua"));
    mod.addCSourceFiles(.{
        .root = b.path("vendor/lua"),
        .files = &.{
            "lapi.c",     "lauxlib.c", "lbaselib.c", "lcode.c",   "lcorolib.c",
            "lctype.c",   "ldblib.c",  "ldebug.c",   "ldo.c",     "ldump.c",
            "lfunc.c",    "lgc.c",     "linit.c",    "liolib.c",  "llex.c",
            "lmathlib.c", "lmem.c",    "loadlib.c",  "lobject.c", "lopcodes.c",
            "loslib.c",   "lparser.c", "lstate.c",   "lstring.c", "lstrlib.c",
            "ltable.c",   "ltablib.c", "ltm.c",      "lundump.c", "lutf8lib.c",
            "lvm.c",      "lzio.c",
        },
        .flags = &.{"-std=c99"},
    });

    // Compile SQLite 3.54.1 directly into the binary (with FTS5 full-text search)
    mod.addIncludePath(b.path("vendor/sqlite"));
    mod.addCSourceFiles(.{
        .root = b.path("vendor/sqlite"),
        .files = &.{"sqlite3.c"},
        .flags = &.{
            "-DSQLITE_ENABLE_FTS5",
            "-DSQLITE_THREADSAFE=1",
        },
    });

    const exe = b.addExecutable(.{
        .name = "light",
        .root_module = mod,
    });
    b.installArtifact(exe);

    // `zig build run` (terminal REPL)
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run light terminal REPL");
    run_step.dependOn(&run_cmd.step);

    // `zig build serve` (HTTP + SSE web server)
    const serve_cmd = b.addRunArtifact(exe);
    serve_cmd.addArg("serve");
    serve_cmd.step.dependOn(b.getInstallStep());
    const serve_step = b.step("serve", "Run light HTTP/SSE web server");
    serve_step.dependOn(&serve_cmd.step);

    // `zig build test`
    const unit_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
