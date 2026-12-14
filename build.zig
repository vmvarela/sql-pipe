const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Use -Dbundle-sqlite=true to compile sqlite3.c from lib/ instead of
    // linking the system library. Required for cross-compilation.
    const bundle_sqlite = b.option(
        bool,
        "bundle-sqlite",
        "Compile SQLite from lib/sqlite3.c (enables cross-compilation)",
    ) orelse false;

    // Version: release CI injects from git tag with -Dversion=X.Y.Z
    const version = b.option(
        []const u8,
        "version",
        "Override version string (default: from build.zig.zon)",
    ) orelse "0.0.0-dev";

    const exe = b.addExecutable(.{
        .name = "sql-pipe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });

    // Inject version string as a compile-time option accessible via @import("build_options")
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);
    exe.root_module.addOptions("build_options", build_options);

    // Translate sqlite3.h to Zig declarations, exposed as @import("c").
    // We always use lib/sqlite3.h for stable type declarations regardless of
    // whether we bundle or link the system SQLite library.
    const translate_c = b.addTranslateC(.{
        .root_source_file = b.path("lib/sqlite3.h"),
        .target = target,
        .optimize = optimize,
    });
    exe.root_module.addImport("c", translate_c.createModule());

    // Translate yaml.h to Zig declarations, exposed as @import("yaml").
    // libyaml is always bundled (no --bundle-yaml option) — it's tiny and
    // not always available as a system library.
    const translate_yaml = b.addTranslateC(.{
        .root_source_file = b.path("lib/yaml/yaml_translate.h"),
        .target = target,
        .optimize = optimize,
    });
    exe.root_module.addImport("yaml", translate_yaml.createModule());

    // Windows REPL uses C stdio for line-oriented stdin handling.
    if (target.result.os.tag == .windows) {
        const translate_stdio = b.addTranslateC(.{
            .root_source_file = b.path("lib/windows_stdio.h"),
            .target = target,
            .optimize = optimize,
        });
        exe.root_module.addImport("c_stdio", translate_stdio.createModule());
    }

    // Parquet reader: pure Zig library with pure-Zig compression codecs (zstd, gzip, snappy, lz4, brotli).
    // Replaces bundled carquet C library + zstd/lz4/zlib C sources.
    // codecs=zig-only: no C compression sources are compiled (all codecs are pure Zig).
    const zig_parquet = b.dependency("zig_parquet", .{
        .target = target,
        .optimize = optimize,
        .codecs = "zig-only",
    });
    exe.root_module.addImport("zig_parquet", zig_parquet.module("parquet"));

    if (bundle_sqlite) {
        exe.root_module.addIncludePath(b.path("lib"));
        exe.root_module.addCSourceFile(.{
            .file = b.path("lib/sqlite3.c"),
            .flags = &.{ "-DSQLITE_OMIT_LOAD_EXTENSION=1", "-DSQLITE_ENABLE_MATH_FUNCTIONS=1" },
        });
    } else {
        exe.root_module.linkSystemLibrary("sqlite3", .{});
    }

    // Bundle libyaml — only used for loading, so compile api.c, parser.c,
    // scanner.c, reader.c, writer.c, loader.c. Skip dumper.c, emitter.c
    // (we don't emit YAML).
    exe.root_module.addIncludePath(b.path("lib/yaml"));

    exe.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/api.c"), .flags = &.{
        "-DYAML_VERSION_MAJOR=0",
        "-DYAML_VERSION_MINOR=2",
        "-DYAML_VERSION_PATCH=5",
        "-DYAML_VERSION_STRING=\"0.2.5\"",
    } });
    exe.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/parser.c"), .flags = &.{} });
    exe.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/scanner.c"), .flags = &.{} });
    exe.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/reader.c"), .flags = &.{} });
    exe.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/writer.c"), .flags = &.{} });
    exe.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/loader.c"), .flags = &.{} });

    b.installArtifact(exe);

    // Generate man page from scdoc source if scdoc (and gzip) are available (optional dependencies)
    const man_step = b.step("man", "Generate man page with scdoc (optional)");

    // Portable alternative: use a simple shell command that checks for scdoc/gzip availability
    // The build step itself is lightweight and depends only on bash (standard on CI/Unix systems)
    const build_man = b.addSystemCommand(&.{
        "bash", "-c",
        \\if command -v scdoc >/dev/null 2>&1 && command -v gzip >/dev/null 2>&1; then
        \\  mkdir -p zig-out/share/man/man1
        \\  scdoc < docs/sql-pipe.1.scd | gzip -c > zig-out/share/man/man1/sql-pipe.1.gz
        \\  echo "✓ Generated man page: zig-out/share/man/man1/sql-pipe.1.gz"
        \\else
        \\  echo "⚠ scdoc and/or gzip not found. Install them to generate man page."
        \\  echo "  Manual source: docs/sql-pipe.1.scd"
        \\fi
    });
    man_step.dependOn(&build_man.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run integration tests");

    // HTTP input integration test (issue #171): server is a build-only fixture.
    const http_server = b.addExecutable(.{
        .name = "http-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/http_server.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });

    // ─── Fixture-based integration tests ─────────────────────────────────────
    // These tests use sample files committed in tests/fixtures/ to exercise
    // the binary end-to-end with realistic data across all supported formats.

    const fixture_test_step = b.step("fixture-test", "Run fixture-based integration tests");
    fixture_test_step.dependOn(b.getInstallStep());
    test_step.dependOn(fixture_test_step);

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/csv.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const unit_test_step = b.step("unit-test", "Run CSV unit tests");
    unit_test_step.dependOn(&run_unit_tests.step);

    // Unit tests for the XML parser (src/xml.zig)
    const xml_unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/xml.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    xml_unit_tests.root_module.addImport("c", translate_c.createModule());
    xml_unit_tests.root_module.addImport("yaml", translate_yaml.createModule());
    xml_unit_tests.root_module.addIncludePath(b.path("lib/yaml"));
    xml_unit_tests.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/api.c"), .flags = &.{
        "-DYAML_VERSION_MAJOR=0",
        "-DYAML_VERSION_MINOR=2",
        "-DYAML_VERSION_PATCH=5",
        "-DYAML_VERSION_STRING=\"0.2.5\"",
    } });
    xml_unit_tests.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/parser.c"), .flags = &.{} });
    xml_unit_tests.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/scanner.c"), .flags = &.{} });
    xml_unit_tests.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/reader.c"), .flags = &.{} });
    xml_unit_tests.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/writer.c"), .flags = &.{} });
    xml_unit_tests.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/loader.c"), .flags = &.{} });
    if (bundle_sqlite) {
        xml_unit_tests.root_module.addIncludePath(b.path("lib"));
        xml_unit_tests.root_module.addCSourceFile(.{
            .file = b.path("lib/sqlite3.c"),
            .flags = &.{ "-DSQLITE_OMIT_LOAD_EXTENSION=1", "-DSQLITE_ENABLE_MATH_FUNCTIONS=1" },
        });
    } else {
        xml_unit_tests.root_module.linkSystemLibrary("sqlite3", .{});
    }
    const run_xml_unit_tests = b.addRunArtifact(xml_unit_tests);
    test_step.dependOn(&run_xml_unit_tests.step);
    unit_test_step.dependOn(&run_xml_unit_tests.step);

    // Unit tests for the CSV loader (src/loader.zig) — isDate, isDateTime, inferTypes, normalize helpers
    const loader_unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/loader.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    loader_unit_tests.root_module.addImport("c", translate_c.createModule());
    loader_unit_tests.root_module.addImport("yaml", translate_yaml.createModule());
    loader_unit_tests.root_module.addIncludePath(b.path("lib/yaml"));
    loader_unit_tests.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/api.c"), .flags = &.{
        "-DYAML_VERSION_MAJOR=0",
        "-DYAML_VERSION_MINOR=2",
        "-DYAML_VERSION_PATCH=5",
        "-DYAML_VERSION_STRING=\"0.2.5\"",
    } });
    loader_unit_tests.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/parser.c"), .flags = &.{} });
    loader_unit_tests.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/scanner.c"), .flags = &.{} });
    loader_unit_tests.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/reader.c"), .flags = &.{} });
    loader_unit_tests.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/writer.c"), .flags = &.{} });
    loader_unit_tests.root_module.addCSourceFile(.{ .file = b.path("lib/yaml/loader.c"), .flags = &.{} });
    if (bundle_sqlite) {
        loader_unit_tests.root_module.addIncludePath(b.path("lib"));
        loader_unit_tests.root_module.addCSourceFile(.{
            .file = b.path("lib/sqlite3.c"),
            .flags = &.{ "-DSQLITE_OMIT_LOAD_EXTENSION=1", "-DSQLITE_ENABLE_MATH_FUNCTIONS=1" },
        });
    } else {
        loader_unit_tests.root_module.linkSystemLibrary("sqlite3", .{});
    }
    const run_loader_unit_tests = b.addRunArtifact(loader_unit_tests);
    unit_test_step.dependOn(&run_loader_unit_tests.step);

    // Unit tests for format detection (src/format.zig) — OutputFormat.fromExtension
    const format_unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/format.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_format_unit_tests = b.addRunArtifact(format_unit_tests);
    unit_test_step.dependOn(&run_format_unit_tests.step);
    test_step.dependOn(&run_format_unit_tests.step);

    const markdown_unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/markdown.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    markdown_unit_tests.root_module.addImport("c", translate_c.createModule());
    if (bundle_sqlite) {
        markdown_unit_tests.root_module.addCSourceFile(.{
            .file = b.path("lib/sqlite3.c"),
            .flags = &.{ "-DSQLITE_OMIT_LOAD_EXTENSION=1", "-DSQLITE_ENABLE_MATH_FUNCTIONS=1" },
        });
    } else {
        markdown_unit_tests.root_module.linkSystemLibrary("sqlite3", .{});
    }
    const run_markdown_unit_tests = b.addRunArtifact(markdown_unit_tests);
    unit_test_step.dependOn(&run_markdown_unit_tests.step);
    test_step.dependOn(&run_markdown_unit_tests.step);

    // Unit tests for the Parquet loader (src/parquet.zig) — decimalToText sign handling
    const parquet_unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/parquet.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    parquet_unit_tests.root_module.addImport("c", translate_c.createModule());
    parquet_unit_tests.root_module.addImport("zig_parquet", zig_parquet.module("parquet"));
    if (bundle_sqlite) {
        parquet_unit_tests.root_module.addIncludePath(b.path("lib"));
        parquet_unit_tests.root_module.addCSourceFile(.{
            .file = b.path("lib/sqlite3.c"),
            .flags = &.{ "-DSQLITE_OMIT_LOAD_EXTENSION=1", "-DSQLITE_ENABLE_MATH_FUNCTIONS=1" },
        });
    } else {
        parquet_unit_tests.root_module.linkSystemLibrary("sqlite3", .{});
    }
    const run_parquet_unit_tests = b.addRunArtifact(parquet_unit_tests);
    unit_test_step.dependOn(&run_parquet_unit_tests.step);

    // Grouped CLI integration tests live in tests/*.sh; keep Zig build artifacts here.
    const test_cli_scripts = b.addSystemCommand(&.{ "bash", "tests/cli.sh" });
    test_cli_scripts.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_cli_scripts.step);

    const test_input_scripts = b.addSystemCommand(&.{ "bash", "tests/input.sh" });
    test_input_scripts.addArtifactArg(http_server);
    test_input_scripts.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_input_scripts.step);

    const test_output_scripts = b.addSystemCommand(&.{ "bash", "tests/output.sh" });
    test_output_scripts.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_output_scripts.step);
    const table_writes_step = b.step("test-table-writes", "Run table write regression tests");
    const table_writes_test = b.addSystemCommand(&.{ "bash", "tests/output.sh", "--table-writes" });
    table_writes_test.step.dependOn(b.getInstallStep());
    table_writes_step.dependOn(&table_writes_test.step);

    const test_database_scripts = b.addSystemCommand(&.{ "bash", "tests/database.sh" });
    test_database_scripts.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_database_scripts.step);

    const test_repl_scripts = b.addSystemCommand(&.{ "bash", "tests/repl.sh" });
    test_repl_scripts.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_scripts.step);

    const fixture_scripts = b.addSystemCommand(&.{ "bash", "tests/fixtures.sh" });
    fixture_scripts.step.dependOn(b.getInstallStep());
    fixture_test_step.dependOn(&fixture_scripts.step);
}
