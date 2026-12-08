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

    // Integration test 1: type inference — numeric comparisons work without CAST
    const test_infer = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name,age\nAlice,30\nBob,25\nCarol,35' | ./zig-out/bin/sql-pipe 'SELECT name FROM t WHERE age > 27' | diff - <(printf 'Alice\nCarol\n')
    });
    test_infer.step.dependOn(b.getInstallStep());

    // Integration test 2: --no-type-inference preserves legacy TEXT behavior
    // With TEXT comparison: "9" > "2" is true, but "10" > "2" is false (string: "1" < "2")
    // So only Alice is returned, proving string comparison is used
    const test_no_infer = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name,val\nAlice,9\nBob,10\n' | ./zig-out/bin/sql-pipe --no-type-inference 'SELECT name FROM t WHERE val > 2 ORDER BY name' | diff - <(printf 'Alice\n')
    });
    test_no_infer.step.dependOn(b.getInstallStep());

    // Integration test 3: max/min on REAL columns return numeric results
    const test_real = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'item,price\nA,9.99\nB,3.00\nC,12.50\n' | ./zig-out/bin/sql-pipe 'SELECT max(price), min(price) FROM t' | diff - <(printf '12.5,3.0\n')
    });
    test_real.step.dependOn(b.getInstallStep());

    const test_step = b.step("test", "Run integration tests");
    test_step.dependOn(&test_infer.step);
    test_step.dependOn(&test_no_infer.step);
    test_step.dependOn(&test_real.step);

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
    const test_http_input = b.addSystemCommand(&.{
        "bash", "-c",
        \\set -euo pipefail
        \\server="$0"
        \\port_file=$(mktemp)
        \\err_file=$(mktemp)
        \\rm -f "$port_file"
        \\"$server" "$port_file" & server_pid=$!
        \\cleanup() { kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; rm -f "$port_file" "$err_file"; }
        \\trap cleanup EXIT
        \\for _ in $(seq 1 100); do [ -s "$port_file" ] && break; sleep 0.05; done
        \\[ -s "$port_file" ]
        \\base="http://127.0.0.1:$(cat "$port_file")"
        \\bin=./zig-out/bin/sql-pipe
        \\[ "$("$bin" --url "$base/csv" 'SELECT name FROM url0')" = Ada ]
        \\[ "$("$bin" --url "$base/json" -I json 'SELECT name FROM url0')" = Ada ]
        \\[ "$("$bin" --url "$base/fallback.csv" 'SELECT name FROM url0')" = Ada ]
        \\[ "$("$bin" --url "$base/override" -I json 'SELECT name FROM url0')" = Ada ]
        \\[ "$("$bin" --url "$base/headers" --http-header 'X-Test: one' --http-header 'X-Other: two' 'SELECT name FROM url0')" = Ada ]
        \\[ "$("$bin" --url "$base/redirect" 'SELECT name FROM url0')" = Ada ]
        \\! "$bin" --url "$base/redirect-with-header" --http-header 'X-Test: one' 'SELECT 1' >/dev/null 2>"$err_file"
        \\grep -q 'failed to fetch URL' "$err_file"
        \\[ "$("$bin" --url "$base/hits" 'SELECT hits FROM url0')" = 0 ]
        \\[ "$("$bin" --url "$base/redirect-chain/5" 'SELECT name FROM url0')" = Ada ]
        \\! "$bin" --url "$base/redirect-chain/6" 'SELECT 1' >/dev/null 2>"$err_file"
        \\grep -q 'failed to fetch URL' "$err_file"
        \\! "$bin" --url "$base/missing" 'SELECT 1' >/dev/null 2>"$err_file"
        \\grep -q "failed to fetch URL: $base/missing (HTTP 404)" "$err_file"
        \\[ "$("$bin" --url "$base/empty" 'SELECT count(*) FROM url0')" = 0 ]
        \\! "$bin" --url "$base/large" --max-body-size 8 'SELECT 1' >/dev/null 2>"$err_file"
        \\grep -q 'failed to fetch URL' "$err_file"
        \\join_query='SELECT url0.name, customers.name FROM url0 JOIN customers ON url0.id = customers.id'
        \\printf 'id,name\n99,Wrong\n' | "$bin" --url "$base/csv" tests/fixtures/customers.csv "$join_query" | diff - <(printf 'Ada,Alice\n')
    });
    test_http_input.addArtifactArg(http_server);
    test_http_input.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_http_input.step);

    // Integration test 3b: per-URL --input-format and --http-header
    const test_per_url_flags = b.addSystemCommand(&.{
        "bash", "-c",
        \\set -euo pipefail
        \\server="$0"
        \\port_file=$(mktemp)
        \\rm -f "$port_file"
        \\"$server" "$port_file" & server_pid=$!
        \\cleanup() { kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; rm -f "$port_file"; }
        \\trap cleanup EXIT
        \\for _ in $(seq 1 100); do [ -s "$port_file" ] && break; sleep 0.05; done
        \\[ -s "$port_file" ]
        \\base="http://127.0.0.1:$(cat "$port_file")"
        \\bin=./zig-out/bin/sql-pipe
        \\# Per-URL format: URL1 gets json (auto-detect), URL2 gets csv
        \\[ "$("$bin" --url "$base/json" --input-format json --url "$base/csv" 'SELECT url0.name FROM url0')" = Ada ]
        \\# Per-URL headers: headers apply to preceding URL only
        \\[ "$("$bin" --url "$base/csv" --http-header "X-Test: one" 'SELECT name FROM url0')" = Ada ]
        \\echo "per-url-flags: OK"
    });
    test_per_url_flags.addArtifactArg(http_server);
    test_per_url_flags.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_per_url_flags.step);

    // Integration test 4: --help flag prints usage to stderr and exits 0
    const test_help = b.addSystemCommand(&.{
        "bash", "-c",
        \\./zig-out/bin/sql-pipe --help 2>&1 >/dev/null | grep -q 'Usage: sql-pipe'
    });
    test_help.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_help.step);

    // Integration test 5: --version flag prints version to stderr and exits 0
    const test_version = b.addSystemCommand(&.{
        "bash", "-c",
        \\./zig-out/bin/sql-pipe --version 2>&1 >/dev/null | grep -q 'sql-pipe'
    });
    test_version.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_version.step);

    // Integration test 6: missing query exits with code 1
    const test_missing_query = b.addSystemCommand(&.{
        "bash", "-c",
        \\./zig-out/bin/sql-pipe 2>/dev/null; test $? -eq 1
    });
    test_missing_query.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_missing_query.step);

    // Integration test 7: SQL error exits with code 3 and prefixes with "error:"
    const test_sql_error = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a\n1\n' | ./zig-out/bin/sql-pipe 'SELECT * FROM nonexistent' 2>&1 >/dev/null; echo "EXIT:$?"); echo "$msg" | grep -q '^error:' && echo "$msg" | grep -q 'EXIT:3'
    });
    test_sql_error.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sql_error.step);

    // Integration test 8: --delimiter "|" reads pipe-separated input; output is always CSV
    const test_delimiter_pipe = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name|age\nAlice|30\nBob|25\n' | ./zig-out/bin/sql-pipe --delimiter '|' 'SELECT name, age FROM t ORDER BY age' | diff - <(printf 'Bob,25\nAlice,30\n')
    });
    test_delimiter_pipe.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_delimiter_pipe.step);

    // Integration test 9: --delimiter "\t" reads tab-separated input
    const test_delimiter_tab = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name\tage\nAlice\t30\nBob\t25\n' | ./zig-out/bin/sql-pipe --delimiter '\t' 'SELECT name, age FROM t ORDER BY age' | diff - <(printf 'Bob,25\nAlice,30\n')
    });
    test_delimiter_tab.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_delimiter_tab.step);

    // Integration test 10: --tsv is an alias for --delimiter "\t"
    const test_tsv = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name\tage\nAlice\t30\nBob\t25\n' | ./zig-out/bin/sql-pipe --tsv 'SELECT name, age FROM t ORDER BY age' | diff - <(printf 'Bob,25\nAlice,30\n')
    });
    test_tsv.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_tsv.step);

    // Integration test 11: --header includes column names as the first output row
    const test_header = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --header 'SELECT name, age FROM t ORDER BY age' | diff - <(printf 'name,age\nBob,25\nAlice,30\n')
    });
    test_header.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_header.step);

    // Integration test 12: --header combined with --delimiter (pipe-separated input, CSV output with header)
    const test_header_delimiter = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name|age\nAlice|30\nBob|25\n' | ./zig-out/bin/sql-pipe --header --delimiter '|' 'SELECT name, age FROM t ORDER BY age' | diff - <(printf 'name,age\nBob,25\nAlice,30\n')
    });
    test_header_delimiter.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_header_delimiter.step);

    // Integration test 13: default behavior (no flags) produces CSV without header
    const test_default_no_header = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe 'SELECT name, age FROM t ORDER BY name' | diff - <(printf 'Alice,30\nBob,25\n')
    });
    test_default_no_header.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_default_no_header.step);

    // Integration test 14: --json emits a JSON array of objects
    const test_json = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --json 'SELECT name, age FROM t ORDER BY age' | diff - <(printf '[{"name":"Bob","age":25},{"name":"Alice","age":30}]\n')
    });
    test_json.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_json.step);

    // Integration test 15: --json NULL values are rendered as JSON null
    const test_json_null = b.addSystemCommand(&.{
        "bash", "-c",
        \\exp='[{"name":"Alice","score":null},{"name":"Bob","score":9.5}]'
        \\printf 'name,score\nAlice,\nBob,9.5\n' | ./zig-out/bin/sql-pipe --json 'SELECT name, score FROM t ORDER BY name' | diff - <(printf '%s\n' "$exp")
    });
    test_json_null.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_json_null.step);

    // Integration test 16: --json empty result set produces []
    const test_json_empty = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name,age\n' | ./zig-out/bin/sql-pipe --json 'SELECT * FROM t' | diff - <(printf '[]\n')
    });
    test_json_empty.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_json_empty.step);

    // Integration test 17: --json is mutually exclusive with --header (exits 1)
    const test_json_incompatible = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --json --header 'SELECT * FROM t'; test $? -eq 1
    });
    test_json_incompatible.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_json_incompatible.step);

    // Integration test 17b: --json is compatible with --delimiter (delimiter affects input only)
    const test_json_with_delimiter = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name;age\nAlice;30\nBob;25\n' | ./zig-out/bin/sql-pipe --json -d ';' 'SELECT name, age FROM t ORDER BY age' | diff - <(printf '[{"name":"Bob","age":25},{"name":"Alice","age":30}]\n')
    });
    test_json_with_delimiter.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_json_with_delimiter.step);

    // Integration test 18: duplicate column names emit warning to stderr
    const test_dup_col_warning = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'id,value,value\n1,a,b\n' | ./zig-out/bin/sql-pipe 'SELECT value_2 FROM t' 2>&1 >/dev/null | grep -q 'warning: duplicate column "value" renamed to "value_2"'
    });
    test_dup_col_warning.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_dup_col_warning.step);

    // Integration test 19: duplicate column warning does not corrupt stdout
    const test_dup_col_stdout = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'id,value,value\n1,a,b\n' | ./zig-out/bin/sql-pipe 'SELECT value_2 FROM t' 2>/dev/null | diff - <(printf 'b\n')
    });
    test_dup_col_stdout.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_dup_col_stdout.step);

    // Integration test 19b: generated rename colliding with an explicit name stays unique (Issue #233)
    const test_dup_col_collision = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'a,a,a_2\n1,2,3\n' | ./zig-out/bin/sql-pipe --columns 2>/dev/null | diff - <(printf 'a\na_2\na_2_2\n')
    });
    test_dup_col_collision.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_dup_col_collision.step);

    // Integration test 20: --max-rows under limit succeeds
    const test_max_rows_under = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --max-rows 5 'SELECT name FROM t ORDER BY name' | diff - <(printf 'Alice\nBob\n')
    });
    test_max_rows_under.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_max_rows_under.step);

    // Integration test 21: --max-rows limit hit exits 1 with error message
    const test_max_rows_hit = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'name,age\nAlice,30\nBob,25\nCarol,35\n' | ./zig-out/bin/sql-pipe --max-rows 1 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: input exceeds --max-rows limit (1 rows)' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_max_rows_hit.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_max_rows_hit.step);

    // Integration test 22: --max-rows 0 exits 1 with error message
    const test_max_rows_zero = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --max-rows 0 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: --max-rows must be a positive integer' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_max_rows_zero.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_max_rows_zero.step);

    // Integration test 23: --max-rows=5 (equals form) succeeds
    const test_max_rows_equals = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --max-rows=5 'SELECT name FROM t ORDER BY name' | diff - <(printf 'Alice\nBob\n')
    });
    test_max_rows_equals.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_max_rows_equals.step);

    // Integration test 24: --max-rows with non-numeric value exits 1
    const test_max_rows_nan = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --max-rows abc 'SELECT * FROM t' 2>&1 >/dev/null; test $? -eq 1
    });
    test_max_rows_nan.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_max_rows_nan.step);

    // Integration test 25: --no-type-inference --max-rows 1 hits limit and exits 1
    const test_max_rows_streaming = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --no-type-inference --max-rows 1 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?") && echo "$msg" | grep -q 'EXIT:1'
    });
    test_max_rows_streaming.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_max_rows_streaming.step);

    // Integration test 26: SQL error on unknown column prints column list to stderr
    const test_sql_error_col_list = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'id,amount,region\n1,100,east\n' | ./zig-out/bin/sql-pipe 'SELECT revenue FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'no such column: revenue' \
        \\  && echo "$msg" | grep -q 'table "t" has columns: id, amount, region' \
        \\  && echo "$msg" | grep -q 'EXIT:3'
    });
    test_sql_error_col_list.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sql_error_col_list.step);

    // Integration test 27: SQL error on near-miss column name prints "did you mean" hint
    const test_sql_error_hint = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'id,amount,region\n1,100,east\n' | ./zig-out/bin/sql-pipe 'SELECT amout FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'hint: did you mean "amount"' && echo "$msg" | grep -q 'EXIT:3'
    });
    test_sql_error_hint.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sql_error_hint.step);

    // Integration test 28: CSV parse error includes 1-based row number in message
    const test_csv_row_number = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'name,age\n"unterminated' | ./zig-out/bin/sql-pipe 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'row 2: unterminated quoted field' && echo "$msg" | grep -q 'EXIT:2'
    });
    test_csv_row_number.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_csv_row_number.step);

    // Integration test 29: --verbose prints "Loaded <n> rows" to stderr
    const test_verbose_count = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name,age\nAlice,30\nBob,25\nCarol,35\n' | ./zig-out/bin/sql-pipe --verbose 'SELECT COUNT(*) FROM t' 2>&1 >/dev/null | grep -q 'Loaded 3 rows'
    });
    test_verbose_count.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_verbose_count.step);

    // Integration test 30: --verbose formats thousands separator (e.g. 1,000 not 1000)
    const test_verbose_thousands = b.addSystemCommand(&.{
        "bash", "-c",
        \\{ printf 'n\n'; seq 1 1000; } | ./zig-out/bin/sql-pipe --verbose 'SELECT COUNT(*) FROM t' 2>&1 >/dev/null | grep -q 'Loaded 1,000 rows'
    });
    test_verbose_thousands.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_verbose_thousands.step);

    // Integration test 31: without --verbose, row count is NOT printed to stderr (non-TTY)
    // Note: `2>&1 >/dev/null` redirects stderr to the subshell's stdout (captured in $out),
    //       then redirects stdout to /dev/null. The TTY check suppresses the count in this
    //       non-interactive context, so $out should be empty.
    const test_no_verbose_silent = b.addSystemCommand(&.{
        "bash", "-c",
        \\out=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe 'SELECT * FROM t' 2>&1 >/dev/null)
        \\test -z "$out"
    });
    test_no_verbose_silent.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_no_verbose_silent.step);

    // Integration test 32: -v is an alias for --verbose
    const test_verbose_short = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -v 'SELECT * FROM t' 2>&1 >/dev/null | grep -q 'Loaded 1 rows'
    });
    test_verbose_short.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_verbose_short.step);

    // Integration test 33: --columns prints column names one per line and exits 0
    const test_columns_basic = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'id,region,amount\n1,east,100\n' | ./zig-out/bin/sql-pipe --columns | diff - <(printf 'id\nregion\namount\n')
    });
    test_columns_basic.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_columns_basic.step);

    // Integration test 34: --columns --verbose prints "name TYPE" lines
    const test_columns_verbose = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'id,name,amount\n1,Alice,3.14\n2,Bob,2.72\n' | ./zig-out/bin/sql-pipe --columns --verbose | diff - <(printf 'id INTEGER\nname TEXT\namount REAL\n')
    });
    test_columns_verbose.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_columns_verbose.step);

    // Integration test 35: --columns works with --delimiter
    const test_columns_delimiter = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'a|b|c\n1|2|3\n' | ./zig-out/bin/sql-pipe --columns -d '|' | diff - <(printf 'a\nb\nc\n')
    });
    test_columns_delimiter.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_columns_delimiter.step);

    // Integration test 36: --columns works with --tsv
    const test_columns_tsv = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'col1\tcol2\tcol3\n' | ./zig-out/bin/sql-pipe --columns --tsv | diff - <(printf 'col1\ncol2\ncol3\n')
    });
    test_columns_tsv.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_columns_tsv.step);

    // Integration test 37: --columns with a non-file positional arg exits 2 with error
    const test_columns_with_query = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --columns 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: cannot open file' && echo "$msg" | grep -q 'EXIT:2'
    });
    test_columns_with_query.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_columns_with_query.step);

    // Integration test 38: --columns --verbose with malformed CSV exits 2
    const test_columns_verbose_bad_csv = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n"unterminated' | ./zig-out/bin/sql-pipe --columns --verbose 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'row 2: unterminated quoted field' && echo "$msg" | grep -q 'EXIT:2'
    });
    test_columns_verbose_bad_csv.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_columns_verbose_bad_csv.step);

    // Integration test 39: --columns --verbose with header-only (no data rows) → all TEXT
    const test_columns_verbose_no_data = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'id,name\n' | ./zig-out/bin/sql-pipe --columns --verbose | diff - <(printf 'id TEXT\nname TEXT\n')
    });
    test_columns_verbose_no_data.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_columns_verbose_no_data.step);

    // Integration test 40: --columns with empty stdin exits 2
    const test_columns_empty_stdin = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf '' | ./zig-out/bin/sql-pipe --columns 2>/dev/null; test $? -eq 2
    });
    test_columns_empty_stdin.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_columns_empty_stdin.step);

    // Integration test 41: -v is a valid alias for --verbose with --columns
    const test_columns_short_verbose = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'id,name\n1,Alice\n' | ./zig-out/bin/sql-pipe --columns -v | diff - <(printf 'id INTEGER\nname TEXT\n')
    });
    test_columns_short_verbose.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_columns_short_verbose.step);

    // Integration test 42: --output writes results to a file
    const test_output_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=$(mktemp); printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --output "$tmp" 'SELECT name FROM t ORDER BY age'; diff "$tmp" <(printf 'Bob\nAlice\n'); rm -f "$tmp"
    });
    test_output_file.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_output_file.step);

    // Integration test 43: --output works with --json
    const test_output_json = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=$(mktemp); printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --json --output "$tmp" 'SELECT * FROM t'; grep -q '"name":"Alice"' "$tmp"; rm -f "$tmp"
    });
    test_output_json.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_output_json.step);

    // Integration test 44: --output with missing parent directory exits 1 with error message
    const test_output_bad_path = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a\n1\n' | ./zig-out/bin/sql-pipe --output '/nonexistent/dir/file.csv' 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q "^error:" && echo "$msg" | grep -q 'EXIT:1'
    });
    test_output_bad_path.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_output_bad_path.step);

    // Integration test 45: --output works with --header
    const test_output_header = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=$(mktemp); printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --header --output "$tmp" 'SELECT name FROM t'; diff "$tmp" <(printf 'name\nAlice\n'); rm -f "$tmp"
    });
    test_output_header.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_output_header.step);

    // Integration test 46: --output cannot be combined with --columns (exits 1 with error)
    const test_output_with_columns = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --columns --output /tmp/out.csv 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: --inspect cannot be combined with --output' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_output_with_columns.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_output_with_columns.step);

    // Integration test 47: --output on SQL error flushes partial output before exit
    const test_output_sql_error_flush = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=$(mktemp)
        \\printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --header --output "$tmp" 'SELECT * FROM nonexistent_table' 2>/dev/null; test $? -eq 3
        \\rm -f "$tmp"
    });
    test_output_sql_error_flush.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_output_sql_error_flush.step);
    test_output_bad_path.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_output_bad_path.step);

    // Integration test: --output infers the output format from the file extension
    const test_output_ext_infer = b.addSystemCommand(&.{
        "bash", "-c",
        \\d=$(mktemp -d) && trap 'rm -rf "$d"' EXIT
        \\printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --output "$d/r.json" 'SELECT * FROM t' && diff "$d/r.json" <(printf '[{"name":"Alice","age":30}]\n') &&
        \\printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -O tsv --output "$d/t.json" 'SELECT * FROM t' && diff "$d/t.json" <(printf 'Alice\t30\n') &&
        \\printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --output "$d/o.json" --output-format=tsv 'SELECT * FROM t' && diff "$d/o.json" <(printf 'Alice\t30\n') &&
        \\printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --output "$d/r.txt" 'SELECT * FROM t' && diff "$d/r.txt" <(printf 'Alice,30\n')
    });
    test_output_ext_infer.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_output_ext_infer.step);

    const test_markdown_writes = b.addSystemCommand(&.{
        "bash", "-ec",
        \\d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
        \\sql() { ./zig-out/bin/sql-pipe --no-stdin --save "$d/q.db" "$@"; }
        \\sql --output "$d/x.md" 'CREATE TABLE q(x INTEGER)'
        \\test ! -s "$d/x.md"
        \\test "$(sql "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='q'")" = 1
        \\sql --output "$d/x.md" 'INSERT INTO q VALUES (7) RETURNING x'
        \\diff "$d/x.md" <(printf '| x |\n| - |\n| 7 |\n')
        \\test "$(sql 'SELECT count(*) FROM q')" = 1
    });
    test_markdown_writes.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_markdown_writes.step);

    // ─── JSON / NDJSON input/output integration tests ────────────────────────

    // Integration test 48: JSON array input → CSV output
    const test_json_input_csv_out = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '[{"name":"Alice","age":30},{"name":"Bob","age":25}]' \
        \\    | ./zig-out/bin/sql-pipe --input-format json 'SELECT name,age FROM t ORDER BY age')
        \\expected=$(printf 'Bob,25\nAlice,30')
        \\[ "$result" = "$expected" ]
    });
    test_json_input_csv_out.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_json_input_csv_out.step);

    // Integration test 49: CSV input → JSON output (--json alias)
    const test_csv_to_json = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25\n' \
        \\    | ./zig-out/bin/sql-pipe --json 'SELECT name,age FROM t ORDER BY age')
        \\expected=$(printf '[{"name":"Bob","age":25},{"name":"Alice","age":30}]\n')
        \\[ "$result" = "$expected" ]
    });
    test_csv_to_json.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_csv_to_json.step);

    // Integration test 50: CSV input → JSON output (--output-format json)
    const test_output_format_json = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\n' \
        \\    | ./zig-out/bin/sql-pipe --output-format json 'SELECT * FROM t')
        \\expected=$(printf '[{"name":"Alice","age":30}]\n')
        \\[ "$result" = "$expected" ]
    });
    test_output_format_json.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_output_format_json.step);

    // Integration test 51: CSV input → NDJSON output
    const test_csv_to_ndjson = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25\n' \
        \\    | ./zig-out/bin/sql-pipe --output-format ndjson 'SELECT name,age FROM t ORDER BY age')
        \\expected=$(printf '{"name":"Bob","age":25}\n{"name":"Alice","age":30}\n')
        \\[ "$result" = "$expected" ]
    });
    test_csv_to_ndjson.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_csv_to_ndjson.step);

    // Integration test 52: NDJSON input → CSV output
    const test_ndjson_input_csv_out = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '{"name":"Alice","age":30}\n{"name":"Bob","age":25}\n' \
        \\    | ./zig-out/bin/sql-pipe --input-format ndjson 'SELECT name,age FROM t ORDER BY age')
        \\expected=$(printf 'Bob,25\nAlice,30')
        \\[ "$result" = "$expected" ]
    });
    test_ndjson_input_csv_out.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_ndjson_input_csv_out.step);

    // Integration test 53: NDJSON input → NDJSON output (-I / -O short flags)
    const test_ndjson_roundtrip = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '{"name":"Alice","age":30}\n{"name":"Bob","age":25}\n' \
        \\    | ./zig-out/bin/sql-pipe -I ndjson -O ndjson 'SELECT name FROM t WHERE age > 26')
        \\expected=$(printf '{"name":"Alice"}\n')
        \\[ "$result" = "$expected" ]
    });
    test_ndjson_roundtrip.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_ndjson_roundtrip.step);

    // Integration test 54: JSON input with null value
    const test_json_null_value = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '[{"name":"Alice","age":null}]' \
        \\    | ./zig-out/bin/sql-pipe -I json -O json 'SELECT name, age FROM t')
        \\expected=$(printf '[{"name":"Alice","age":null}]\n')
        \\[ "$result" = "$expected" ]
    });
    test_json_null_value.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_json_null_value.step);

    // Integration test 55: JSON input with boolean value (stored as 1/0)
    const test_json_bool_value = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '[{"active":true},{"active":false}]' \
        \\    | ./zig-out/bin/sql-pipe -I json 'SELECT active FROM t ORDER BY active')
        \\expected=$(printf '0\n1')
        \\[ "$result" = "$expected" ]
    });
    test_json_bool_value.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_json_bool_value.step);

    // Integration test 56: empty JSON array → no such table error (table not created)
    const test_json_empty_array = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf '[]' | ./zig-out/bin/sql-pipe -I json 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'no such table' && echo "$msg" | grep -q 'EXIT:3'
    });
    test_json_empty_array.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_json_empty_array.step);

    // Integration test 57: unknown input format → error exit 1
    const test_bad_input_format = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf '' | ./zig-out/bin/sql-pipe --input-format protobuf 'SELECT 1' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'unknown input format' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_bad_input_format.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_bad_input_format.step);

    // Integration test 58: unknown output format → error exit 1
    const test_bad_output_format = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a\n1\n' | ./zig-out/bin/sql-pipe --output-format parquet 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'unknown output format' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_bad_output_format.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_bad_output_format.step);

    // Integration test 59: --header with --output-format json → IncompatibleFlags error exit 1
    const test_header_with_json_format = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a\n1\n' | ./zig-out/bin/sql-pipe --header --output-format json 'SELECT * FROM t' 2>&1; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error:' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_header_with_json_format.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_header_with_json_format.step);

    // Integration test 60: --columns with JSON input
    const test_columns_json_input = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '[{"name":"Alice","age":30}]' \
        \\    | ./zig-out/bin/sql-pipe --input-format json --columns)
        \\expected=$(printf 'name\nage')
        \\[ "$result" = "$expected" ]
    });
    test_columns_json_input.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_columns_json_input.step);

    // Integration test 61: --columns with NDJSON input
    const test_columns_ndjson_input = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '{"name":"Alice","age":30}\n' \
        \\    | ./zig-out/bin/sql-pipe -I ndjson --columns)
        \\expected=$(printf 'name\nage')
        \\[ "$result" = "$expected" ]
    });
    test_columns_ndjson_input.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_columns_ndjson_input.step);

    // ─── TSV input/output integration tests ─────────────────────────────────

    // Integration test 62: --input-format tsv reads tab-separated input correctly
    const test_tsv_input_format = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name\tage\nAlice\t30\nBob\t25\n' \
        \\    | ./zig-out/bin/sql-pipe --input-format tsv 'SELECT name,age FROM t ORDER BY age')
        \\expected=$(printf 'Bob,25\nAlice,30')
        \\[ "$result" = "$expected" ]
    });
    test_tsv_input_format.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_tsv_input_format.step);

    // Integration test 63: -I tsv short flag is equivalent to --input-format tsv
    const test_tsv_input_short = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name\tage\nAlice\t30\nBob\t25\n' \
        \\    | ./zig-out/bin/sql-pipe -I tsv 'SELECT name FROM t ORDER BY name')
        \\expected=$(printf 'Alice\nBob')
        \\[ "$result" = "$expected" ]
    });
    test_tsv_input_short.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_tsv_input_short.step);

    // Integration test 64: --output-format tsv produces tab-separated output
    const test_tsv_output_format = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25\n' \
        \\    | ./zig-out/bin/sql-pipe --output-format tsv 'SELECT name,age FROM t ORDER BY age')
        \\expected=$(printf 'Bob\t25\nAlice\t30')
        \\[ "$result" = "$expected" ]
    });
    test_tsv_output_format.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_tsv_output_format.step);

    // Integration test 65: -O tsv short flag is equivalent to --output-format tsv
    const test_tsv_output_short = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\n' \
        \\    | ./zig-out/bin/sql-pipe -O tsv 'SELECT name,age FROM t')
        \\expected=$(printf 'Alice\t30')
        \\[ "$result" = "$expected" ]
    });
    test_tsv_output_short.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_tsv_output_short.step);

    // Integration test 66: TSV roundtrip (-I tsv -O tsv)
    const test_tsv_roundtrip = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name\tage\nAlice\t30\nBob\t25\n' \
        \\    | ./zig-out/bin/sql-pipe -I tsv -O tsv 'SELECT name,age FROM t ORDER BY name')
        \\expected=$(printf 'Alice\t30\nBob\t25')
        \\[ "$result" = "$expected" ]
    });
    test_tsv_roundtrip.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_tsv_roundtrip.step);

    // Integration test 67: CSV input, TSV output (cross-format)
    const test_csv_to_tsv = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25\n' \
        \\    | ./zig-out/bin/sql-pipe -O tsv 'SELECT name,age FROM t ORDER BY name')
        \\expected=$(printf 'Alice\t30\nBob\t25')
        \\[ "$result" = "$expected" ]
    });
    test_csv_to_tsv.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_csv_to_tsv.step);

    // Integration test 68: --header works with --output-format tsv
    const test_header_tsv_output = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25\n' \
        \\    | ./zig-out/bin/sql-pipe --header -O tsv 'SELECT name,age FROM t ORDER BY age')
        \\expected=$(printf 'name\tage\nBob\t25\nAlice\t30')
        \\[ "$result" = "$expected" ]
    });
    test_header_tsv_output.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_header_tsv_output.step);

    // Integration test 69: --columns with --input-format tsv
    const test_columns_tsv_input_format = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'col1\tcol2\tcol3\n' \
        \\    | ./zig-out/bin/sql-pipe --columns --input-format tsv)
        \\expected=$(printf 'col1\ncol2\ncol3')
        \\[ "$result" = "$expected" ]
    });
    test_columns_tsv_input_format.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_columns_tsv_input_format.step);

    // Integration test 70: TSV input with a quoted field containing a tab
    // The tab inside a quoted field is unescaped during TSV parsing;
    // the resulting value (hello<tab>world) is written verbatim in CSV output
    // because comma is the output delimiter, not tab.
    const test_tsv_quoted_tab = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name\tnotes\nAlice\t"hello\tworld"\n' \
        \\    | ./zig-out/bin/sql-pipe -I tsv 'SELECT name, notes FROM t')
        \\expected=$(printf 'Alice,hello\tworld')
        \\[ "$result" = "$expected" ]
    });
    test_tsv_quoted_tab.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_tsv_quoted_tab.step);

    // Integration test 71: --silent suppresses row count output to stderr
    const test_silent = b.addSystemCommand(&.{
        "bash", "-c",
        \\out=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --silent 'SELECT name FROM t' 2>&1 >/dev/null)
        \\test -z "$out"
    });
    test_silent.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_silent.step);

    // Integration test 72: -s is an alias for --silent
    const test_silent_short = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -s 'SELECT name FROM t')
        \\expected=$(printf 'Alice\n')
        \\[ "$result" = "$expected" ]
    });
    test_silent_short.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_silent_short.step);

    // Integration test 73: --silent combined with --verbose exits 1 with error
    const test_silent_verbose_conflict = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a\n1\n' | ./zig-out/bin/sql-pipe --silent --verbose 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: --silent cannot be combined with --verbose' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_silent_verbose_conflict.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_silent_verbose_conflict.step);

    // Integration test 74: --silent combined with -v exits 1 with error
    const test_silent_v_conflict = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a\n1\n' | ./zig-out/bin/sql-pipe --silent -v 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: --silent cannot be combined with --verbose' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_silent_v_conflict.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_silent_v_conflict.step);

    // Integration test 75: --validate on valid CSV prints OK summary and exits 0
    const test_validate_ok = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,name,amount\n1,Alice,3.14\n2,Bob,2.72\n' | ./zig-out/bin/sql-pipe --validate)
        \\expected='OK: 2 rows, 3 columns (id INTEGER, name TEXT, amount REAL)'
        \\[ "$result" = "$expected" ]
    });
    test_validate_ok.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_validate_ok.step);

    // Integration test 76: --validate on malformed CSV exits 2
    const test_validate_error = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'id,name\n"unterminated' | ./zig-out/bin/sql-pipe --validate 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'row 2: unterminated quoted field' && echo "$msg" | grep -q 'EXIT:2'
    });
    test_validate_error.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_validate_error.step);

    // Integration test 77: --validate with custom delimiter
    const test_validate_delimiter = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id|name|amount\n1|Alice|3.14\n' | ./zig-out/bin/sql-pipe --validate --delimiter '|')
        \\expected='OK: 1 rows, 3 columns (id INTEGER, name TEXT, amount REAL)'
        \\[ "$result" = "$expected" ]
    });
    test_validate_delimiter.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_validate_delimiter.step);

    // Integration test 78: --validate with a non-file positional arg exits 2
    const test_validate_with_query = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --validate 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: cannot open file' && echo "$msg" | grep -q 'EXIT:2'
    });
    test_validate_with_query.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_validate_with_query.step);

    // Integration test 79: --validate on valid JSON array
    const test_validate_json = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '[{"id":1,"name":"Alice"},{"id":2,"name":"Bob"}]' \
        \\  | ./zig-out/bin/sql-pipe --validate -I json)
        \\expected='OK: 2 rows, 2 columns (id TEXT, name TEXT)'
        \\[ "$result" = "$expected" ]
    });
    test_validate_json.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_validate_json.step);

    // Integration test 80: --validate on valid NDJSON
    const test_validate_ndjson = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '{"id":1,"name":"Alice"}\n{"id":2,"name":"Bob"}\n' \
        \\  | ./zig-out/bin/sql-pipe --validate -I ndjson)
        \\expected='OK: 2 rows, 2 columns (id TEXT, name TEXT)'
        \\[ "$result" = "$expected" ]
    });
    test_validate_ndjson.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_validate_ndjson.step);

    // Integration test 81: --validate on invalid JSON exits 2
    const test_validate_json_error = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf '[{"id":1, broken}]' | ./zig-out/bin/sql-pipe --validate -I json 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'EXIT:2'
    });
    test_validate_json_error.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_validate_json_error.step);

    // Integration test 82: --validate --output exits 1 with error
    const test_validate_output_conflict = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --validate --output /tmp/x 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: --inspect cannot be combined with --output' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_validate_output_conflict.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_validate_output_conflict.step);

    // ponytail: --validate --columns both map to --inspect, last wins, no error
    
    // Integration test 84: --validate on invalid NDJSON exits 2
    const test_validate_ndjson_error = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf '{"id":1}\n{broken}\n' | ./zig-out/bin/sql-pipe --validate -I ndjson 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'EXIT:2'
    });
    test_validate_ndjson_error.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_validate_ndjson_error.step);

    // ─── --sample integration tests ─────────────────────────────────────────

    // Integration test 85: --sample 3 outputs header + exactly 3 data rows to stdout
    const test_sample_row_count = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,region,amount\n1,east,100\n2,west,200\n3,north,300\n4,south,400\n' \
        \\    | ./zig-out/bin/sql-pipe --sample 3 2>/dev/null)
        \\expected=$(printf 'id,region,amount\n1,east,100\n2,west,200\n3,north,300')
        \\[ "$result" = "$expected" ]
    });
    test_sample_row_count.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sample_row_count.step);

    // Integration test 86: schema block goes to stderr, not stdout
    const test_sample_stdout_no_schema = b.addSystemCommand(&.{
        "bash", "-c",
        \\stdout=$(printf 'id,name\n1,Alice\n2,Bob\n' | ./zig-out/bin/sql-pipe --sample 1 2>/dev/null)
        \\echo "$stdout" | grep -qv '^#'
        \\echo "$stdout" | grep -q 'id,name'
    });
    test_sample_stdout_no_schema.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sample_stdout_no_schema.step);

    // Integration test 87: schema block appears on stderr with correct header
    const test_sample_stderr_schema = b.addSystemCommand(&.{
        "bash", "-c",
        \\stderr=$(printf 'id,amount,name\n1,3.14,Alice\n' | ./zig-out/bin/sql-pipe --sample 1 2>&1 >/dev/null)
        \\echo "$stderr" | grep -q '^# Schema (3 columns):' \
        \\    && echo "$stderr" | grep -q 'id.*INTEGER' \
        \\    && echo "$stderr" | grep -q 'amount.*REAL' \
        \\    && echo "$stderr" | grep -q 'name.*TEXT'
    });
    test_sample_stderr_schema.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sample_stderr_schema.step);

    // Integration test 88: --sample=n (equals syntax) works
    const test_sample_equals_syntax = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'a,b\n1,2\n3,4\n5,6\n' | ./zig-out/bin/sql-pipe --sample=2 2>/dev/null)
        \\expected=$(printf 'a,b\n1,2\n3,4')
        \\[ "$result" = "$expected" ]
    });
    test_sample_equals_syntax.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sample_equals_syntax.step);

    // Integration test 89: --sample 0 exits 1 with error message
    const test_sample_zero = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --sample 0 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error:' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_sample_zero.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sample_zero.step);

    // Integration test 90: --sample with a non-file positional arg exits 2
    const test_sample_with_query = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --sample 5 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: cannot open file' && echo "$msg" | grep -q 'EXIT:2'
    });
    test_sample_with_query.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sample_with_query.step);

    // Integration test 91: --sample combined with --output exits 1 with error
    const test_sample_with_output = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --sample 5 --output /tmp/sp_test_out.csv 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: --inspect cannot be combined with --output' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_sample_with_output.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sample_with_output.step);

    // Integration test 92: --sample works with --tsv input (output uses tab delimiter)
    const test_sample_tsv = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'a\tb\n1\t2\n3\t4\n' | ./zig-out/bin/sql-pipe --sample 1 --tsv 2>/dev/null)
        \\expected=$(printf 'a\tb\n1\t2')
        \\[ "$result" = "$expected" ]
    });
    test_sample_tsv.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sample_tsv.step);

    // Integration test 93: --sample --no-type-inference shows all columns as TEXT
    const test_sample_no_type_inference = b.addSystemCommand(&.{
        "bash", "-c",
        \\stderr=$(printf 'id,amount\n1,3.14\n' | ./zig-out/bin/sql-pipe --sample 1 --no-type-inference 2>&1 >/dev/null)
        \\echo "$stderr" | grep -q 'id.*TEXT' && echo "$stderr" | grep -q 'amount.*TEXT'
    });
    test_sample_no_type_inference.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sample_no_type_inference.step);

    // Integration test 94: --sample with fewer rows than n outputs only available rows
    const test_sample_fewer_rows = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'x,y\n10,20\n' | ./zig-out/bin/sql-pipe --sample 50 2>/dev/null)
        \\expected=$(printf 'x,y\n10,20')
        \\[ "$result" = "$expected" ]
    });
    test_sample_fewer_rows.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sample_fewer_rows.step);

    // ─── --inspect sample count regression tests (#237) ─────────────────────

    // Integration test 237-1: --inspect sample 2 consumes the count (exact stdout, exit 0, schema on stderr, no deprecation warning)
    const test_inspect_sample_count = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,region,amount\n1,east,100\n2,west,200\n3,north,300\n4,south,400\n' \
        \\    | ./zig-out/bin/sql-pipe --inspect sample 2 2>/dev/null) || exit 1
        \\expected=$(printf 'id,region,amount\n1,east,100\n2,west,200')
        \\[ "$result" = "$expected" ] || exit 1
        \\stderr=$(printf 'id,region\n1,east\n' | ./zig-out/bin/sql-pipe --inspect sample 1 2>&1 >/dev/null)
        \\echo "$stderr" | grep -q '^# Schema (2 columns):' || exit 1
        \\! echo "$stderr" | grep -q 'deprecated' || exit 1
    });
    test_inspect_sample_count.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_inspect_sample_count.step);

    // Integration test 237-2: --inspect=sample 2 consumes the count
    const test_inspect_equals_sample_count = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,region,amount\n1,east,100\n2,west,200\n3,north,300\n4,south,400\n' \
        \\    | ./zig-out/bin/sql-pipe --inspect=sample 2 2>/dev/null) || exit 1
        \\expected=$(printf 'id,region,amount\n1,east,100\n2,west,200')
        \\[ "$result" = "$expected" ] || exit 1
    });
    test_inspect_equals_sample_count.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_inspect_equals_sample_count.step);

    // Integration test 237-3: default count is 10 with a 12-row input, for both syntaxes
    const test_inspect_sample_default_ten = b.addSystemCommand(&.{
        "bash", "-c",
        \\input=$(printf 'n\n'; i=1; while [ $i -le 12 ]; do echo "row$i"; i=$((i+1)); done)
        \\expected=$(printf 'n\n'; i=1; while [ $i -le 10 ]; do echo "row$i"; i=$((i+1)); done)
        \\for form in '--inspect sample' '--inspect=sample'; do
        \\  result=$(printf '%s\n' "$input" | ./zig-out/bin/sql-pipe $form 2>/dev/null) || exit 1
        \\  [ "$result" = "$expected" ] || exit 1
        \\done
    });
    test_inspect_sample_default_ten.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_inspect_sample_default_ten.step);

    // Integration test 237-4: the count is not turned into a file (#237)
    const test_inspect_sample_count_not_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\expected=$(head -3 tests/fixtures/orders.csv)
        \\for form in '--inspect sample 2' '--inspect=sample 2'; do
        \\  result=$(./zig-out/bin/sql-pipe $form --no-stdin tests/fixtures/orders.csv 2>/dev/null) || exit 1
        \\  [ "$result" = "$expected" ] || exit 1
        \\done
    });
    test_inspect_sample_count_not_file.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_inspect_sample_count_not_file.step);

    // Integration test 237-5: flags and files immediately after the mode are not consumed as the count
    const test_inspect_sample_flag_and_file_after_mode = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'a\tb\n1\t2\n3\t4\n' | ./zig-out/bin/sql-pipe --inspect sample --tsv 2>/dev/null) || exit 1
        \\expected=$(printf 'a\tb\n1\t2\n3\t4')
        \\[ "$result" = "$expected" ] || exit 1
        \\expected_file=$(head -11 tests/fixtures/orders.csv)
        \\result=$(./zig-out/bin/sql-pipe --inspect sample --no-stdin tests/fixtures/orders.csv 2>/dev/null) || exit 1
        \\[ "$result" = "$expected_file" ] || exit 1
    });
    test_inspect_sample_flag_and_file_after_mode.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_inspect_sample_flag_and_file_after_mode.step);

    // Integration test 237-6: zero count is a usage error (exit exactly 1) for both syntaxes
    const test_inspect_sample_zero = b.addSystemCommand(&.{
        "bash", "-c",
        \\for form in '--inspect sample 0' '--inspect=sample 0'; do
        \\  result=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe $form 2>/dev/null)
        \\  rc=$?
        \\  [ "$rc" = 1 ] || exit 1
        \\  [ -z "$result" ] || exit 1
        \\done
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --inspect sample 0 2>&1 >/dev/null)
        \\echo "$msg" | grep -q 'positive integer' || exit 1
    });
    test_inspect_sample_zero.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_inspect_sample_zero.step);

    // Integration test 237-7: --inspect sample 2 --no-stdin with no source reports the missing source (exit 1), does not open '2'
    const test_inspect_sample_count_no_source = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --inspect sample 2 --no-stdin 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q -- '--inspect requires an input source when --no-stdin is set' || exit 1
        \\echo "$msg" | grep -Fxq 'EXIT:1' || exit 1
    });
    test_inspect_sample_count_no_source.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_inspect_sample_count_no_source.step);

    // Integration test 237-8: a file literally named '2' works via -- 2, ./2, and after --no-stdin
    const test_inspect_sample_file_named_two = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=$(mktemp -d) || exit 1
        \\trap 'rm -rf "$tmp"' EXIT
        \\printf 'x\n10\n20\n' > "$tmp/2"
        \\bin="$PWD/zig-out/bin/sql-pipe"
        \\expected=$(printf 'x\n10\n20')
        \\result=$(cd "$tmp" && "$bin" --inspect sample --no-stdin -- 2 2>/dev/null) || exit 1
        \\[ "$result" = "$expected" ] || exit 1
        \\result=$(cd "$tmp" && "$bin" --inspect sample --no-stdin ./2 2>/dev/null) || exit 1
        \\[ "$result" = "$expected" ] || exit 1
        \\result=$(cd "$tmp" && "$bin" --inspect sample --no-stdin 2 2>/dev/null) || exit 1
        \\[ "$result" = "$expected" ] || exit 1
        \\result=$(cd "$tmp" && printf 'x\n10\n' | "$bin" --inspect columns --no-stdin 2 2>/dev/null) || exit 1
        \\[ "$result" = "x" ] || exit 1
    });
    test_inspect_sample_file_named_two.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_inspect_sample_file_named_two.step);

    // Integration test 237-9: --sample aliases keep working (count, warning); canonical form does not warn
    const test_inspect_sample_aliases_compat = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'a,b\n1,2\n3,4\n5,6\n' | ./zig-out/bin/sql-pipe --sample 2 2>/dev/null) || exit 1
        \\expected=$(printf 'a,b\n1,2\n3,4')
        \\[ "$result" = "$expected" ] || exit 1
        \\result=$(printf 'a,b\n1,2\n3,4\n5,6\n' | ./zig-out/bin/sql-pipe --sample=2 2>/dev/null) || exit 1
        \\[ "$result" = "$expected" ] || exit 1
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --sample 1 2>&1 >/dev/null)
        \\echo "$msg" | grep -q 'warning: --sample is deprecated' || exit 1
    });
    test_inspect_sample_aliases_compat.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_inspect_sample_aliases_compat.step);


    // Integration test 95: 2-char delimiter (||) splits fields correctly
    const test_delimiter_double_pipe = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name||age\nAlice||30\nBob||25\n' | ./zig-out/bin/sql-pipe --delimiter '||' 'SELECT name, age FROM t ORDER BY age' | diff - <(printf 'Bob,25\nAlice,30\n')
    });
    test_delimiter_double_pipe.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_delimiter_double_pipe.step);

    // Integration test 96: 3-char delimiter (;;;) splits fields correctly
    const test_delimiter_three_char = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name;;;age\nAlice;;;30\nBob;;;25\n' | ./zig-out/bin/sql-pipe --delimiter ';;;' 'SELECT name, age FROM t ORDER BY age' | diff - <(printf 'Bob,25\nAlice,30\n')
    });
    test_delimiter_three_char.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_delimiter_three_char.step);

    // Integration test 97: empty delimiter string exits 1 with error
    const test_delimiter_empty_error = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe -d '' 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'EXIT:1'
    });
    test_delimiter_empty_error.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_delimiter_empty_error.step);

    // Integration test 98: delimiter longer than 8 chars exits 1 with error
    const test_delimiter_too_long_error = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe -d '123456789' 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'EXIT:1'
    });
    test_delimiter_too_long_error.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_delimiter_too_long_error.step);

    // ─── XML input/output integration tests ─────────────────────────────────

    // Integration test 99: XML output format emits correct structure
    const test_xml_output = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25\n' \
        \\    | ./zig-out/bin/sql-pipe --output-format xml 'SELECT * FROM t ORDER BY name')
        \\expected=$(printf '<?xml version="1.0" encoding="UTF-8"?>\n<results>\n<row><name>Alice</name><age>30</age></row>\n<row><name>Bob</name><age>25</age></row>\n</results>')
        \\[ "$result" = "$expected" ]
    });
    test_xml_output.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_output.step);

    // Integration test 100: XML input can be queried
    const test_xml_input = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '<?xml version="1.0"?>\n<results>\n<row><name>Alice</name><age>30</age></row>\n<row><name>Bob</name><age>25</age></row>\n</results>\n' \
        \\    | ./zig-out/bin/sql-pipe --input-format xml 'SELECT name FROM t ORDER BY name')
        \\expected=$(printf 'Alice\nBob')
        \\[ "$result" = "$expected" ]
    });
    test_xml_input.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_input.step);

    // Integration test 101: XML roundtrip (xml in → xml out)
    const test_xml_roundtrip = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '<?xml version="1.0"?>\n<results>\n<row><name>Alice</name><age>30</age></row>\n</results>\n' \
        \\    | ./zig-out/bin/sql-pipe -I xml -O xml 'SELECT * FROM t')
        \\echo "$result" | grep -q '<name>Alice</name>' && echo "$result" | grep -q '<age>30</age>'
    });
    test_xml_roundtrip.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_roundtrip.step);

    // Integration test 102: --columns with XML input lists column names
    const test_xml_columns = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '<?xml version="1.0"?>\n<results>\n<row><name>Alice</name><age>30</age></row>\n</results>\n' \
        \\    | ./zig-out/bin/sql-pipe -I xml --columns)
        \\expected=$(printf 'name\nage')
        \\[ "$result" = "$expected" ]
    });
    test_xml_columns.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_columns.step);

    // Integration test 103: --validate with XML input prints summary
    const test_xml_validate = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '<?xml version="1.0"?>\n<results>\n<row><name>Alice</name><age>30</age></row>\n<row><name>Bob</name><age>25</age></row>\n</results>\n' \
        \\    | ./zig-out/bin/sql-pipe -I xml --validate)
        \\echo "$result" | grep -q 'OK: 2 rows'
    });
    test_xml_validate.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_validate.step);

    // Integration test 104: --xml-root and --xml-row customize element names for output
    const test_xml_custom_elements = b.addSystemCommand(&.{
        "bash", "-c",
        // Output: custom element names appear in the XML
        \\result=$(printf 'name,age\nAlice,30\n' \
        \\    | ./zig-out/bin/sql-pipe -O xml --xml-root data --xml-row record 'SELECT * FROM t')
        \\echo "$result" | grep -q '<data>' && echo "$result" | grep -q '<record>' && echo "$result" | grep -q '</data>'
    });
    test_xml_custom_elements.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_custom_elements.step);

    // Integration test 105: XML entities en input — roundtrip correcto
    const test_xml_entities_input = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '<?xml version="1.0"?>\n<results>\n<row><name>Alice &amp; Bob</name></row>\n</results>\n' \
        \\    | ./zig-out/bin/sql-pipe -I xml 'SELECT name FROM t')
        \\[ "$result" = "Alice & Bob" ]
    });
    test_xml_entities_input.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_entities_input.step);

    // Integration test 106: NULL en output XML → elemento vacío, no "NULL"
    const test_xml_null_output = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name\nAlice\n' \
        \\    | ./zig-out/bin/sql-pipe -O xml 'SELECT name, NULL as age FROM t')
        \\echo "$result" | grep -q '<age></age>'
    });
    test_xml_null_output.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_null_output.step);

    // Integration test 107: Empty XML document → no such table error (table not created)
    const test_xml_empty_input = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf '' | ./zig-out/bin/sql-pipe -I xml 'SELECT 1 FROM t' 2>&1; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'no such table' && echo "$msg" | grep -q 'EXIT:3'
    });
    test_xml_empty_input.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_empty_input.step);

    // Integration test 108: Root sin rows → error con "no row elements"
    const test_xml_no_rows = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf '<results></results>' | ./zig-out/bin/sql-pipe -I xml 'SELECT 1' 2>&1; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'no row elements' && echo "$msg" | grep -qv 'EXIT:0'
    });
    test_xml_no_rows.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_no_rows.step);

    // Integration test 109: --sample rechazado con XML → exit no-cero con mensaje claro
    const test_xml_sample_rejected = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf '<r><row><a>1</a></row></r>' | ./zig-out/bin/sql-pipe -I xml --sample 2>&1; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'sample' && echo "$msg" | grep -qv 'EXIT:0'
    });
    test_xml_sample_rejected.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_sample_rejected.step);

    // Integration test 110: Self-closing column → NULL en SQLite (SELECT devuelve vacío)
    const test_xml_self_closing_null = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '<?xml version="1.0"?>\n<results>\n<row><name/><age>30</age></row>\n</results>\n' \
        \\    | ./zig-out/bin/sql-pipe -I xml 'SELECT COALESCE(name, "NULL_VALUE") FROM t')
        \\[ "$result" = "NULL_VALUE" ]
    });
    test_xml_self_closing_null.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_self_closing_null.step);

    // Integration test 111: Columnas en orden distinto entre rows → bind-by-name correcto
    const test_xml_column_order = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '<?xml version="1.0"?>\n<results>\n<row><name>Alice</name><age>30</age></row>\n<row><age>25</age><name>Bob</name></row>\n</results>\n' \
        \\    | ./zig-out/bin/sql-pipe -I xml 'SELECT name || ":" || age FROM t ORDER BY name')
        \\[ "$result" = "$(printf 'Alice:30\nBob:25')" ]
    });
    test_xml_column_order.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_column_order.step);

    // Integration test 112: Atributos en elementos → ignorados, contenido preservado
    const test_xml_attrs_ignored = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '<?xml version="1.0"?>\n<results>\n<row id="1"><name class="primary">Alice</name></row>\n</results>\n' \
        \\    | ./zig-out/bin/sql-pipe -I xml 'SELECT name FROM t')
        \\[ "$result" = "Alice" ]
    });
    test_xml_attrs_ignored.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_attrs_ignored.step);

    // Integration test 113: Float-as-integer → emitido como entero en XML
    const test_xml_float_as_int = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'x\n1\n' | ./zig-out/bin/sql-pipe -O xml 'SELECT CAST(30.0 AS REAL) as val')
        \\echo "$result" | grep -q '<val>30</val>'
    });
    test_xml_float_as_int.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_float_as_int.step);

    // Integration test 114: --xml-root navigates nested XML for input (RSS-like structure)
    const test_xml_nested_navigation = b.addSystemCommand(&.{
        "bash", "-c",
        // Feed with <feed><channel><item> structure; --xml-root channel --xml-row item
        // selects only item elements from inside channel, skipping <title> etc.
        \\doc='<feed><channel><title>My Feed</title><item><name>Alice</name><age>30</age></item><item><name>Bob</name><age>25</age></item></channel></feed>'
        \\result=$(printf '%s' "$doc" \
        \\    | ./zig-out/bin/sql-pipe -I xml --xml-root channel --xml-row item \
        \\    'SELECT name || ":" || age FROM t ORDER BY name')
        \\[ "$result" = "$(printf 'Alice:30\nBob:25')" ]
    });
    test_xml_nested_navigation.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_nested_navigation.step);

    // Integration test 115: --xml-root / --xml-row with --validate counts only matching rows
    const test_xml_nested_validate = b.addSystemCommand(&.{
        "bash", "-c",
        \\doc='<feed><channel><title>T</title><item><val>1</val></item><item><val>2</val></item></channel></feed>'
        \\result=$(printf '%s' "$doc" \
        \\    | ./zig-out/bin/sql-pipe -I xml --xml-root channel --xml-row item --validate)
        \\echo "$result" | grep -q 'OK: 2 rows'
    });
    test_xml_nested_validate.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_nested_validate.step);

    // Integration test 116: --xml-root alone (no --xml-row) navigates to container
    const test_xml_root_alone = b.addSystemCommand(&.{
        "bash", "-c",
        \\doc='<feed><data><row><name>Alice</name></row><row><name>Bob</name></row></data></feed>'
        \\result=$(printf '%s' "$doc" \
        \\    | ./zig-out/bin/sql-pipe -I xml --xml-root data 'SELECT name FROM t ORDER BY name')
        \\[ "$result" = "$(printf 'Alice\nBob')" ]
    });
    test_xml_root_alone.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_root_alone.step);

    // Integration test 117: --xml-row alone (no --xml-root) filters rows by tag
    const test_xml_row_alone = b.addSystemCommand(&.{
        "bash", "-c",
        \\doc='<results><item><name>Alice</name></item><meta><x>1</x></meta><item><name>Bob</name></item></results>'
        \\result=$(printf '%s' "$doc" \
        \\    | ./zig-out/bin/sql-pipe -I xml --xml-row item 'SELECT name FROM t ORDER BY name')
        \\[ "$result" = "$(printf 'Alice\nBob')" ]
    });
    test_xml_row_alone.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_row_alone.step);

    // Integration test 118: --xml-row with no matching elements exits non-zero with clear message
    const test_xml_row_no_match = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf '<results><row><name>Alice</name></row></results>' \
        \\    | ./zig-out/bin/sql-pipe -I xml --xml-row wrong 'SELECT 1' 2>&1; echo "EXIT:$?")
        \\echo "$msg" | grep -q "'wrong'" && echo "$msg" | grep -q 'check --xml-row' && echo "$msg" | grep -qv 'EXIT:0'
    });
    test_xml_row_no_match.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_row_no_match.step);

    // Integration test 119: --columns with --xml-root and --xml-row
    const test_xml_columns_with_flags = b.addSystemCommand(&.{
        "bash", "-c",
        \\doc='<feed><channel><item><name>Alice</name><age>30</age></item></channel></feed>'
        \\result=$(printf '%s' "$doc" \
        \\    | ./zig-out/bin/sql-pipe -I xml --xml-root channel --xml-row item --columns)
        \\[ "$result" = "$(printf 'name\nage')" ]
    });
    test_xml_columns_with_flags.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_columns_with_flags.step);

    // Integration test 120: --xml-root matching the actual document root (fast path)
    const test_xml_root_fast_path = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '<results><row><name>Alice</name></row></results>' \
        \\    | ./zig-out/bin/sql-pipe -I xml --xml-root results 'SELECT name FROM t')
        \\[ "$result" = "Alice" ]
    });
    test_xml_root_fast_path.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_root_fast_path.step);

    // Integration test 121: --disk produces correct output for CSV input
    const test_disk_csv = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25\nCarol,35' \
        \\    | ./zig-out/bin/sql-pipe --disk 'SELECT name FROM t WHERE age > 27 ORDER BY name')
        \\[ "$result" = "$(printf 'Alice\nCarol')" ]
    });
    test_disk_csv.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_disk_csv.step);

    // Integration test 122: --disk produces same results as in-memory for aggregates
    const test_disk_aggregate = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'item,price\nA,9.99\nB,3.00\nC,12.50\n' \
        \\    | ./zig-out/bin/sql-pipe --disk 'SELECT max(price), min(price) FROM t')
        \\[ "$result" = "12.5,3.0" ]
    });
    test_disk_aggregate.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_disk_aggregate.step);

    // Integration test 123: --disk with ORDER BY (exercises PRAGMA temp_store = FILE)
    const test_disk_order_by = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,score\nZara,90\nAna,85\nMike,92\n' \
        \\    | ./zig-out/bin/sql-pipe --disk 'SELECT name FROM t ORDER BY score DESC')
        \\[ "$result" = "$(printf 'Mike\nZara\nAna')" ]
    });
    test_disk_order_by.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_disk_order_by.step);

    // Integration test 124: --disk with TSV input
    const test_disk_tsv = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name\tval\nFoo\t10\nBar\t20\n' \
        \\    | ./zig-out/bin/sql-pipe --disk --tsv 'SELECT name FROM t WHERE val > 15')
        \\[ "$result" = "Bar" ]
    });
    test_disk_tsv.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_disk_tsv.step);

    // Integration test 125: --disk with NDJSON input
    // age column is TEXT (NDJSON uses createAllTextTable); comparison works via
    // SQLite implicit TEXT→NUMERIC conversion when compared against a numeric literal.
    const test_disk_ndjson = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '{"name":"Alice","age":30}\n{"name":"Bob","age":25}\n' \
        \\    | ./zig-out/bin/sql-pipe --disk -I ndjson 'SELECT name FROM t WHERE age > 27')
        \\[ "$result" = "Alice" ]
    });
    test_disk_ndjson.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_disk_ndjson.step);

    // Integration test 126: --disk with JSON input
    // age column is TEXT (JSON uses createAllTextTable); comparison works via
    // SQLite implicit TEXT→NUMERIC conversion when compared against a numeric literal.
    const test_disk_json = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '[{"name":"Alice","age":30},{"name":"Bob","age":25}]' \
        \\    | ./zig-out/bin/sql-pipe --disk -I json 'SELECT name FROM t WHERE age > 27')
        \\[ "$result" = "Alice" ]
    });
    test_disk_json.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_disk_json.step);

    // Integration test 127: --disk with XML input
    // age column is TEXT (XML uses createAllTextTable); comparison works via
    // SQLite implicit TEXT→NUMERIC conversion when compared against a numeric literal.
    const test_disk_xml = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '<data><row><name>Alice</name><age>30</age></row><row><name>Bob</name><age>25</age></row></data>' \
        \\    | ./zig-out/bin/sql-pipe --disk -I xml 'SELECT name FROM t WHERE age > 27')
        \\[ "$result" = "Alice" ]
    });
    test_disk_xml.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_disk_xml.step);

    // Integration test 128: --disk with GROUP BY
    const test_disk_group_by = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'region,revenue\nEast,100\nWest,200\nEast,150\nWest,50\n' \
        \\    | ./zig-out/bin/sql-pipe --disk 'SELECT region, SUM(revenue) FROM t GROUP BY region ORDER BY region')
        \\[ "$result" = "$(printf 'East,250\nWest,250')" ]
    });
    test_disk_group_by.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_disk_group_by.step);

    // Integration test 129: --disk with --no-type-inference (all TEXT columns)
    // Uses SQLite implicit TEXT→NUMERIC conversion for the numeric comparison.
    const test_disk_no_type_inference = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25\nCarol,35' \
        \\    | ./zig-out/bin/sql-pipe --disk --no-type-inference \
        \\    'SELECT name FROM t WHERE age > 27 ORDER BY name')
        \\[ "$result" = "$(printf 'Alice\nCarol')" ]
    });
    test_disk_no_type_inference.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_disk_no_type_inference.step);

    // Integration test 130: --disk with --header outputs column names in first row
    const test_disk_header = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25\n' \
        \\    | ./zig-out/bin/sql-pipe --disk --header 'SELECT name, age FROM t ORDER BY age')
        \\[ "$result" = "$(printf 'name,age\nBob,25\nAlice,30')" ]
    });
    test_disk_header.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_disk_header.step);

    // Integration test 131: --disk with --output writes results to file
    const test_disk_output = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=$(mktemp)
        \\printf 'name,val\nA,10\nB,20\n' \
        \\    | ./zig-out/bin/sql-pipe --disk --output "$tmp" 'SELECT name FROM t WHERE val > 15'
        \\result=$(cat "$tmp")
        \\rm -f "$tmp"
        \\[ "$result" = "B" ]
    });
    test_disk_output.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_disk_output.step);

    // Integration test 132: mismatched nested closing tag in XML column content → non-zero exit
    const test_xml_mismatched_tags = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf '<r><row><col><a>text</b></col></row></r>' \
        \\    | ./zig-out/bin/sql-pipe -I xml 'SELECT * FROM t' 2>/dev/null; test $? -ne 0
    });
    test_xml_mismatched_tags.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_xml_mismatched_tags.step);

    // Integration test 133: --json-path navigates single-key nested JSON array
    const test_json_path_single = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '{"data":[{"name":"Alice"},{"name":"Bob"}]}' \
        \\    | ./zig-out/bin/sql-pipe -I json --json-path data 'SELECT name FROM t ORDER BY name')
        \\[ "$result" = "$(printf 'Alice\nBob')" ]
    });
    test_json_path_single.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_json_path_single.step);

    // Integration test 134: --json-path navigates multi-segment nested JSON path
    const test_json_path_multi = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '{"results":{"items":[{"id":1},{"id":2}]}}' \
        \\    | ./zig-out/bin/sql-pipe -I json --json-path results.items 'SELECT id FROM t ORDER BY id')
        \\[ "$result" = "$(printf '1\n2')" ]
    });
    test_json_path_multi.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_json_path_multi.step);

    // Integration test 135: --json-path with missing key exits non-zero
    const test_json_path_missing_key = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf '{"data":[{"name":"Alice"}]}' \
        \\    | ./zig-out/bin/sql-pipe -I json --json-path missing 'SELECT * FROM t' 2>/dev/null; test $? -ne 0
    });
    test_json_path_missing_key.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_json_path_missing_key.step);

    // Integration test 136: --json-path targeting a non-array value exits non-zero
    const test_json_path_non_array = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf '{"data":{"name":"Alice"}}' \
        \\    | ./zig-out/bin/sql-pipe -I json --json-path data 'SELECT * FROM t' 2>/dev/null; test $? -ne 0
    });
    test_json_path_non_array.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_json_path_non_array.step);

    // Integration test 137: --json-path with --columns lists columns from nested array
    const test_json_path_columns = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '{"feed":{"entry":[{"title":"T1","link":"L1"}]}}' \
        \\    | ./zig-out/bin/sql-pipe -I json --json-path feed.entry --columns)
        \\[ "$result" = "$(printf 'title\nlink')" ]
    });
    test_json_path_columns.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_json_path_columns.step);

    // Integration test 138: --json-path with --validate parses nested JSON array and prints summary
    const test_json_path_validate = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '{"data":[{"id":1,"name":"Alice"},{"id":2,"name":"Bob"}]}' \
        \\    | ./zig-out/bin/sql-pipe -I json --json-path data --validate)
        \\echo "$result" | grep -q "OK: 2 rows"
    });
    test_json_path_validate.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_json_path_validate.step);

    // Integration test 139: --json-path with non-json input format exits non-zero
    const test_json_path_format_mismatch = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name\nAlice\n' \
        \\    | ./zig-out/bin/sql-pipe -I csv --json-path data 'SELECT * FROM t' 2>/dev/null; test $? -ne 0
    });
    test_json_path_format_mismatch.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_json_path_format_mismatch.step);

    // ─── Date / datetime type inference integration tests ────────────────────

    // Integration test 140: ISO date column is stored and queryable as YYYY-MM-DD text
    const test_date_iso = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,dob\n1,2024-01-15\n2,1999-12-31\n' \
        \\    | ./zig-out/bin/sql-pipe "SELECT dob FROM t WHERE id=1")
        \\[ "$result" = "2024-01-15" ]
    });
    test_date_iso.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_date_iso.step);

    // Integration test 141: ISO date column supports SQLite date() function
    const test_date_iso_func = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,dob\n1,2024-01-15\n' \
        \\    | ./zig-out/bin/sql-pipe "SELECT date(dob) FROM t")
        \\[ "$result" = "2024-01-15" ]
    });
    test_date_iso_func.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_date_iso_func.step);

    // Integration test 142: EU-dash date (DD-MM-YYYY) normalized to ISO on insert
    const test_date_eu_dash = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,dob\n1,15-01-2024\n2,31-12-1999\n' \
        \\    | ./zig-out/bin/sql-pipe "SELECT dob FROM t ORDER BY dob")
        \\expected=$(printf '1999-12-31\n2024-01-15')
        \\[ "$result" = "$expected" ]
    });
    test_date_eu_dash.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_date_eu_dash.step);

    // Integration test 143: EU-slash date (DD/MM/YYYY) detected when d1 > 12
    const test_date_eu_slash = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,dob\n1,15/01/2024\n2,31/12/1999\n' \
        \\    | ./zig-out/bin/sql-pipe "SELECT dob FROM t ORDER BY dob")
        \\expected=$(printf '1999-12-31\n2024-01-15')
        \\[ "$result" = "$expected" ]
    });
    test_date_eu_slash.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_date_eu_slash.step);

    // Integration test 144: US-slash date (MM/DD/YYYY) detected when d2 > 12
    const test_date_us_slash = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,dob\n1,01/15/2024\n2,12/31/1999\n' \
        \\    | ./zig-out/bin/sql-pipe "SELECT dob FROM t ORDER BY dob")
        \\expected=$(printf '1999-12-31\n2024-01-15')
        \\[ "$result" = "$expected" ]
    });
    test_date_us_slash.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_date_us_slash.step);

    // Integration test 145: ambiguous slash date (both ≤ 12) → TEXT, no normalization
    const test_date_slash_ambiguous = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,dob\n1,05/06/2024\n' \
        \\    | ./zig-out/bin/sql-pipe "SELECT dob FROM t")
        \\[ "$result" = "05/06/2024" ]
    });
    test_date_slash_ambiguous.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_date_slash_ambiguous.step);

    // Integration test 146: ISO datetime (space separator) stored as ISO and queryable
    const test_datetime_iso_space = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,ts\n1,2024-01-15 10:30:00\n' \
        \\    | ./zig-out/bin/sql-pipe "SELECT ts FROM t")
        \\[ "$result" = "2024-01-15 10:30:00" ]
    });
    test_datetime_iso_space.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_datetime_iso_space.step);

    // Integration test 147: ISO datetime T-separator normalized to space on insert
    const test_datetime_iso_t = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,ts\n1,2024-01-15T10:30:00\n' \
        \\    | ./zig-out/bin/sql-pipe "SELECT ts FROM t")
        \\[ "$result" = "2024-01-15 10:30:00" ]
    });
    test_datetime_iso_t.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_datetime_iso_t.step);

    // Integration test 148: EU-slash datetime (DD/MM/YYYY HH:MM) normalized to ISO
    const test_datetime_eu_slash = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,ts\n1,15/01/2024 10:30\n' \
        \\    | ./zig-out/bin/sql-pipe "SELECT ts FROM t")
        \\[ "$result" = "2024-01-15 10:30:00" ]
    });
    test_datetime_eu_slash.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_datetime_eu_slash.step);

    // Integration test 149: US-slash datetime (MM/DD/YYYY HH:MM) normalized to ISO
    const test_datetime_us_slash = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,ts\n1,01/15/2024 10:30\n' \
        \\    | ./zig-out/bin/sql-pipe "SELECT ts FROM t")
        \\[ "$result" = "2024-01-15 10:30:00" ]
    });
    test_datetime_us_slash.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_datetime_us_slash.step);

    // Integration test 150: --columns --verbose shows DATE for date column
    const test_columns_date_type = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,dob\n1,2024-01-15\n' \
        \\    | ./zig-out/bin/sql-pipe --columns --verbose)
        \\echo "$result" | grep -q "dob DATE"
    });
    test_columns_date_type.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_columns_date_type.step);

    // Integration test 151: --columns --verbose shows DATETIME for datetime column
    const test_columns_datetime_type = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,ts\n1,2024-01-15 10:30:00\n' \
        \\    | ./zig-out/bin/sql-pipe --columns --verbose)
        \\echo "$result" | grep -q "ts DATETIME"
    });
    test_columns_datetime_type.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_columns_datetime_type.step);

    // Integration test 152: --validate shows DATE in schema summary
    const test_validate_date_type = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,dob\n1,2024-01-15\n2,1999-12-31\n' \
        \\    | ./zig-out/bin/sql-pipe --validate)
        \\echo "$result" | grep -q "dob DATE"
    });
    test_validate_date_type.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_validate_date_type.step);

    // Integration test 153: date column supports ORDER BY (ISO sort = chronological)
    const test_date_order_by = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,dob\nBob,15-01-1990\nAlice,20-03-1985\nCarol,01-07-1992\n' \
        \\    | ./zig-out/bin/sql-pipe "SELECT name FROM t ORDER BY dob")
        \\expected=$(printf 'Alice\nBob\nCarol')
        \\[ "$result" = "$expected" ]
    });
    test_date_order_by.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_date_order_by.step);

    // Integration test 154: --no-type-inference keeps date as TEXT (no normalization)
    const test_date_no_type_inference = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,dob\n1,15/01/2024\n' \
        \\    | ./zig-out/bin/sql-pipe --no-type-inference "SELECT dob FROM t")
        \\[ "$result" = "15/01/2024" ]
    });
    test_date_no_type_inference.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_date_no_type_inference.step);
    // ─── File argument integration tests (issue #155) ───────────────────────

    // Integration test 155a: Single file argument — query by table name
    const test_file_single = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'name,amount\nAlice,150\nBob,80\nCarol,200\n' > "$dir/orders.csv"
        \\result=$(./zig-out/bin/sql-pipe "$dir/orders.csv" 'SELECT name FROM orders WHERE amount > 100')
        \\rm -rf "$dir"
        \\[ "$result" = "$(printf 'Alice\nCarol')" ]
    });
    test_file_single.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_file_single.step);

    // Integration test 155b: Multi-file join
    const test_file_multi_join = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'id,name\n1,Alice\n2,Bob\n3,Carol\n' > "$dir/users.csv"
        \\printf 'user_id,amount\n1,150\n2,80\n3,200\n1,50\n' > "$dir/orders.csv"
        \\result=$(./zig-out/bin/sql-pipe "$dir/users.csv" "$dir/orders.csv" \
        \\    'SELECT u.name, SUM(o.amount) FROM users u JOIN orders o ON u.id = o.user_id GROUP BY u.name ORDER BY u.name')
        \\rm -rf "$dir"
        \\expected=$(printf 'Alice,200\nBob,80\nCarol,200')
        \\[ "$result" = "$expected" ]
    });
    test_file_multi_join.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_file_multi_join.step);

    // Integration test 155c: Stdin + file mix
    const test_file_stdin_mix = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'uid,name\n1,Alice\n2,Bob\n' > "$dir/users.csv"
        \\result=$(printf 'user_id,amount\n1,150\n2,80\n' \
        \\    | ./zig-out/bin/sql-pipe "$dir/users.csv" 'SELECT stdin.amount, u.name FROM stdin JOIN users u ON stdin.user_id = u.uid ORDER BY u.name')
        \\rm -rf "$dir"
        \\[ "$result" = "$(printf '150,Alice\n80,Bob')" ]
    });
    test_file_stdin_mix.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_file_stdin_mix.step);

    // Integration test 155d: File with .tsv extension auto-detected as TSV
    const test_file_tsv_ext = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'name\tage\nAlice\t30\nBob\t25\n' > "$dir/data.tsv"
        \\result=$(./zig-out/bin/sql-pipe "$dir/data.tsv" 'SELECT name FROM data WHERE age > 27')
        \\rm -rf "$dir"
        \\[ "$result" = "Alice" ]
    });
    test_file_tsv_ext.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_file_tsv_ext.step);

    // Integration test 155e: -- separator works
    const test_file_dashdash = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'x,y\n1,2\n' > "$dir/data.csv"
        \\result=$(./zig-out/bin/sql-pipe -- "$dir/data.csv" 'SELECT y FROM data')
        \\rm -rf "$dir"
        \\[ "$result" = "2" ]
    });
    test_file_dashdash.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_file_dashdash.step);

    // Integration test 155f: Non-existent file argument exits 2
    const test_file_not_found = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(./zig-out/bin/sql-pipe /tmp/nonexistent_file_xyz.csv 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: cannot open file' && echo "$msg" | grep -q 'EXIT:2'
    });
    test_file_not_found.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_file_not_found.step);

    // Integration test 155g: File with no extension uses default CSV format
    const test_file_no_ext = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'name,age\nAlice,30\n' > "$dir/mydata"
        \\result=$(./zig-out/bin/sql-pipe "$dir/mydata" 'SELECT name FROM mydata')
        \\rm -rf "$dir"
        \\[ "$result" = "Alice" ]
    });
    test_file_no_ext.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_file_no_ext.step);

    // Integration test 155h: Stdin still works as `t` (existing behavior preserved)
    const test_file_stdin_only = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25\n' \
        \\    | ./zig-out/bin/sql-pipe 'SELECT name FROM t WHERE age > 27')
        \\[ "$result" = "Alice" ]
    });
    test_file_stdin_only.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_file_stdin_only.step);

    // Integration test 155i: No file args + no stdin + no query → error
    const test_file_no_input = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(./zig-out/bin/sql-pipe 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'Usage:' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_file_no_input.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_file_no_input.step);

    // Integration test 155j: File named stdin.csv conflicts with stdin table stdin
    const test_file_t_conflict = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'a,b\n1,2\n' > "$dir/stdin.csv"
        \\msg=$(printf 'x,y\n3,4\n' | ./zig-out/bin/sql-pipe "$dir/stdin.csv" 'SELECT * FROM stdin' 2>&1 >/dev/null; echo "EXIT:$?")
        \\rm -rf "$dir"
        \\echo "$msg" | grep -q 'duplicate table name' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_file_t_conflict.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_file_t_conflict.step);

    // ─── -f/--file flag integration tests (issue #157) ────────────────────────

    // Integration test 157a: -f reads query from file, file arg for data
    const test_f_flag_basic = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'name,age\nAlice,30\nBob,25\nCarol,35' > "$dir/data.csv"
        \\printf 'SELECT name FROM data WHERE age > 27' > "$dir/query.sql"
        \\result=$(./zig-out/bin/sql-pipe -f "$dir/query.sql" "$dir/data.csv")
        \\rm -rf "$dir"
        \\[ "$result" = "$(printf 'Alice\nCarol')" ]
    });
    test_f_flag_basic.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_f_flag_basic.step);

    // Integration test 157b: -f with stdin input
    const test_f_flag_stdin = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'SELECT name FROM t WHERE age > 27' > "$dir/query.sql"
        \\result=$(printf 'name,age\nAlice,30\nBob,25\nCarol,35' \
        \\    | ./zig-out/bin/sql-pipe -f "$dir/query.sql")
        \\rm -rf "$dir"
        \\[ "$result" = "$(printf 'Alice\nCarol')" ]
    });
    test_f_flag_stdin.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_f_flag_stdin.step);

    // Integration test 157c: --file long form
    const test_file_flag_long = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'name,age\nAlice,30\nBob,25\nCarol,35' > "$dir/data.csv"
        \\printf 'SELECT name FROM data WHERE age > 27' > "$dir/query.sql"
        \\result=$(./zig-out/bin/sql-pipe --file "$dir/query.sql" "$dir/data.csv")
        \\rm -rf "$dir"
        \\[ "$result" = "$(printf 'Alice\nCarol')" ]
    });
    test_file_flag_long.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_file_flag_long.step);

    // Integration test 157d: --file= equals form
    const test_file_flag_equals = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'name,age\nAlice,30\n' > "$dir/data.csv"
        \\printf 'SELECT name FROM data' > "$dir/query.sql"
        \\result=$(./zig-out/bin/sql-pipe --file="$dir/query.sql" "$dir/data.csv")
        \\rm -rf "$dir"
        \\[ "$result" = "Alice" ]
    });
    test_file_flag_equals.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_file_flag_equals.step);

    // Integration test 157e: -f= equals form
    const test_f_flag_eq = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'name,age\nAlice,30\n' > "$dir/data.csv"
        \\printf 'SELECT name FROM data' > "$dir/query.sql"
        \\result=$(./zig-out/bin/sql-pipe -f="$dir/query.sql" "$dir/data.csv")
        \\rm -rf "$dir"
        \\[ "$result" = "Alice" ]
    });
    test_f_flag_eq.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_f_flag_eq.step);

    // Integration test 157f: Error case — file doesn't exist
    const test_f_flag_not_found = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(./zig-out/bin/sql-pipe -f /tmp/nonexistent_query_file.sql 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q "cannot read query file" && echo "$msg" | grep -q 'EXIT:1'
    });
    test_f_flag_not_found.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_f_flag_not_found.step);

    // Integration test 157g: Error case — empty query file
    const test_f_flag_empty = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf '' > "$dir/empty.sql"
        \\msg=$(./zig-out/bin/sql-pipe -f "$dir/empty.sql" 2>&1 >/dev/null; echo "EXIT:$?")
        \\rm -rf "$dir"
        \\echo "$msg" | grep -q "query file.*is empty" && echo "$msg" | grep -q 'EXIT:1'
    });
    test_f_flag_empty.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_f_flag_empty.step);

    // Integration test 157h: Error case — whitespace-only query file
    const test_f_flag_whitespace = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf '  \n\t  \n' > "$dir/ws.sql"
        \\msg=$(./zig-out/bin/sql-pipe -f "$dir/ws.sql" 2>&1 >/dev/null; echo "EXIT:$?")
        \\rm -rf "$dir"
        \\echo "$msg" | grep -q "query file.*is empty" && echo "$msg" | grep -q 'EXIT:1'
    });
    test_f_flag_whitespace.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_f_flag_whitespace.step);

    // Integration test 157i: Error case — -f with --columns
    const test_f_flag_columns = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'SELECT 1' > "$dir/q.sql"
        \\printf 'name,age\nAlice,30' > "$dir/data.csv"
        \\msg=$(./zig-out/bin/sql-pipe --columns -f "$dir/q.sql" "$dir/data.csv" 2>&1 >/dev/null; echo "EXIT:$?")
        \\rm -rf "$dir"
        \\echo "$msg" | grep -q "cannot be combined with" && echo "$msg" | grep -q 'EXIT:1'
    });
    test_f_flag_columns.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_f_flag_columns.step);

    // Integration test 157j: Error case — -f with --validate
    const test_f_flag_validate = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'SELECT 1' > "$dir/q.sql"
        \\printf 'name,age\nAlice,30' > "$dir/data.csv"
        \\msg=$(./zig-out/bin/sql-pipe --validate -f "$dir/q.sql" "$dir/data.csv" 2>&1 >/dev/null; echo "EXIT:$?")
        \\rm -rf "$dir"
        \\echo "$msg" | grep -q "cannot be combined with" && echo "$msg" | grep -q 'EXIT:1'
    });
    test_f_flag_validate.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_f_flag_validate.step);

    // Integration test 157k: Error case — -f with --sample
    const test_f_flag_sample = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'SELECT 1' > "$dir/q.sql"
        \\printf 'name,age\nAlice,30' > "$dir/data.csv"
        \\msg=$(./zig-out/bin/sql-pipe --sample -f "$dir/q.sql" "$dir/data.csv" 2>&1 >/dev/null; echo "EXIT:$?")
        \\rm -rf "$dir"
        \\echo "$msg" | grep -q "cannot be combined with" && echo "$msg" | grep -q 'EXIT:1'
    });
    test_f_flag_sample.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_f_flag_sample.step);

    // Integration test 157l: Error case — multiple -f flags
    const test_f_flag_multiple = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'SELECT 1' > "$dir/q1.sql"
        \\printf 'SELECT 2' > "$dir/q2.sql"
        \\msg=$(./zig-out/bin/sql-pipe -f "$dir/q1.sql" -f "$dir/q2.sql" 2>&1 >/dev/null; echo "EXIT:$?")
        \\rm -rf "$dir"
        \\echo "$msg" | grep -q "only one -f/--file" && echo "$msg" | grep -q 'EXIT:1'
    });
    test_f_flag_multiple.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_f_flag_multiple.step);

    // ─── --schema integration tests (issue #176) ──────────────────────────────

    // Integration test 176a: --schema on CSV stdin prints CREATE TABLE DDL
    const test_schema_stdin = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --schema)
        \\echo "$result" | grep -q 'CREATE TABLE "t"'
    });
    test_schema_stdin.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_schema_stdin.step);

    // Integration test 176b: --schema shows inferred column types
    const test_schema_types = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,name,amount,ts\n1,Alice,3.14,2024-01-15\n' | ./zig-out/bin/sql-pipe --schema)
        \\echo "$result" | grep -q '"id" INTEGER' && echo "$result" | grep -q '"name" TEXT' && echo "$result" | grep -q '"amount" REAL' && echo "$result" | grep -q '"ts" TEXT'
    });
    test_schema_types.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_schema_types.step);

    // Integration test 176c: --schema outputs semicolon-terminated DDL
    const test_schema_semicolon = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'x,y\n1,2\n' | ./zig-out/bin/sql-pipe --schema)
        \\echo "$result" | grep -q ';$'
    });
    test_schema_semicolon.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_schema_semicolon.step);

    // Integration test: --schema ignores --max-rows (regression test for PR 213)
    // Should show all 5 rows in schema even with --max-rows 2
    const test_schema_ignores_max_rows = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,val\n1,10\n2,20\n3,30\n4,40\n5,50\n' | ./zig-out/bin/sql-pipe --schema --max-rows 2)
        \\echo "$result" | grep -q 'INTEGER'
    });
    test_schema_ignores_max_rows.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_schema_ignores_max_rows.step);

    // Integration test 176d: --schema with single file argument
    const test_schema_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'name,age\nAlice,30\n' > "$dir/data.csv"
        \\result=$(./zig-out/bin/sql-pipe "$dir/data.csv" --schema)
        \\rm -rf "$dir"
        \\echo "$result" | grep -q 'CREATE TABLE "data"'
    });
    test_schema_file.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_schema_file.step);

    // Integration test 176e: --schema with multiple file arguments
    const test_schema_multi_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'id,name\n1,Alice\n' > "$dir/a.csv"
        \\printf 'id,val\n1,100\n' > "$dir/b.csv"
        \\result=$(./zig-out/bin/sql-pipe "$dir/a.csv" "$dir/b.csv" --schema)
        \\rm -rf "$dir"
        \\echo "$result" | grep -q 'CREATE TABLE "a"' && echo "$result" | grep -q 'CREATE TABLE "b"'
    });
    test_schema_multi_file.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_schema_multi_file.step);

    // Integration test 176f: --schema with --no-type-inference shows all TEXT
    const test_schema_no_type_inference = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,amount\n1,3.14\n' | ./zig-out/bin/sql-pipe --schema --no-type-inference)
        \\echo "$result" | grep -q '"id" TEXT' && echo "$result" | grep -q '"amount" TEXT'
    });
    test_schema_no_type_inference.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_schema_no_type_inference.step);

    // Integration test 176f2: --schema on empty input exits non-zero
    const test_schema_empty = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf '' | ./zig-out/bin/sql-pipe --schema 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'empty input' && echo "$msg" | grep -q 'EXIT:2'
    });
    test_schema_empty.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_schema_empty.step);

    // Integration test 176g: --schema with --tsv input
    const test_schema_tsv = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name\tage\nAlice\t30\n' | ./zig-out/bin/sql-pipe --schema --tsv)
        \\echo "$result" | grep -q 'CREATE TABLE "t"' && echo "$result" | grep -q '"age" INTEGER'
    });
    test_schema_tsv.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_schema_tsv.step);

    // Integration test 176h: --schema with JSON input (-I json)
    const test_schema_json = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '[{"name":"Alice","age":30}]' | ./zig-out/bin/sql-pipe --schema -I json)
        \\echo "$result" | grep -q 'CREATE TABLE "t"' && echo "$result" | grep -q '"name" TEXT' && echo "$result" | grep -q '"age" TEXT'
    });
    test_schema_json.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_schema_json.step);

    // ponytail: --schema --columns/--validate/--sample/--stats all map to --inspect, last wins, no error

    // Integration test 176m: --schema with a non-file positional arg exits 2 (tried as file)
    const test_schema_excl_query = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --schema 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: cannot open file' && echo "$msg" | grep -q 'EXIT:2'
    });
    test_schema_excl_query.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_schema_excl_query.step);

    // Integration test 176n: --schema is mutually exclusive with --output
    const test_schema_excl_output = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --schema --output /tmp/x 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'EXIT:1'
    });
    test_schema_excl_output.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_schema_excl_output.step);

    // Integration test 176o: --schema is mutually exclusive with -f/--file
    const test_schema_excl_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\dir=$(mktemp -d)
        \\printf 'SELECT 1' > "$dir/q.sql"
        \\printf 'a,b\n1,2\n' > "$dir/d.csv"
        \\msg=$(./zig-out/bin/sql-pipe --schema -f "$dir/q.sql" "$dir/d.csv" 2>&1 >/dev/null; echo "EXIT:$?")
        \\rm -rf "$dir"
        \\echo "$msg" | grep -q 'EXIT:1'
    });
    test_schema_excl_file.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_schema_excl_file.step);

    // ─── Table output tests (--table / --no-table) ────────────────────────────

    // Integration test 156a: --table produces formatted table output
    const test_table_basic = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25' | ./zig-out/bin/sql-pipe --table 'SELECT * FROM t')
        \\echo "$result" | grep -q '┌' && echo "$result" | grep -q '│ name' && echo "$result" | grep -q '│ Alice' && echo "$result" | grep -q '└'
    });
    test_table_basic.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_table_basic.step);

    // Integration test 156b: --no-table forces CSV output
    const test_no_table = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25' | ./zig-out/bin/sql-pipe --no-table 'SELECT * FROM t')
        \\expected=$(printf 'Alice,30\nBob,25')
        \\[ "$result" = "$expected" ]
    });
    test_no_table.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_no_table.step);

    // Integration test 156c: --table with --json produces error
    const test_table_json_error = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'name,age\nAlice,30' | ./zig-out/bin/sql-pipe --table --json 'SELECT * FROM t' 2>&1; echo "EXIT:$?")
        \\echo "$msg" | grep -q '\-\-table requires CSV or TSV' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_table_json_error.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_table_json_error.step);

    // Integration test 156d: piped output (no --table) stays CSV
    const test_piped_csv = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25' | ./zig-out/bin/sql-pipe 'SELECT * FROM t')
        \\expected=$(printf 'Alice,30\nBob,25')
        \\[ "$result" = "$expected" ]
    });
    test_piped_csv.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_piped_csv.step);

    // Integration test 156e: table output right-aligns numeric columns
    const test_table_numeric_align = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,score\nAlice,100\nBob,5' | ./zig-out/bin/sql-pipe --table 'SELECT * FROM t')
        \\echo "$result" | grep -q '100' && echo "$result" | grep -q '5' && echo "$result" | grep -q '│'
    });
    test_table_numeric_align.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_table_numeric_align.step);

    // Integration test 156f: empty result shows headers only
    const test_table_empty = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30' | ./zig-out/bin/sql-pipe --table 'SELECT * FROM t WHERE age > 100')
        \\echo "$result" | grep -q '┌' && echo "$result" | grep -q '│ name' && echo "$result" | grep -q '└' && ! echo "$result" | grep -q 'Alice'
    });
    test_table_empty.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_table_empty.step);

    // Integration test 156g: --output writes CSV even with --table
    const test_table_output_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=$(mktemp)
        \\printf 'name,age\nAlice,30\nBob,25' | ./zig-out/bin/sql-pipe --table --output "$tmp" 'SELECT * FROM t'
        \\result=$(cat "$tmp")
        \\rm -f "$tmp"
        \\expected=$(printf 'Alice,30\nBob,25')
        \\[ "$result" = "$expected" ]
    });
    test_table_output_file.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_table_output_file.step);

    // Integration test 157a: Auto-detect .json extension without -I flag
    const test_autodetect_json = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/products.json 'SELECT name FROM products WHERE CAST(stock AS INTEGER) > 0 ORDER BY name')
        \\expected=$(printf 'Doohickey\nGadget\nWidget')
        \\[ "$result" = "$expected" ]
    });
    test_autodetect_json.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_autodetect_json.step);

    // Integration test 157b: Auto-detect .ndjson extension without -I flag
    const test_autodetect_ndjson = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/events.ndjson 'SELECT event, COUNT(*) FROM events GROUP BY event ORDER BY event')
        \\expected=$(printf 'login,2\nlogout,1\npurchase,2')
        \\[ "$result" = "$expected" ]
    });
    test_autodetect_ndjson.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_autodetect_ndjson.step);

    // Integration test 157c: -I flag overrides file extension (JSON file forced to CSV)
    const test_override_json_to_csv = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=/tmp/sqlpipe_test_override.json
        \\printf 'name,age\nAlice,30\nBob,25' > "$tmp"
        \\result=$(./zig-out/bin/sql-pipe -I csv "$tmp" 'SELECT name FROM sqlpipe_test_override ORDER BY name')
        \\rm -f "$tmp"
        \\expected=$(printf 'Alice\nBob')
        \\[ "$result" = "$expected" ]
    });
    test_override_json_to_csv.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_override_json_to_csv.step);

    // Integration test 157d: Ambiguous .txt extension defaults to CSV
    const test_ambiguous_txt_csv = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=/tmp/sqlpipe_test_ambiguous.txt
        \\printf 'name,age\nAlice,30\nBob,25' > "$tmp"
        \\result=$(./zig-out/bin/sql-pipe "$tmp" 'SELECT name FROM sqlpipe_test_ambiguous ORDER BY name')
        \\rm -f "$tmp"
        \\expected=$(printf 'Alice\nBob')
        \\[ "$result" = "$expected" ]
    });
    test_ambiguous_txt_csv.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_ambiguous_txt_csv.step);

    // Integration test 157e: -I override with --input-format= syntax
    const test_override_long_flag = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=/tmp/sqlpipe_test_long.json
        \\printf 'name,age\nAlice,30\nBob,25' > "$tmp"
        \\result=$(./zig-out/bin/sql-pipe --input-format=csv "$tmp" 'SELECT name FROM sqlpipe_test_long ORDER BY name')
        \\rm -f "$tmp"
        \\expected=$(printf 'Alice\nBob')
        \\[ "$result" = "$expected" ]
    });
    test_override_long_flag.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_override_long_flag.step);

    // Integration test 157f: -I override with -I= syntax
    const test_override_short_eq = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=/tmp/sqlpipe_test_short.json
        \\printf 'name,age\nAlice,30\nBob,25' > "$tmp"
        \\result=$(./zig-out/bin/sql-pipe -I=csv "$tmp" 'SELECT name FROM sqlpipe_test_short ORDER BY name')
        \\rm -f "$tmp"
        \\expected=$(printf 'Alice\nBob')
        \\[ "$result" = "$expected" ]
    });
    test_override_short_eq.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_override_short_eq.step);

    // Integration test 157g: Ambiguous .txt extension with -I tsv override
    const test_ambiguous_txt_tsv = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=/tmp/sqlpipe_test_tsv.txt
        \\printf 'name\tage\nAlice\t30\nBob\t25' > "$tmp"
        \\result=$(./zig-out/bin/sql-pipe -I tsv "$tmp" 'SELECT name FROM sqlpipe_test_tsv ORDER BY name')
        \\rm -f "$tmp"
        \\expected=$(printf 'Alice\nBob')
        \\[ "$result" = "$expected" ]
    });
    test_ambiguous_txt_tsv.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_ambiguous_txt_tsv.step);

    // Integration test 157h: Auto-detect .xml extension without -I flag
    const test_autodetect_xml = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/feed.xml --xml-root channel --xml-row item 'SELECT COUNT(*) FROM feed')
        \\[ "$result" = "3" ]
    });
    test_autodetect_xml.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_autodetect_xml.step);

    // ─── Markdown output integration tests ──────────────────────────────────────

    // Integration test 158a: Basic markdown output
    const test_markdown_basic = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe -O markdown 'SELECT * FROM t ORDER BY name')
        \\echo "$result" | grep -Fq '| name' && echo "$result" | grep -Fq '| Alice' && echo "$result" | grep -q -e '---'
    });
    test_markdown_basic.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_markdown_basic.step);

    // Integration test 158b: -O md alias works
    const test_markdown_alias = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -O md 'SELECT * FROM t')
        \\echo "$result" | grep -Fq '| name' && echo "$result" | grep -Fq '| Alice'
    });
    test_markdown_alias.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_markdown_alias.step);

    // Integration test 158c: Numeric right-alignment (age column)
    const test_markdown_numeric = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,100\nBob,5\n' | ./zig-out/bin/sql-pipe -O markdown 'SELECT * FROM t ORDER BY name')
        \\echo "$result" | grep -Fq '100' && echo "$result" | grep -Fq '   5'
    });
    test_markdown_numeric.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_markdown_numeric.step);

    // Integration test 158d: NULL renders as empty cell (not the string "NULL")
    const test_markdown_null = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,\n' | ./zig-out/bin/sql-pipe -O markdown 'SELECT * FROM t ORDER BY name')
        \\echo "$result" | grep -Fq 'Bob' && echo "$result" | grep -qv 'NULL'
    });
    test_markdown_null.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_markdown_null.step);

    // Integration test 158e: Aggregation query produces valid markdown table
    const test_markdown_aggregate = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'region,amount\nEast,100\nWest,200\nEast,150\n' | ./zig-out/bin/sql-pipe -O markdown 'SELECT region, SUM(amount) as total FROM t GROUP BY region ORDER BY region')
        \\echo "$result" | grep -Fq '| region' && echo "$result" | grep -Fq '| East' && echo "$result" | grep -Fq 'West' && echo "$result" | grep -q -e '---'
    });
    test_markdown_aggregate.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_markdown_aggregate.step);

    // Integration test 158f: Markdown with empty result set (headers + separator only)
    const test_markdown_empty = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -O markdown 'SELECT * FROM t WHERE age > 100')
        \\echo "$result" | grep -Fq '|' && echo "$result" | grep -q -e '---' && ! echo "$result" | grep -q 'Alice'
    });
    test_markdown_empty.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_markdown_empty.step);

    // ─── HTML output integration tests (issue #173) ──────────────────────────────

    // Integration test 173a: Basic HTML output
    const test_html_basic = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe -O html 'SELECT * FROM t ORDER BY name')
        \\echo "$result" | grep -Fq '<table>' && echo "$result" | grep -Fq '<tbody>' && echo "$result" | grep -Fq '<tr><td>Alice</td><td>30</td></tr>' && echo "$result" | grep -Fq '</table>'
    });
    test_html_basic.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_html_basic.step);

    // Integration test 173b: HTML output with --header produces <thead>
    const test_html_header = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -O html --header 'SELECT * FROM t')
        \\echo "$result" | grep -Fq '<thead><tr><th>name</th><th>age</th></tr></thead>'
    });
    test_html_header.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_html_header.step);

    // Integration test 173c: HTML output with --html-class
    const test_html_class = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -O html --html-class 'my-table' 'SELECT * FROM t')
        \\echo "$result" | grep -Fq '<table class="my-table">'
    });
    test_html_class.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_html_class.step);

    // Integration test 173d: NULL renders as empty cell in HTML
    const test_html_null = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,\n' | ./zig-out/bin/sql-pipe -O html 'SELECT * FROM t ORDER BY name')
        \\echo "$result" | grep -Fq '<td></td>'
    });
    test_html_null.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_html_null.step);

    // Integration test 173e: HTML escaping of special characters
    const test_html_escape = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,data\nAlice,"<script>x</script>"\n' | ./zig-out/bin/sql-pipe -O html 'SELECT * FROM t')
        \\echo "$result" | grep -Fq '&lt;script&gt;'
    });
    test_html_escape.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_html_escape.step);

    // Integration test 173f: --null-value works with HTML
    const test_html_null_value = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,\n' | ./zig-out/bin/sql-pipe -O html --null-value 'N/A' 'SELECT * FROM t ORDER BY name')
        \\echo "$result" | grep -Fq '<td>N/A</td>'
    });
    test_html_null_value.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_html_null_value.step);

    // Integration test 173g: --html-class missing value exits with error
    const test_html_class_missing = b.addSystemCommand(&.{
        "bash", "-c",
        \\./zig-out/bin/sql-pipe -O html --html-class 2>&1 | grep -q 'html-class requires a value'
    });
    test_html_class_missing.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_html_class_missing.step);

    // Integration test 173h: --html-class attribute escaping
    const test_html_class_escape = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name\nAlice\n' | ./zig-out/bin/sql-pipe -O html --html-class 'a"class' 'SELECT * FROM t')
        \\echo "$result" | grep -Fq 'class="a&quot;class"'
    });
    test_html_class_escape.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_html_class_escape.step);

    // ─── SQL INSERT output integration tests (issue #174) ─────────────────────

    // Integration test 174a: Basic SQL INSERT output
    const test_sql_basic = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT * FROM t ORDER BY name')
        \\echo "$result" | grep -Fq 'INSERT INTO "t" ("name", "age") VALUES ('"'"'Alice'"'"', 30);' && \
        \\echo "$result" | grep -Fq 'INSERT INTO "t" ("name", "age") VALUES ('"'"'Bob'"'"', 25);'
    });
    test_sql_basic.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sql_basic.step);

    // Integration test 174b: --sql-table flag with custom table name
    const test_sql_custom_table = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name\nAlice\n' | ./zig-out/bin/sql-pipe -O sql --sql-table users 'SELECT * FROM t')
        \\echo "$result" | grep -Fq 'INSERT INTO "users"'
    });
    test_sql_custom_table.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sql_custom_table.step);

    // Integration test 174c: String escaping (single quotes doubled)
    const test_sql_escaping = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name\nO'"'"'Brien\nIt'"'"'s great\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT * FROM t')
        \\echo "$result" | grep -Fq "VALUES ('O''Brien');" && \
        \\echo "$result" | grep -Fq "VALUES ('It''s great');"
    });
    test_sql_escaping.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sql_escaping.step);

    // Integration test 174d: NULL values rendered as NULL (unquoted)
    const test_sql_null = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\nBob,\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT * FROM t ORDER BY name')
        \\echo "$result" | grep -Fq 'NULL' && echo "$result" | grep -vq "'NULL'"
    });
    test_sql_null.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sql_null.step);

    // Integration test 174e: Numeric values unquoted
    const test_sql_numeric = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'n\n42\n-7\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT * FROM t')
        \\echo "$result" | grep -Fq "(42);" && echo "$result" | grep -Fq "(-7);"
    });
    test_sql_numeric.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sql_numeric.step);

    // Integration test 174f: Float value (non-trunc → with decimal, trunc → integer)
    const test_sql_float = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,score\nAlice,3.14\nBob,30.0\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT * FROM t ORDER BY name')
        \\echo "$result" | grep -Fq "3.14)" && echo "$result" | grep -Fq " 30);" && echo "$result" | grep -vq "30.0"
    });
    test_sql_float.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sql_float.step);

    // Integration test 174g: Empty result set
    const test_sql_empty = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT * FROM t WHERE age > 100')
        \\test -z "$result"
    });
    test_sql_empty.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sql_empty.step);

    // Integration test 174h: Column name with special characters (quoted identifier)
    const test_sql_quoted_col = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT 1 AS "my col", 2 AS "order"')
        \\echo "$result" | grep -Fq '"my col"' && echo "$result" | grep -Fq '"order"'
    });
    test_sql_quoted_col.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sql_quoted_col.step);

    // Integration test 174i: Table name with spaces (output should quote it)
    const test_sql_quoted_table = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name\nAlice\n' | ./zig-out/bin/sql-pipe -O sql --sql-table 'my table' 'SELECT * FROM t')
        \\echo "$result" | grep -Fq '"my table"'
    });
    test_sql_quoted_table.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sql_quoted_table.step);

    // Integration test 174j: BLOB values rendered as X'...' hex
    const test_sql_blob = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name\nignored\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT x'"'"'0001FF'"'"' AS data FROM t')
        \\echo "$result" | grep -Fq "VALUES (X'0001FF');"
    });
    test_sql_blob.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sql_blob.step);

    // Integration test 174k: empty BLOB renders as X''
    const test_sql_blob_empty = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name\nignored\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT x'"'"''"'"' AS data FROM t')
        \\echo "$result" | grep -Fq "VALUES (X'');"
    });
    test_sql_blob_empty.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_sql_blob_empty.step);

    // ─── Fixture-based integration tests ─────────────────────────────────────
    // These tests use sample files committed in tests/fixtures/ to exercise
    // the binary end-to-end with realistic data across all supported formats.

    const fixture_test_step = b.step("fixture-test", "Run fixture-based integration tests");
    fixture_test_step.dependOn(b.getInstallStep());
    test_step.dependOn(fixture_test_step);

    // Fixture test 1: CSV file argument — basic query
    const fixture_csv_basic = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/orders.csv 'SELECT product, SUM(amount) FROM orders GROUP BY product ORDER BY product')
        \\expected=$(printf 'Doohickey,200.0\nGadget,125.5\nThingamajig,300.0\nWidget,345.25')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_csv_basic.step);

    // Fixture test 2: CSV file argument — type inference (amount is REAL, date is DATE)
    const fixture_csv_types = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/orders.csv 'SELECT COUNT(*), SUM(amount) FROM orders WHERE amount > 100')
        \\[ "$result" = "4,770.0" ]
    });
    fixture_test_step.dependOn(&fixture_csv_types.step);

    // Fixture test 3: CSV file argument — date column works with SQLite date functions
    const fixture_csv_dates = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/orders.csv 'SELECT strftime("%Y", date) AS year, SUM(amount) FROM orders GROUP BY year ORDER BY year')
        \\expected=$(printf '2024,970.75')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_csv_dates.step);

    // Fixture test 4: Multi-file CSV join (orders + customers)
    const fixture_csv_join = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/orders.csv tests/fixtures/customers.csv \
        \\    'SELECT c.name, c.region, SUM(o.amount) as total FROM orders o JOIN customers c ON o.customer_id = c.id GROUP BY c.name ORDER BY total DESC')
        \\expected=$(printf 'Alice,East,395.0\nBob,West,380.5\nCarol,East,195.25')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_csv_join.step);

    // Fixture test 5: CSV file via stdin (piped)
    const fixture_csv_stdin = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(cat tests/fixtures/orders.csv | ./zig-out/bin/sql-pipe 'SELECT DISTINCT product FROM t ORDER BY product')
        \\expected=$(printf 'Doohickey\nGadget\nThingamajig\nWidget')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_csv_stdin.step);

    // Fixture test 6: JSON file argument — auto-detected from .json extension
    const fixture_json_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/products.json 'SELECT name, price FROM products ORDER BY CAST(price AS REAL) DESC')
        \\expected=$(printf 'Thingamajig,60.0\nDoohickey,50.0\nGadget,40.25\nWidget,25.0')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_json_file.step);

    // Fixture test 7: JSON file — filter and aggregate
    const fixture_json_filter = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/products.json 'SELECT category, COUNT(*) FROM products GROUP BY category ORDER BY category')
        \\expected=$(printf 'electronics,2\nhardware,2')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_json_filter.step);

    // Fixture test 8: JSON file via stdin
    const fixture_json_stdin = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(cat tests/fixtures/products.json | ./zig-out/bin/sql-pipe -I json 'SELECT name FROM t WHERE CAST(stock AS INTEGER) > 0 ORDER BY name')
        \\expected=$(printf 'Doohickey\nGadget\nWidget')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_json_stdin.step);

    // Fixture test 9: NDJSON file argument — auto-detected from .ndjson extension
    const fixture_ndjson_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/events.ndjson 'SELECT event, COUNT(*) FROM events GROUP BY event ORDER BY event')
        \\expected=$(printf 'login,2\nlogout,1\npurchase,2')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_ndjson_file.step);

    // Fixture test 10: NDJSON file — user activity summary
    const fixture_ndjson_user = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/events.ndjson 'SELECT user, COUNT(*) as n FROM events GROUP BY user ORDER BY n DESC, user')
        \\expected=$(printf 'alice,3\nbob,1\ncarol,1')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_ndjson_user.step);

    // Fixture test 11: XML file argument — auto-detected from .xml extension, with --xml-root/--xml-row
    const fixture_xml_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/feed.xml -I xml --xml-root channel --xml-row item 'SELECT author, title FROM feed ORDER BY author')
        \\expected=$(printf 'Alice,First Post\nBob,Second Post\nCarol,Third Post')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_xml_file.step);

    // Fixture test 12: XML file — aggregate views
    const fixture_xml_aggregate = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/feed.xml -I xml --xml-root channel --xml-row item 'SELECT SUM(CAST(views AS INTEGER)) FROM feed')
        \\[ "$result" = "430" ]
    });
    fixture_test_step.dependOn(&fixture_xml_aggregate.step);

    // Fixture test 13: XML file via stdin
    const fixture_xml_stdin = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(cat tests/fixtures/feed.xml | ./zig-out/bin/sql-pipe -I xml --xml-root channel --xml-row item 'SELECT title FROM t WHERE CAST(views AS INTEGER) > 100 ORDER BY title')
        \\expected=$(printf 'First Post\nThird Post')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_xml_stdin.step);

    // Fixture test 13: Mixed format — CSV file + JSON file join (via shared column)
    // orders.csv has "product" column, products.json has "name" column
    const fixture_mixed_join = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/orders.csv tests/fixtures/products.json \
        \\    'SELECT o.product, p.category, SUM(o.amount) FROM orders o JOIN products p ON o.product = p.name GROUP BY o.product ORDER BY o.product' 2>/dev/null)
        \\expected=$(printf 'Doohickey,hardware,200.0\nGadget,electronics,125.5\nThingamajig,electronics,300.0\nWidget,hardware,345.25')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_mixed_join.step);

    // Fixture test 14: CSV file + NDJSON file mix (auto-detected from extensions)
    const fixture_csv_ndjson_mix = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/events.ndjson tests/fixtures/customers.csv \
        \\    'SELECT c.name, e.event FROM events e JOIN customers c ON LOWER(e.user) = LOWER(c.name) ORDER BY c.name, e.event')
        \\expected=$(printf 'Alice,login\nAlice,logout\nAlice,purchase\nBob,purchase\nCarol,login')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_csv_ndjson_mix.step);

    // Fixture test 15: --columns with fixture file (via stdin)
    const fixture_columns = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(cat tests/fixtures/orders.csv | ./zig-out/bin/sql-pipe --columns)
        \\expected=$(printf 'id\ncustomer_id\nproduct\namount\ndate')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_columns.step);

    // Fixture test 16: --validate with fixture file (via stdin)
    const fixture_validate = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(cat tests/fixtures/orders.csv | ./zig-out/bin/sql-pipe --validate)
        \\echo "$result" | grep -q 'OK: 7 rows, 5 columns'
    });
    fixture_test_step.dependOn(&fixture_validate.step);

    // Fixture test 17: --sample with fixture file (via stdin)
    const fixture_sample = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(cat tests/fixtures/orders.csv | ./zig-out/bin/sql-pipe --sample 2 2>/dev/null)
        \\expected=$(printf 'id,customer_id,product,amount,date\n1,1,Widget,150.00,2024-01-15\n2,2,Gadget,80.50,2024-02-20')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_sample.step);

    // Fixture test 18: --output with fixture file
    const fixture_output = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=$(mktemp)
        \\./zig-out/bin/sql-pipe tests/fixtures/orders.csv --output "$tmp" 'SELECT COUNT(*) FROM orders'
        \\result=$(cat "$tmp")
        \\rm -f "$tmp"
        \\[ "$result" = "7" ]
    });
    fixture_test_step.dependOn(&fixture_output.step);

    // Fixture test 19: JSON output from CSV fixture
    const fixture_json_output = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/customers.csv --json 'SELECT name, region FROM customers ORDER BY name')
        \\expected='[{"name":"Alice","region":"East"},{"name":"Bob","region":"West"},{"name":"Carol","region":"East"}]'
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_json_output.step);

    // Fixture test 20: --header with fixture file
    const fixture_header = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/customers.csv --header 'SELECT name FROM customers ORDER BY name')
        \\expected=$(printf 'name\nAlice\nBob\nCarol')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_header.step);

    // Fixture test 21: --columns with file argument
    const fixture_columns_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/orders.csv --columns)
        \\expected=$(printf 'id\ncustomer_id\nproduct\namount\ndate')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_columns_file.step);

    // Fixture test 22: --validate with file argument
    const fixture_validate_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/orders.csv --validate)
        \\echo "$result" | grep -q 'OK: 7 rows, 5 columns'
    });
    fixture_test_step.dependOn(&fixture_validate_file.step);

    // Fixture test 23: --sample with file argument
    const fixture_sample_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/orders.csv --sample 2 2>/dev/null)
        \\expected=$(printf 'id,customer_id,product,amount,date\n1,1,Widget,150.00,2024-01-15\n2,2,Gadget,80.50,2024-02-20')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_sample_file.step);

    // Fixture test 168a: YAML file argument — auto-detected from .yaml extension
    // Note: YAML preserves original number formatting (e.g., 25.00 stays 25.00)
    const fixture_yaml_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/users.yaml 'SELECT name, price FROM users ORDER BY CAST(price AS REAL) DESC')
        \\expected=$(printf 'Thingamajig,60.00\nDoohickey,50.00\nGadget,40.25\nWidget,25.00')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_yaml_file.step);

    // Fixture test 168b: YAML file argument — .yml extension alias
    const fixture_yaml_yml_alias = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/users.yml 'SELECT name FROM users WHERE category = "hardware" ORDER BY name')
        \\expected=$(printf 'Doohickey\nWidget')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_yaml_yml_alias.step);

    // Fixture test 168c: YAML file via stdin with -I yaml
    const fixture_yaml_stdin = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(cat tests/fixtures/users.yaml | ./zig-out/bin/sql-pipe -I yaml 'SELECT name FROM t WHERE CAST(stock AS INTEGER) > 0 ORDER BY name')
        \\expected=$(printf 'Doohickey\nGadget\nWidget')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_yaml_stdin.step);

    // Fixture test 168d: YAML file — filter and aggregate
    const fixture_yaml_aggregate = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/users.yaml 'SELECT category, COUNT(*) FROM users GROUP BY category ORDER BY category')
        \\expected=$(printf 'electronics,2\nhardware,2')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_yaml_aggregate.step);

    // Fixture test 168e: YAML comments are transparent
    const fixture_yaml_comments = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf -- '# This is a comment\n# Another comment\n- name: Alice\n  age: 30\n# Mid comment\n- name: Bob\n  age: 25\n' \
        \\    | ./zig-out/bin/sql-pipe -I yaml 'SELECT name FROM t ORDER BY name')
        \\expected=$(printf 'Alice\nBob')
        \\[ "$result" = "$expected" ]
    });
    fixture_test_step.dependOn(&fixture_yaml_comments.step);

    // Fixture test 168f: Malformed YAML — error exit 2 with line number
    const fixture_yaml_malformed = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf -- '- name: Alice\n\tbad: indent\n' | ./zig-out/bin/sql-pipe -I yaml 'SELECT 1' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'YAML parse error at line' && echo "$msg" | grep -q 'EXIT:2'
    });
    fixture_test_step.dependOn(&fixture_yaml_malformed.step);

    // Fixture test 168g: Empty YAML input — graceful (returns 0, no crash)
    const fixture_yaml_empty = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe -I yaml 'SELECT 1 AS one' < /dev/null 2>/dev/null)
        \\[ "$result" = "1" ]
    });
    fixture_test_step.dependOn(&fixture_yaml_empty.step);

    // Fixture test 168h: Multi-document YAML stream — error exit 2
    const fixture_yaml_multidoc = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf -- '- name: Alice\n---\n- name: Bob\n' | ./zig-out/bin/sql-pipe -I yaml 'SELECT 1' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'multiple documents not supported' && echo "$msg" | grep -q 'EXIT:2'
    });
    fixture_test_step.dependOn(&fixture_yaml_multidoc.step);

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

    // ─── --stats / --profile integration tests ──────────────────────────

    // Integration test: --stats on basic CSV with mixed types
    const test_stats_basic = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,amount,region\n1,100,east\n2,200,west\n3,300,north\n' | ./zig-out/bin/sql-pipe --stats 2>/dev/null)
        \\echo "$result" | grep -q 'id' && echo "$result" | grep -q 'INTEGER' && echo "$result" | grep -q 'region.*TEXT'
    });
    test_stats_basic.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_stats_basic.step);

    // Integration test: --stats ignores --max-rows (regression test for PR 213)
    // Should show stats for all 5 rows even with --max-rows 2
    const test_stats_ignores_max_rows = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,val\n1,10\n2,20\n3,30\n4,40\n5,50\n' | ./zig-out/bin/sql-pipe --stats --max-rows 2 2>/dev/null)
        \\echo "$result" | grep -q '5' && echo "$result" | grep -q '30'
    });
    test_stats_ignores_max_rows.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_stats_ignores_max_rows.step);

    // Integration test: --profile alias works
    const test_stats_alias = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,score\nAlice,95.5\nBob,87.3\n' | ./zig-out/bin/sql-pipe --profile 2>/dev/null)
        \\echo "$result" | grep -q 'Alice' && echo "$result" | grep -q '91.4'
    });
    test_stats_alias.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_stats_alias.step);

    // ponytail: --stats --columns/--validate/--sample all map to --inspect, last wins, no error
    // The following tests check --stats + query/output which still error

    // Integration test: --stats cannot be combined with query argument (-f)
    const test_stats_with_query = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --stats -f /dev/null 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: --inspect cannot be combined with a query argument' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_stats_with_query.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_stats_with_query.step);

    // Integration test: --stats cannot be combined with --output
    const test_stats_with_output = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --stats --output /tmp/sp_test_out.csv 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: --inspect cannot be combined with --output' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_stats_with_output.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_stats_with_output.step);

    // Integration test: --stats on TSV input
    const test_stats_tsv = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name\tage\nAlice\t30\nBob\t25\n' | ./zig-out/bin/sql-pipe -I tsv --stats 2>/dev/null)
        \\echo "$result" | grep -q 'Alice' && echo "$result" | grep -q '25'
    });
    test_stats_tsv.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_stats_tsv.step);

    // Integration test: --stats on JSON input (all TEXT columns)
    const test_stats_json = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf '[{"id":1,"val":10},{"id":2,"val":20}]' | ./zig-out/bin/sql-pipe -I json --stats 2>/dev/null)
        \\echo "$result" | grep -q 'TEXT' && echo "$result" | grep -q '10'
    });
    test_stats_json.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_stats_json.step);

    // Integration test: --stats with REAL columns
    const test_stats_real = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'item,price\nA,9.99\nB,3.00\nC,12.50\n' | ./zig-out/bin/sql-pipe --stats 2>/dev/null)
        \\echo "$result" | grep -q 'REAL' && echo "$result" | grep -q '8.49666'
    });
    test_stats_real.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_stats_real.step);

    // Integration test: --stats with no-type-inference (all TEXT)
    const test_stats_no_infer = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'id,val\n1,10\n2,20\n' | ./zig-out/bin/sql-pipe --stats --no-type-inference 2>/dev/null)
        \\echo "$result" | grep -q 'TEXT' && echo "$result" | grep -qv 'INTEGER'
    });
    test_stats_no_infer.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_stats_no_infer.step);

    // Integration test: --stats with custom delimiter
    const test_stats_delimiter = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'a|b\n1|2\n3|4\n' | ./zig-out/bin/sql-pipe --stats -d '|' 2>/dev/null)
        \\echo "$result" | grep -q 'INTEGER' && echo "$result" | grep -q '2.0'
    });
    test_stats_delimiter.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_stats_delimiter.step);

    // ─── --null-value integration tests (issue #170) ─────────────────────────

    // Integration test 170a: CSV output respects --null-value 'N/A'
    const test_null_value_csv = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,score\nAlice,30\nBob,\nCarol,35\n' \
        \\    | ./zig-out/bin/sql-pipe --null-value 'N/A' 'SELECT name, score FROM t ORDER BY name')
        \\expected=$(printf 'Alice,30\nBob,N/A\nCarol,35')
        \\[ "$result" = "$expected" ]
    });
    test_null_value_csv.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_null_value_csv.step);

    // Integration test 170b: CSV output respects --null-value '' (explicit empty string)
    const test_null_value_csv_empty = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,score\nAlice,30\nBob,\n' \
        \\    | ./zig-out/bin/sql-pipe --null-value '' 'SELECT name, score FROM t ORDER BY name')
        \\expected=$(printf 'Alice,30\nBob,')
        \\[ "$result" = "$expected" ]
    });
    test_null_value_csv_empty.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_null_value_csv_empty.step);

    // Integration test 170c: CSV default unchanged when no flag (still "NULL")
    const test_null_value_csv_default = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,score\nAlice,30\nBob,\n' \
        \\    | ./zig-out/bin/sql-pipe 'SELECT name, score FROM t ORDER BY name')
        \\expected=$(printf 'Alice,30\nBob,NULL')
        \\[ "$result" = "$expected" ]
    });
    test_null_value_csv_default.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_null_value_csv_default.step);

    // Integration test 170d: TSV output respects --null-value '-'
    const test_null_value_tsv = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,score\nAlice,30\nBob,\n' \
        \\    | ./zig-out/bin/sql-pipe -O tsv --null-value '-' 'SELECT name, score FROM t ORDER BY name')
        \\expected=$(printf 'Alice\t30\nBob\t-')
        \\[ "$result" = "$expected" ]
    });
    test_null_value_tsv.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_null_value_tsv.step);

    // Integration test 170e: JSON ignores --null-value (still outputs JSON null)
    const test_null_value_json_ignored = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,score\nAlice,30\nBob,\n' \
        \\    | ./zig-out/bin/sql-pipe --json --null-value 'N/A' 'SELECT name, score FROM t ORDER BY name')
        \\expected=$(printf '[{"name":"Alice","score":30},{"name":"Bob","score":null}]')
        \\[ "$result" = "$expected" ]
    });
    test_null_value_json_ignored.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_null_value_json_ignored.step);

    // Integration test 170f: NDJSON ignores --null-value (still outputs JSON null)
    const test_null_value_ndjson_ignored = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,score\nAlice,30\nBob,\n' \
        \\    | ./zig-out/bin/sql-pipe -O ndjson --null-value 'N/A' 'SELECT name, score FROM t ORDER BY name')
        \\expected=$(printf '{"name":"Alice","score":30}\n{"name":"Bob","score":null}')
        \\[ "$result" = "$expected" ]
    });
    test_null_value_ndjson_ignored.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_null_value_ndjson_ignored.step);

    // Integration test 170g: XML output respects --null-value 'N/A'
    const test_null_value_xml = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,score\nAlice,30\nBob,\n' \
        \\    | ./zig-out/bin/sql-pipe -O xml --null-value 'N/A' 'SELECT name, score FROM t ORDER BY name')
        \\echo "$result" | grep -q '<score>N/A</score>'
    });
    test_null_value_xml.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_null_value_xml.step);

    // Integration test 170h: XML default null renders empty element
    const test_null_value_xml_default = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,score\nAlice,30\nBob,\n' \
        \\    | ./zig-out/bin/sql-pipe -O xml 'SELECT name, score FROM t ORDER BY name')
        \\echo "$result" | grep -q '<score></score>'
    });
    test_null_value_xml_default.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_null_value_xml_default.step);

    // Integration test 170i: --null-value with --help includes flag in output
    const test_null_value_help = b.addSystemCommand(&.{
        "bash", "-c",
        \\./zig-out/bin/sql-pipe --help 2>&1 >/dev/null | grep -q -e '--null-value'
    });
    test_null_value_help.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_null_value_help.step);

    // Integration test 170j: --null-value without value exits 1
    const test_null_value_missing = b.addSystemCommand(&.{
        "bash", "-c",
        \\./zig-out/bin/sql-pipe --null-value 2>&1 >/dev/null; test $? -eq 1
    });
    test_null_value_missing.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_null_value_missing.step);

    // Integration test 170k: table output respects --null-value
    const test_null_value_table = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,score\nAlice,30\nBob,\n' | ./zig-out/bin/sql-pipe --table --null-value 'N/A' 'SELECT name, score FROM t ORDER BY name')
        \\echo "$result" | grep -q 'N/A'
    });
    test_null_value_table.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_null_value_table.step);

    // Integration test 170l: markdown output respects --null-value (non-numeric column)
    const test_null_value_markdown = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,note\nAlice,good\nBob,\n' | ./zig-out/bin/sql-pipe -O markdown --null-value 'MISSING' 'SELECT name, note FROM t ORDER BY name')
        \\echo "$result" | grep -q 'MISSING'
    });
    test_null_value_markdown.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_null_value_markdown.step);

    // ─── --explain integration tests ─────────────────────────────────────

    // Integration test: --explain basic — prints plan to stderr, results to stdout, exit 0
    const test_explain_basic = b.addSystemCommand(&.{
        "bash", "-c",
        \\data='a,b\n1,2\n3,4\n'
        \\stderr=$(printf "$data" | ./zig-out/bin/sql-pipe --explain 'SELECT * FROM t' 2>&1 >/dev/null)
        \\echo "$stderr" | grep -q 'QUERY PLAN:' || exit 1
        \\stdout=$(printf "$data" | ./zig-out/bin/sql-pipe --explain 'SELECT * FROM t' 2>/dev/null)
        \\[ "$stdout" = "$(printf '1,2\n3,4')" ] || exit 1
    });
    test_explain_basic.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_explain_basic.step);

    // Integration test: --explain stdout not contaminated with "QUERY PLAN:"
    const test_explain_stdout_clean = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --explain 'SELECT * FROM t' 2>/dev/null | grep -c 'QUERY' || true)
        \\[ "$result" = "0" ]
    });
    test_explain_stdout_clean.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_explain_stdout_clean.step);

    // Integration test: --explain exit code 0 on success
    const test_explain_exit_0 = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --explain 'SELECT * FROM t' >/dev/null 2>&1
        \\[ $? -eq 0 ]
    });
    test_explain_exit_0.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_explain_exit_0.step);

    // Integration test: --explain + --inspect modes → error exit 1
    // (old --columns/--validate/--sample/--stats/--schema flags)
    const test_explain_with_columns = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --explain --columns 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: --inspect cannot be combined with --explain' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_explain_with_columns.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_explain_with_columns.step);

    const test_explain_with_validate = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --explain --validate 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: --inspect cannot be combined with --explain' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_explain_with_validate.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_explain_with_validate.step);

    const test_explain_with_sample = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --explain --sample 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: --inspect cannot be combined with --explain' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_explain_with_sample.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_explain_with_sample.step);

    const test_explain_with_stats = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --explain --stats 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: --inspect cannot be combined with --explain' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_explain_with_stats.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_explain_with_stats.step);

    // Integration test: --explain + --output → error exit 1 (explain non-inspect path)
    const test_explain_with_output = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --explain --output /tmp/sp_test_out.csv 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: --explain cannot be combined with --output' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_explain_with_output.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_explain_with_output.step);

    // Integration test: --help contains --explain
    const test_explain_help = b.addSystemCommand(&.{
        "bash", "-c",
        \\./zig-out/bin/sql-pipe --help 2>&1 >/dev/null | grep -q -- '--explain'
    });
    test_explain_help.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_explain_help.step);

    // Integration test: --explain with nonexistent table → exit 3
    const test_explain_nonexistent = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --explain 'SELECT * FROM nonexistent' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'error: no such table' && echo "$msg" | grep -q 'EXIT:3'
    });
    test_explain_nonexistent.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_explain_nonexistent.step);

    // Integration test: --explain with -f/--file query
    const test_explain_query_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=$(mktemp)
        \\printf 'SELECT * FROM t' > "$tmp"
        \\result=$(printf 'x\n1\n2\n' | ./zig-out/bin/sql-pipe -f "$tmp" --explain 2>/dev/null)
        \\rm -f "$tmp"
        \\[ "$result" = "$(printf '1\n2')" ]
    });
    test_explain_query_file.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_explain_query_file.step);

    // Integration test: --explain with empty stdin (< /dev/null) — no crash
    const test_explain_empty_stdin = b.addSystemCommand(&.{
        "bash", "-c",
        \\./zig-out/bin/sql-pipe --explain 'SELECT 1' < /dev/null >/dev/null 2>&1
        \\[ $? -eq 0 ]
    });
    test_explain_empty_stdin.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_explain_empty_stdin.step);

    // ─── --completions integration tests (issue #175) ────────────────────────────

    // Integration test 175a: --completions bash generates valid output (contains compete)
    const test_completions_bash = b.addSystemCommand(&.{
        "bash", "-c",
        \\./zig-out/bin/sql-pipe --completions bash | grep -q 'complete -F _sql-pipe sql-pipe'
    });
    test_completions_bash.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_completions_bash.step);

    // Integration test 175b: --completions zsh generates valid output (contains #compdef)
    const test_completions_zsh = b.addSystemCommand(&.{
        "bash", "-c",
        \\./zig-out/bin/sql-pipe --completions zsh | grep -q '#compdef sql-pipe'
    });
    test_completions_zsh.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_completions_zsh.step);

    // Integration test 175c: --completions fish generates valid output (contains complete -c)
    const test_completions_fish = b.addSystemCommand(&.{
        "bash", "-c",
        \\./zig-out/bin/sql-pipe --completions fish | grep -q 'complete -c sql-pipe'
    });
    test_completions_fish.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_completions_fish.step);

    // Integration test 175d: --completions with unknown shell exits 1
    const test_completions_invalid = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(./zig-out/bin/sql-pipe --completions invalid 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'unknown shell' && echo "$msg" | grep -q 'EXIT:1'
    });
    test_completions_invalid.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_completions_invalid.step);

    // Integration test 175e: --completions without value exits 1
    const test_completions_missing = b.addSystemCommand(&.{
        "bash", "-c",
        \\./zig-out/bin/sql-pipe --completions 2>&1 >/dev/null; test $? -eq 1
    });
    test_completions_missing.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_completions_missing.step);

    // Integration test 175f: --completions=zsh (equals syntax) works
    const test_completions_equals = b.addSystemCommand(&.{
        "bash", "-c",
        \\./zig-out/bin/sql-pipe --completions=zsh | grep -q '_sql-pipe'
    });
    test_completions_equals.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_completions_equals.step);

    // Integration test 175g: --help contains --completions
    const test_completions_help = b.addSystemCommand(&.{
        "bash", "-c",
        \\./zig-out/bin/sql-pipe --help 2>&1 >/dev/null | grep -q -- '--completions'
    });
    test_completions_help.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_completions_help.step);

    // Integration test 175h: Bash completion script has valid syntax
    const test_completions_bash_syntax = b.addSystemCommand(&.{
        "bash", "-c",
        \\script=$(./zig-out/bin/sql-pipe --completions bash)
        \\# Define _init_completion stub and check syntax with bash -n
        \\stub='_init_completion() { :; }; complete -F _sql-pipe sql-pipe; '"$script"';'
        \\echo "$stub" | bash -n 2>&1 || exit 1
    });
    test_completions_bash_syntax.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_completions_bash_syntax.step);

    // Integration test 175i: Zsh completion script has valid syntax and the
    // -p/--param option brace-expands into real spec words (skip if zsh not available)
    const test_completions_zsh_syntax = b.addSystemCommand(&.{
        "bash", "-c",
        \\set -euo pipefail
        \\script=$(./zig-out/bin/sql-pipe --completions zsh)
        \\if command -v zsh >/dev/null 2>&1; then
        \\  echo "$script" | zsh -n 2>&1 || exit 1
        \\  # Stub _arguments so sourcing the script prints the spec words it passes
        \\  tmp=$(mktemp -d)
        \\  { echo '_arguments() { print -rl -- "$@"; }'; echo "$script"; } > "$tmp/comp.zsh"
        \\  expanded=$(zsh -f -c "source '$tmp/comp.zsh'" 2>/dev/null)
        \\  rm -rf "$tmp"
        \\  echo "$expanded" | grep -q -- '^\*-p+\['
        \\  echo "$expanded" | grep -q -- '^\*--param=\['
        \\  ! echo "$expanded" | grep -q -- '{-p+,--param=}'
        \\fi
    });
    test_completions_zsh_syntax.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_completions_zsh_syntax.step);

    // Integration test 175j: Fish completion script has valid syntax (skip if fish not available)
    const test_completions_fish_syntax = b.addSystemCommand(&.{
        "bash", "-c",
        \\script=$(./zig-out/bin/sql-pipe --completions fish)
        \\if command -v fish >/dev/null 2>&1; then
        \\  echo "$script" | fish --no-execute 2>&1 || exit 1
        \\fi
    });
    test_completions_fish_syntax.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_completions_fish_syntax.step);

    // Integration test 176: math functions — sqrt() works (SQLITE_ENABLE_MATH_FUNCTIONS)
    const test_math_sqrt = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'x\n1\n' | ./zig-out/bin/sql-pipe 'SELECT sqrt(4)' | diff - <(printf '2.0\n')
    });
    test_math_sqrt.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_math_sqrt.step);

    // Integration test 177: empty input emits warning to stderr
    const test_empty_input_warning = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(./zig-out/bin/sql-pipe 'SELECT * FROM t' < /dev/null 2>&1 >/dev/null; echo "EXIT:$?") && echo "$msg" | grep -q 'warning: no rows loaded'
    });
    test_empty_input_warning.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_empty_input_warning.step);

    // Integration test 178: --no-stdin skips stdin, standalone query works
    const test_no_stdin = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'name\nAlice\n' | ./zig-out/bin/sql-pipe --no-stdin 'SELECT 1' | diff - <(printf '1\n')
    });
    test_no_stdin.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_no_stdin.step);

    // Integration test 178b: --no-stdin rejects inspect modes with no other input source
    const test_no_stdin_inspect_requires_source = b.addSystemCommand(&.{
        "bash", "-c",
        \\for mode in columns validate sample stats schema; do
        \\  msg=$(printf 'a,b\\n1,2\\n' | ./zig-out/bin/sql-pipe --inspect "$mode" --no-stdin 2>&1 >/dev/null; echo "EXIT:$?")
        \\  echo "$msg" | grep -q -- '--inspect requires an input source when --no-stdin is set' || exit 1
        \\  echo "$msg" | grep -q 'EXIT:1' || exit 1
        \\done
    });
    test_no_stdin_inspect_requires_source.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_no_stdin_inspect_requires_source.step);

    // Integration test 178c: --inspect stats --no-stdin ignores piped stdin when a file is present
    const test_no_stdin_inspect_stats_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'piped_col\\n999\\n' | ./zig-out/bin/sql-pipe --inspect stats --no-stdin tests/fixtures/customers.csv 2>/dev/null)
        \\echo "$result" | grep -q 'id' && ! echo "$result" | grep -q 'piped_col'
    });
    test_no_stdin_inspect_stats_file.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_no_stdin_inspect_stats_file.step);

    // Integration test 178d: --inspect schema --no-stdin ignores piped stdin when a file is present
    const test_no_stdin_inspect_schema_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'piped_col\\n999\\n' | ./zig-out/bin/sql-pipe --inspect schema --no-stdin tests/fixtures/customers.csv 2>/dev/null)
        \\echo "$result" | grep -q 'CREATE TABLE "customers"' && ! echo "$result" | grep -q 'CREATE TABLE "stdin"' && ! echo "$result" | grep -q 'piped_col'
    });
    test_no_stdin_inspect_schema_file.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_no_stdin_inspect_schema_file.step);

    // Integration test 179: --validate reports mismatched column counts
    const test_validate_ragged = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'a,b,c\n1,2,3\n4,5\n6,7,8\n' | ./zig-out/bin/sql-pipe --validate 2>&1) && echo "$msg" | grep -q 'warning:.*mismatched column counts'
    });
    test_validate_ragged.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_validate_ragged.step);

    // Integration test 180: leading-zero integers inferred as TEXT, not INTEGER
    const test_leading_zero_text = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'code,val\n007,1\n008,2\n' | ./zig-out/bin/sql-pipe 'SELECT typeof(code), code FROM t' | diff - <(printf 'text,007\ntext,008\n')
    });
    test_leading_zero_text.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_leading_zero_text.step);

    // Integration test 181: standalone query on TTY does NOT emit empty-input warning
    const test_no_false_warning = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(./zig-out/bin/sql-pipe --no-stdin 'SELECT 1' 2>&1 >/dev/null) && echo "$msg" | grep -q 'warning: no rows loaded' && exit 1 || exit 0
    });
    test_no_false_warning.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_no_false_warning.step);

    // Integration test 182: --save creates a valid SQLite file (check magic header)
    const test_save_creates_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=$(mktemp)
        \\printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --save "$tmp" 'SELECT 1'
        \\[ "$(head -c 15 "$tmp")" = "SQLite format 3" ]
        \\rm -f "$tmp"
    });
    test_save_creates_file.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_save_creates_file.step);

    // Integration test 183: -S alias works same as --save
    const test_save_short_alias = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=$(mktemp)
        \\printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -S "$tmp" 'SELECT 1'
        \\[ "$(head -c 15 "$tmp")" = "SQLite format 3" ]
        \\rm -f "$tmp"
    });
    test_save_short_alias.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_save_short_alias.step);

    // Integration test 184: default :memory: creates no file
    const test_save_no_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp="/tmp/sql-pipe-test-184-$$.db"
        \\rm -f "$tmp"
        \\printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe 'SELECT 1' >/dev/null
        \\! [ -f "$tmp" ]
    });
    test_save_no_file.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_save_no_file.step);

    // Integration test 185: persisted DB is queryable by external sqlite3 (skip if not available)
    const test_save_queryable = b.addSystemCommand(&.{
        "bash", "-c",
        \\command -v sqlite3 >/dev/null 2>&1 || { echo "sqlite3 not available; skip"; exit 0; }
        \\tmp=$(mktemp)
        \\printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --save "$tmp" 'SELECT 1'
        \\result=$(sqlite3 "$tmp" 'SELECT name FROM t ORDER BY name')
        \\[ "$result" = "$(printf 'Alice\nBob')" ]
        \\rm -f "$tmp"
    });
    test_save_queryable.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_save_queryable.step);

    // Integration test 186: --save + --disk errors with exit 1
    const test_save_disk_error = b.addSystemCommand(&.{
        "bash", "-c",
        \\! printf 'name\nX\n' | ./zig-out/bin/sql-pipe --save "$(mktemp -u)" --disk 'SELECT 1' >/dev/null 2>/dev/null
    });
    test_save_disk_error.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_save_disk_error.step);

    // Integration test 187: --save + --columns errors with exit 1 (SaveIncompatibleMode)
    const test_save_columns_error = b.addSystemCommand(&.{
        "bash", "-c",
        \\! printf 'a\n1\n' | ./zig-out/bin/sql-pipe --save "$(mktemp -u)" --columns >/dev/null 2>/dev/null
    });
    test_save_columns_error.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_save_columns_error.step);

    // Integration test 188: --save with empty path errors (InvalidSavePath)
    const test_save_empty_path = b.addSystemCommand(&.{
        "bash", "-c",
        \\! ./zig-out/bin/sql-pipe --save "" 'SELECT 1' >/dev/null 2>/dev/null
    });
    test_save_empty_path.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_save_empty_path.step);

    // Integration test 189: --save=path form works
    const test_save_equals_form = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=$(mktemp)
        \\printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --save="$tmp" 'SELECT 1'
        \\[ "$(head -c 15 "$tmp")" = "SQLite format 3" ]
        \\rm -f "$tmp"
    });
    test_save_equals_form.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_save_equals_form.step);

    // Integration test 190: --save + --validate errors (SaveIncompatibleMode on another mode)
    const test_save_validate_error = b.addSystemCommand(&.{
        "bash", "-c",
        \\! printf 'a\n1\n' | ./zig-out/bin/sql-pipe --save "$(mktemp -u)" --validate >/dev/null 2>/dev/null
    });
    test_save_validate_error.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_save_validate_error.step);

    // Integration test 191: --repl basic: pipe query, get result
    const test_repl_basic = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'SELECT 1+1 as result;\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin | grep -q '2'
    });
    test_repl_basic.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_basic.step);

    // Integration test 192: --repl strips trailing semicolon
    const test_repl_strip = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'SELECT 2+2;\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin | grep -q '4'
    });
    test_repl_strip.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_strip.step);

    // Integration test 193: --repl multi-statement on one line (issue #239)
    const test_repl_multi = b.addSystemCommand(&.{
        "bash", "-c",
        \\out=$(printf 'SELECT 1; SELECT 2;\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null)
        \\test "$(echo "$out" | grep -c '^1$')" = "1" && test "$(echo "$out" | grep -c '^2$')" = "1"
    });
    test_repl_multi.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_multi.step);

    // Integration test 193b: --repl semicolon inside string literal and line comment (issue #239)
    const test_repl_string_semicolon = b.addSystemCommand(&.{
        "bash", "-c",
        \\out=$(printf "SELECT 'a;b';\nSELECT 1 -- ;\n+ 1;\n.exit\n" | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null)
        \\test "$(echo "$out" | grep -c '^a;b$')" = "1" && test "$(echo "$out" | grep -c '^2$')" = "1"
    });
    test_repl_string_semicolon.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_string_semicolon.step);

    // Integration test 193c: --repl .read executes every statement, quoted semicolon (issue #239)
    const test_repl_read_multi = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=$(mktemp); printf "SELECT 'x;y';\nSELECT 7;\n" > "$tmp"
        \\out=$(printf ".read $tmp\n.exit\n" | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null); rm -f "$tmp"
        \\test "$(echo "$out" | grep -c '^x;y$')" = "1" && test "$(echo "$out" | grep -c '^7$')" = "1"
    });
    test_repl_read_multi.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_read_multi.step);

    // Integration test 193g: --repl .read stops at first error, REPL continues
    // at the next prompt; statements after the failure do not run (issue #239)
    const test_repl_read_error = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=$(mktemp); err=$(mktemp); printf "SELECT * FROM nonexistent;\nSELECT 9;\n" > "$tmp"
        \\out=$(printf ".read $tmp\nSELECT 2;\n.exit\n" | ./zig-out/bin/sql-pipe --repl --no-stdin 2>"$err")
        \\grep -q 'error:' "$err" && test "$(echo "$out" | grep -cx '2')" = "1" && test "$(echo "$out" | grep -cx '9')" = "0"; rc=$?
        \\rm -f "$tmp" "$err"; exit $rc
    });
    test_repl_read_error.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_read_error.step);

    // Integration test 193d: --repl side-effect statements execute with --table (issue #239)
    const test_repl_table_side_effects = b.addSystemCommand(&.{
        "bash", "-c",
        \\out=$(printf 'CREATE TABLE t (a);\nINSERT INTO t VALUES (5);\nSELECT a FROM t;\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin --table 2>/dev/null); echo "$out" | grep -Fq '│ 5 │'
    });
    test_repl_table_side_effects.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_table_side_effects.step);

    // Integration test 193e: --repl INSERT...RETURNING executes exactly once with --table (issue #239)
    // The RETURNING row and final count must each appear once.
    const test_repl_returning_once = b.addSystemCommand(&.{
        "bash", "-c",
        \\out=$(printf "CREATE TABLE t (a);\nINSERT INTO t VALUES (7) RETURNING a;\nSELECT COUNT(*) FROM t;\n.exit\n" | ./zig-out/bin/sql-pipe --repl --no-stdin --table 2>/dev/null)
        \\test "$(printf '%s\n' "$out" | grep -c '^7$')" = "1" && echo "$out" | grep -Eq '│[[:space:]]*1[[:space:]]*│'
    });
    test_repl_returning_once.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_returning_once.step);

    // Integration test 193h: --repl INSERT...RETURNING executes once with Markdown
    const test_repl_returning_once_markdown = b.addSystemCommand(&.{
        "bash", "-c",
        \\out=$(printf "CREATE TABLE t (a);\nINSERT INTO t VALUES (7) RETURNING a;\nSELECT COUNT(*) FROM t;\n.exit\n" | ./zig-out/bin/sql-pipe --repl --no-stdin -O markdown 2>/dev/null)
        \\test "$(printf '%s\n' "$out" | grep -c '^7$')" = "1" && echo "$out" | grep -Eq '\|[[:space:]]*1[[:space:]]*\|'
    });
    test_repl_returning_once_markdown.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_returning_once_markdown.step);

    // Integration test 193i: .schema treats its table name as a SQL literal
    const test_repl_schema_literal = b.addSystemCommand(&.{
        "bash", "-c",
        \\out=$(printf "CREATE TABLE victim (x);\nCREATE TABLE \"x'; DROP TABLE victim;--\" (x);\n.schema x'; DROP TABLE victim;--\n.tables\n.exit\n" | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null)
        \\echo "$out" | grep -Fxq 'victim'
    });
    test_repl_schema_literal.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_schema_literal.step);

    // Integration test 193f: --repl preserves blank lines and edge spaces inside string literals (issue #239)
    // A blank line inside the literal is preserved along with edge spaces.
    const test_repl_multiline_literal = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf "SELECT hex('  lead\n\n  trail  ');\n.exit\n" | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null | grep -qx '20206C6561640A0A2020747261696C2020'
    });
    test_repl_multiline_literal.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_multiline_literal.step);

    // Integration test 194: --repl SQL error continues; statements after the
    // failure in the same submission do not run, next prompt does (issue #239)
    const test_repl_error_continues = b.addSystemCommand(&.{
        "bash", "-c",
        \\err=$(mktemp)
        \\out=$(printf 'SELECT * FROM nonexistent; SELECT 9;\nSELECT 2;\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin 2>"$err")
        \\grep -q 'error:' "$err" && test "$(echo "$out" | grep -cx '2')" = "1" && test "$(echo "$out" | grep -cx '9')" = "0"; rc=$?
        \\rm -f "$err"; exit $rc
    });
    test_repl_error_continues.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_error_continues.step);

    // Integration test 195: --repl exit on EOF (no .exit)
    const test_repl_exit_eof = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'SELECT 1;\n' | ./zig-out/bin/sql-pipe --repl --no-stdin >/dev/null 2>/dev/null; test $? -eq 0
    });
    test_repl_exit_eof.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_exit_eof.step);

    // Integration test 196: --repl empty line no crash
    const test_repl_empty_line = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf '\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin >/dev/null 2>/dev/null; test $? -eq 0
    });
    test_repl_empty_line.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_empty_line.step);

    // Integration test 197: --repl semicolon-only no crash
    const test_repl_semicolon_only = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf ';\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin >/dev/null 2>/dev/null; test $? -eq 0
    });
    test_repl_semicolon_only.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_semicolon_only.step);

    // Integration test 198: --repl .quit alias exits
    const test_repl_quit = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf '.quit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin >/dev/null 2>/dev/null; test $? -eq 0
    });
    test_repl_quit.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_quit.step);

    // Integration test 199: --repl .q alias exits
    const test_repl_q = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf '.q\n' | ./zig-out/bin/sql-pipe --repl --no-stdin >/dev/null 2>/dev/null; test $? -eq 0
    });
    test_repl_q.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_q.step);

    // Integration test 200: --repl with data file loads table (use --no-stdin to prevent pipe conflict)
    const test_repl_with_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf '.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin tests/fixtures/customers.csv 2>&1 | grep -q 'Entering interactive mode'
    });
    test_repl_with_file.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_with_file.step);

    // Integration test 201: --repl with --table flag accepted (piped)
    const test_repl_table_flag = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'SELECT 1;\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin --table | grep -q '1'
    });
    test_repl_table_flag.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_table_flag.step);

    // Integration test 202: --repl with --columns returns the usage error
    const test_repl_incompat_columns = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(./zig-out/bin/sql-pipe --repl --columns </dev/null 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q '^error: --repl cannot be combined with other special modes$' && echo "$msg" | grep -q '^EXIT:1$'
    });
    test_repl_incompat_columns.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_incompat_columns.step);

    // Integration test 238: --repl with --inspect returns the usage error
    const test_repl_incompat_inspect = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(./zig-out/bin/sql-pipe --repl --inspect columns </dev/null 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q '^error: --repl cannot be combined with other special modes$' && echo "$msg" | grep -q '^EXIT:1$'
    });
    test_repl_incompat_inspect.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_incompat_inspect.step);

    // Integration test 240a: inspect stats uses the global format for stdin with a JSON file
    const test_inspect_stats_mixed_formats = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --inspect stats tests/fixtures/products.json 2>/dev/null) || exit 1
        \\echo "$result" | grep -q 'category' && echo "$result" | grep -q '│ a' && echo "$result" | grep -q '│ b'
    });
    test_inspect_stats_mixed_formats.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_inspect_stats_mixed_formats.step);

    // Integration test 240b: inspect schema loads a mixed-format stdin and file
    const test_inspect_schema_mixed_formats = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --inspect schema tests/fixtures/products.json 2>/dev/null) || exit 1
        \\echo "$result" | grep -Fq 'CREATE TABLE "products"' && echo "$result" | grep -Fq 'CREATE TABLE "stdin" ("a" INTEGER, "b" INTEGER);'
    });
    test_inspect_schema_mixed_formats.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_inspect_schema_mixed_formats.step);

    // Integration test 240c: streaming inspect modes still use the file's inferred format
    const test_inspect_columns_file_format = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe --inspect columns tests/fixtures/products.json 2>/dev/null) || exit 1
        \\echo "$result" | diff - <(printf 'name\nprice\ncategory\nstock\n')
    });
    test_inspect_columns_file_format.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_inspect_columns_file_format.step);

    // Integration test 203: --repl incompatible with -f
    const test_repl_incompat_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\! ./zig-out/bin/sql-pipe --repl -f /dev/null >/dev/null 2>/dev/null
    });
    test_repl_incompat_file.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_incompat_file.step);

    // Integration test 204: --repl .help shows commands
    const test_repl_help = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf '.help\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin 2>&1 | grep -q '\.tables'
    });
    test_repl_help.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_help.step);

    // Integration test 205: --repl .tables shows table name
    const test_repl_tables = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf '.tables\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin tests/fixtures/customers.csv 2>/dev/null | grep -q 'customers'
    });
    test_repl_tables.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_tables.step);

    // Integration test 206: --repl .schema shows CREATE TABLE
    const test_repl_schema = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf '.schema\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin tests/fixtures/customers.csv 2>/dev/null | grep -q 'CREATE TABLE'
    });
    test_repl_schema.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_schema.step);

    // Integration test 207: --repl .read file executes queries
    const test_repl_read = b.addSystemCommand(&.{
        "bash", "-c",
        \\tmp=$(mktemp); printf 'SELECT 42;\n' > "$tmp"; printf ".read $tmp\n.exit\n" | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null | grep -q '42'; rm -f "$tmp"
    });
    test_repl_read.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_read.step);

    // Integration test 208: --repl unknown dot command shows error
    const test_repl_dot_unknown = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf '.bogus\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin 2>&1 | grep -q 'unknown command'
    });
    test_repl_dot_unknown.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_dot_unknown.step);

    // Integration test 209: --repl multi-line query
    const test_repl_multiline = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'SELECT 1\n+ 1;\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null | grep -q '2'
    });
    test_repl_multiline.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_multiline.step);

    // Integration test 210: --repl multi-line blank line does not force-submit;
    // sqlite3_complete submits only when the buffer is complete (issue #239)
    const test_repl_multiline_empty = b.addSystemCommand(&.{
        "bash", "-c",
        \\out=$(printf 'SELECT 1\n\n+ 1;\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null)
        \\test "$(echo "$out" | grep -cx '2')" = "1" && test "$(echo "$out" | grep -cx '1')" = "0"
    });
    test_repl_multiline_empty.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_multiline_empty.step);

    // Integration test 211: --repl .exit works in multi-line mode
    const test_repl_exit_multiline = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf 'SELECT 1\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null >/dev/null; test $? -eq 0
    });
    test_repl_exit_multiline.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_repl_exit_multiline.step);

    // ─── Parquet input integration tests (issue #206) ────────────────────────
    // Integration test 206a: Basic Parquet read
        const test_parquet_basic = b.addSystemCommand(&.{
            "bash", "-c",
            \\result=$(./zig-out/bin/sql-pipe tests/fixtures/sample.parquet 'SELECT name FROM sample ORDER BY name')
            \\expected=$(printf 'Alice\nBob\nCarol')
            \\[ "$result" = "$expected" ]
        });
        test_parquet_basic.step.dependOn(b.getInstallStep());
        test_step.dependOn(&test_parquet_basic.step);

        // Integration test 206b: Parquet type mapping — INTEGER, REAL, BOOLEAN columns
        const test_parquet_types = b.addSystemCommand(&.{
            "bash", "-c",
            \\result=$(./zig-out/bin/sql-pipe tests/fixtures/sample.parquet 'SELECT name, age, score, active FROM sample ORDER BY age')
            \\expected=$(printf 'Bob,25,88.0,0\nAlice,30,95.5,1\nCarol,35,92.3,1')
            \\[ "$result" = "$expected" ]
        });
        test_parquet_types.step.dependOn(b.getInstallStep());
        test_step.dependOn(&test_parquet_types.step);

        // Integration test 206c: Parquet filter WHERE active = true
        const test_parquet_filter = b.addSystemCommand(&.{
            "bash", "-c",
            \\result=$(./zig-out/bin/sql-pipe tests/fixtures/sample.parquet 'SELECT name FROM sample WHERE active = true ORDER BY name')
            \\expected=$(printf 'Alice\nCarol')
            \\[ "$result" = "$expected" ]
        });
        test_parquet_filter.step.dependOn(b.getInstallStep());
        test_step.dependOn(&test_parquet_filter.step);

        // Integration test 206d: Parquet aggregates
        const test_parquet_aggregate = b.addSystemCommand(&.{
            "bash", "-c",
            \\result=$(./zig-out/bin/sql-pipe tests/fixtures/sample.parquet 'SELECT COUNT(*) FROM sample')
            \\[ "$result" = "3" ]
        });
        test_parquet_aggregate.step.dependOn(b.getInstallStep());
        test_step.dependOn(&test_parquet_aggregate.step);

        // Integration test 206e: Parquet --schema prints correct DDL
        const test_parquet_schema = b.addSystemCommand(&.{
            "bash", "-c",
            \\result=$(./zig-out/bin/sql-pipe tests/fixtures/sample.parquet --schema)
            \\echo "$result" | grep -q 'CREATE TABLE "sample"' && echo "$result" | grep -q '"name" TEXT' && echo "$result" | grep -q '"age" INTEGER' && echo "$result" | grep -q '"score" REAL'
        });
        test_parquet_schema.step.dependOn(b.getInstallStep());
        test_step.dependOn(&test_parquet_schema.step);

        // Integration test 206f: Parquet --columns lists columns
        const test_parquet_columns = b.addSystemCommand(&.{
            "bash", "-c",
            \\result=$(./zig-out/bin/sql-pipe tests/fixtures/sample.parquet --columns)
            \\expected=$(printf 'name\nage\nscore\nactive')
            \\[ "$result" = "$expected" ]
        });
        test_parquet_columns.step.dependOn(b.getInstallStep());
        test_step.dependOn(&test_parquet_columns.step);

        // Integration test 206g: Parquet INT96 legacy timestamps → TEXT column with ISO values
        const test_parquet_int96 = b.addSystemCommand(&.{
            "bash", "-c",
            \\result=$(./zig-out/bin/sql-pipe tests/fixtures/int96.parquet 'SELECT ts FROM int96 ORDER BY ts')
            \\expected=$(printf '2023-06-01 00:00:00\n2024-01-15 10:30:00')
            \\[ "$result" = "$expected" ]
            \\schema=$(./zig-out/bin/sql-pipe tests/fixtures/int96.parquet --schema)
            \\echo "$schema" | grep -q '"ts" TEXT'
        });
        test_parquet_int96.step.dependOn(b.getInstallStep());
        test_step.dependOn(&test_parquet_int96.step);

        // Fuzzing tests: malformed Parquet files must not crash
        const test_parquet_fuzz_truncated = b.addSystemCommand(&.{
            "bash", "-c",
            \\# Truncated file (first 50 bytes only — missing footer)
            \\dd if=tests/fixtures/sample.parquet bs=1 count=50 of=/tmp/fuzz_trunc.parquet 2>/dev/null
            \\msg=$(./zig-out/bin/sql-pipe /tmp/fuzz_trunc.parquet 'SELECT 1' 2>&1; echo "EXIT:$?")
            \\rm -f /tmp/fuzz_trunc.parquet
            \\echo "$msg" | grep -q 'EXIT:[1-9]'
        });
        test_parquet_fuzz_truncated.step.dependOn(b.getInstallStep());
        test_step.dependOn(&test_parquet_fuzz_truncated.step);

        const test_parquet_fuzz_bad_magic = b.addSystemCommand(&.{
            "bash", "-c",
            \\# Corrupted PAR1 magic
            \\cp tests/fixtures/sample.parquet /tmp/fuzz_bad.parquet
            \\printf 'XXXX' | dd of=/tmp/fuzz_bad.parquet bs=1 count=4 conv=notrunc 2>/dev/null
            \\msg=$(./zig-out/bin/sql-pipe /tmp/fuzz_bad.parquet 'SELECT 1' 2>&1; echo "EXIT:$?")
            \\rm -f /tmp/fuzz_bad.parquet
            \\echo "$msg" | grep -q 'PAR1' && echo "$msg" | grep -q 'EXIT:[1-9]'
        });
        test_parquet_fuzz_bad_magic.step.dependOn(b.getInstallStep());
        test_step.dependOn(&test_parquet_fuzz_bad_magic.step);

        const test_parquet_fuzz_empty = b.addSystemCommand(&.{
            "bash", "-c",
            \\# Empty file
            \\printf '' > /tmp/fuzz_empty.parquet
            \\msg=$(./zig-out/bin/sql-pipe /tmp/fuzz_empty.parquet 'SELECT 1' 2>&1; echo "EXIT:$?")
            \\rm -f /tmp/fuzz_empty.parquet
            \\echo "$msg" | grep -q 'EXIT:[1-9]'
        });
    test_parquet_fuzz_empty.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_parquet_fuzz_empty.step);

    // ─── Gzip integration tests ────────────────────────────────────────────────

    // Integration test: gzip file input (tests/fixtures/sample.csv.gz)
    const test_gzip_file = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/sample.csv.gz 'SELECT name FROM sample WHERE age > 27 ORDER BY name')
        \\expected=$(printf 'Alice\nCarol')
        \\[ "$result" = "$expected" ]
    });
    test_gzip_file.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_gzip_file.step);

    // Integration test: gzip file table name derived from inner name (sample.csv.gz → "sample")
    const test_gzip_table_name = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(./zig-out/bin/sql-pipe tests/fixtures/sample.csv.gz 'SELECT name FROM sample ORDER BY name')
        \\expected=$(printf 'Alice\nBob\nCarol')
        \\[ "$result" = "$expected" ]
    });
    test_gzip_table_name.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_gzip_table_name.step);

    // Integration test: gzip stdin magic sniffing
    // sample.csv.gz is already gzipped; pipe it directly (re-gzipping would double-compress).
    const test_gzip_stdin = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(cat tests/fixtures/sample.csv.gz | ./zig-out/bin/sql-pipe 'SELECT name FROM t WHERE age < 30')
        \\expected=$(printf 'Bob\n')
        \\[ "$result" = "$expected" ]
    });
    test_gzip_stdin.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_gzip_stdin.step);

    // Integration test: non-gzip data on stdin is not misdetected as corrupt gzip
    const test_gzip_non_gzip_stdin = b.addSystemCommand(&.{
        "bash", "-c",
        \\msg=$(printf 'hello\n' | ./zig-out/bin/sql-pipe --output-format json 'SELECT 1' 2>&1; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'EXIT:0'
    });
    test_gzip_non_gzip_stdin.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_gzip_non_gzip_stdin.step);

    // Integration test: non-gzip stdin unchanged (regular CSV via stdin still works)
    const test_gzip_stdin_unchanged = b.addSystemCommand(&.{
        "bash", "-c",
        \\result=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe 'SELECT name FROM t')
        \\[ "$result" = "Alice" ]
    });
    test_gzip_stdin_unchanged.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_gzip_stdin_unchanged.step);

    // Integration test: .ndjson.gz inner format detection
    const test_gzip_ndjson = b.addSystemCommand(&.{
        "bash", "-c",
        \\printf '{"name":"Alice","age":30}\n{"name":"Bob","age":25}\n' | gzip -c > /tmp/test.ndjson.gz
        \\result=$(./zig-out/bin/sql-pipe /tmp/test.ndjson.gz 'SELECT name FROM test WHERE age > 27')
        \\rm -f /tmp/test.ndjson.gz
        \\[ "$result" = "Alice" ]
    });
    test_gzip_ndjson.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_gzip_ndjson.step);

    // Integration test: corrupt/truncated gzip file exits non-zero with a
    // gzip-specific message. The truncated fixture is copied to a real .gz name
    // (its own name ends in `.gz_truncated`, which isGzipExtension rejects).
    const test_gzip_corrupt = b.addSystemCommand(&.{
        "bash", "-c",
        \\set -euo pipefail
        \\cp tests/fixtures/sample.csv.gz_truncated /tmp/sql-pipe-corrupt.csv.gz
        \\trap 'rm -f /tmp/sql-pipe-corrupt.csv.gz' EXIT
        \\msg=$(./zig-out/bin/sql-pipe /tmp/sql-pipe-corrupt.csv.gz 'SELECT 1' 2>&1; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'EXIT:2' || { echo "expected exit 2, got: $msg"; exit 1; }
        \\echo "$msg" | grep -q 'gzip decompression failed: EndOfStream' || { echo "missing gzip error msg: $msg"; exit 1; }
        \\
    });
    test_gzip_corrupt.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_gzip_corrupt.step);

    // Integration test: blank lines in CSV are skipped (issue #231) — no
    // phantom all-NULL rows; a valid one-column `""` row is preserved.
    const test_blank_csv_lines = b.addSystemCommand(&.{
        "bash", "-c",
        \\set -euo pipefail
        \\csv=$'name,age\nAlice,30\n\n\nBob,25\n'
        \\printf '%s' "$csv" | ./zig-out/bin/sql-pipe 'SELECT COUNT(*) FROM t' | grep -qx '2'
        \\printf '%s' "$csv" | ./zig-out/bin/sql-pipe --verbose 'SELECT name FROM t' 2>&1 >/dev/null | grep -q 'Loaded 2 rows'
        \\printf 'name\n\n""\n' | ./zig-out/bin/sql-pipe 'SELECT COUNT(*) FROM t' | grep -qx '1'
        \\printf 'name\n\n""\n' | ./zig-out/bin/sql-pipe --no-type-inference 'SELECT COUNT(*) FROM t' | grep -qx '1'
        \\tsv=$'name\tage\r\nAlice\t30\r\n\r\nBob\t25\r\n'
        \\printf '%s' "$tsv" | ./zig-out/bin/sql-pipe -I tsv 'SELECT COUNT(*), SUM(age) FROM t' | grep -qx '2,55'
    });
    test_blank_csv_lines.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_blank_csv_lines.step);

    // ─── -p/--param integration tests (issue #197) ─────────────────────────────

    // Integration test 197a: split form, equals forms, multiple params, last wins
    const test_param_positive = b.addSystemCommand(&.{
        "bash", "-c",
        \\set -euo pipefail
        \\bin=./zig-out/bin/sql-pipe
        \\in=$'name,age\nAlice,30\nBob,25\n'
        \\printf '%s' "$in" | "$bin" -p min=25 'SELECT name FROM t WHERE age >= :min ORDER BY name' | diff - <(printf 'Alice\nBob\n')
        \\printf '%s' "$in" | "$bin" --param min=25 'SELECT name FROM t WHERE age >= :min ORDER BY name' | diff - <(printf 'Alice\nBob\n')
        \\printf '%s' "$in" | "$bin" -p=min=25 'SELECT name FROM t WHERE age >= :min ORDER BY name' | diff - <(printf 'Alice\nBob\n')
        \\printf '%s' "$in" | "$bin" --param=lo=25 --param=hi=31 'SELECT name FROM t WHERE age > :lo AND age < :hi' | diff - <(printf 'Alice\n')
        \\# duplicate name: last value wins (first value would also match Bob)
        \\printf '%s' "$in" | "$bin" -p min=25 -p min=30 'SELECT name FROM t WHERE age >= :min' | diff - <(printf 'Alice\n')
        \\printf 'a\n1\n' | "$bin" -p x=5 -p y=2 'SELECT :x + :y FROM t' | diff - <(printf '7\n')
        \\printf 'a\n1\n' | "$bin" -p 'x=5' 'SELECT typeof(:x) FROM t' | diff - <(printf 'text\n')
    });
    test_param_positive.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_param_positive.step);

    // Integration test 197b: value splitting, empty value, unbound placeholder stays NULL
    const test_param_values = b.addSystemCommand(&.{
        "bash", "-c",
        \\set -euo pipefail
        \\bin=./zig-out/bin/sql-pipe
        \\printf 'a\n1\n' | "$bin" -p 'eq=a=b' 'SELECT :eq FROM t' | diff - <(printf 'a=b\n')
        \\printf 'a\n1\n' | "$bin" -p 'e=' 'SELECT :e FROM t' | diff - <(printf '\n')
        \\printf 'a\n1\n' | "$bin" 'SELECT :unset IS NULL FROM t' | diff - <(printf '1\n')
        \\# Expression comparisons may not coerce TEXT parameters numerically; CAST when needed
        \\printf 'age\n30\n25\n' | "$bin" -p min=55 'SELECT SUM(age) >= :min FROM t' | diff - <(printf '0\n')
        \\printf 'age\n30\n25\n' | "$bin" -p min=55 'SELECT SUM(age) >= CAST(:min AS INTEGER) FROM t' | diff - <(printf '1\n')
        \\# value with spaces and single/double quotes is preserved exactly (equals the escaped SQL literal)
        \\v="O'Brien \"X\" y"
        \\lit="O''Brien \"X\" y"
        \\printf 'a\n1\n' | "$bin" -p "x=$v" "SELECT :x = '$lit' FROM t" | diff - <(printf '1\n')
    });
    test_param_values.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_param_values.step);

    // Integration test 197c: usage errors — missing '=', empty NAME, missing value (exit 1)
    const test_param_usage = b.addSystemCommand(&.{
        "bash", "-c",
        \\set -euo pipefail
        \\bin=./zig-out/bin/sql-pipe
        \\msg=$("$bin" -p novalue 'SELECT 1' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'requires NAME=VALUE' || exit 1
        \\echo "$msg" | grep -q 'EXIT:1' || exit 1
        \\msg=$("$bin" --param=x 'SELECT 1' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'requires NAME=VALUE' || exit 1
        \\echo "$msg" | grep -q 'EXIT:1' || exit 1
        \\msg=$("$bin" -p '=x' 'SELECT 1' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'requires NAME=VALUE' || exit 1
        \\echo "$msg" | grep -q 'EXIT:1' || exit 1
        \\msg=$("$bin" -p 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'requires NAME=VALUE' || exit 1
        \\echo "$msg" | grep -q 'EXIT:1' || exit 1
    });
    test_param_usage.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_param_usage.step);

    // Integration test 197d: unknown supplied parameter exits 3 with hint, value never echoed
    const test_param_unknown = b.addSystemCommand(&.{
        "bash", "-c",
        \\set -euo pipefail
        \\bin=./zig-out/bin/sql-pipe
        \\msg=$(printf 'a\n1\n' | "$bin" -p 'x=SECRETVAL' 'SELECT 1' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'no such parameter: :x' || exit 1
        \\echo "$msg" | grep -q 'EXIT:3' || exit 1
        \\if echo "$msg" | grep -q 'SECRETVAL'; then exit 1; fi
        \\msg=$(printf 'a\n1\n' | "$bin" -p 'nmae=SECRETVAL' 'SELECT :name' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'hint: did you mean ":name"' || exit 1
        \\echo "$msg" | grep -q 'EXIT:3' || exit 1
        \\# @NAME placeholders are never suggested for -p names
        \\msg=$(printf 'a\n1\n' | "$bin" -p 'foo=SECRETVAL' 'SELECT @foo, :fob' 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'hint: did you mean ":fob"' || exit 1
        \\echo "$msg" | grep -q 'EXIT:3' || exit 1
        \\if echo "$msg" | grep -q '"@foo"'; then exit 1; fi
    });
    test_param_unknown.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_param_unknown.step);

    // Integration test 197e: --explain binds parameters; --table and markdown paths re-step safely
    const test_param_explain_output = b.addSystemCommand(&.{
        "bash", "-c",
        \\set -euo pipefail
        \\bin=./zig-out/bin/sql-pipe
        \\err=$(mktemp)
        \\result=$(printf 'a\n1\n' | "$bin" --explain -p min=5 'SELECT :min' 2>"$err")
        \\[ "$result" = "5" ] || exit 1
        \\grep -q 'QUERY PLAN:' "$err" || exit 1
        \\printf 'a\n1\n' | "$bin" -p 'x=hello' --table 'SELECT :x' | grep -q 'hello' || exit 1
        \\printf 'a\n1\n' | "$bin" -p 'x=hello' -O markdown 'SELECT :x' | grep -q 'hello' || exit 1
        \\rm -f "$err"
    });
    test_param_explain_output.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_param_explain_output.step);

    // Integration test 197f: -p rejected with inspect modes and --repl; completions mention it
    const test_param_modes = b.addSystemCommand(&.{
        "bash", "-c",
        \\set -euo pipefail
        \\bin=./zig-out/bin/sql-pipe
        \\msg=$(printf 'a\n1\n' | "$bin" --columns -p x=1 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'cannot be combined with --inspect or --repl' || exit 1
        \\echo "$msg" | grep -q 'EXIT:1' || exit 1
        \\msg=$(printf 'SELECT 1;\n.exit\n' | "$bin" --repl --no-stdin -p x=1 2>&1 >/dev/null; echo "EXIT:$?")
        \\echo "$msg" | grep -q 'cannot be combined with --inspect or --repl' || exit 1
        \\echo "$msg" | grep -q 'EXIT:1' || exit 1
        \\"$bin" --completions bash | grep -q -- '--param' || exit 1
        \\"$bin" --completions zsh | grep -q -- '--param' || exit 1
        \\"$bin" --completions fish | grep -q -- 'param' || exit 1
        \\"$bin" --help 2>&1 >/dev/null | grep -q -- '--param' || exit 1
    });
    test_param_modes.step.dependOn(b.getInstallStep());
    test_step.dependOn(&test_param_modes.step);

    // ─── --checksum integration tests (issue #204) ──────────────────────────────
    // 25 data-driven cases (204a-204y). Scripts run with `set -euo pipefail` so a
    // failed assertion actually fails the step (a bare `[` + trailing `rm -f`
    // would silently mask failures).
    const ChecksumTestType = enum {
        checksum_match,
        checksum_present,
        checksum_absent,
        help_flag,
        completions_flag,
    };
    const ChecksumTest = struct {
        name: []const u8, // test identifier, e.g. "basic", "json"
        args: []const u8, // sql-pipe CLI args (may contain "$tmp" for --output/--save)
        input: ?[]const u8, // stdin data; null = no stdin pipe
        expected_output: ?[]const u8, // checksum_match: literal expected stdout; null = hash captured stdout
        check_type: ChecksumTestType,
        extra_check: ?[]const u8, // extra bash assertion line (checksum_present only)
        use_temp_file: bool, // wrap "$tmp" in mktemp + cleanup (--output/--save cases)
    };
    const checksum_tests = [_]ChecksumTest{
        .{ .name = "basic", .args = "--checksum 'SELECT name FROM t ORDER BY age'", .input = "name,age\nAlice,30\nBob,25\n", .expected_output = "Bob\nAlice\n", .check_type = .checksum_match, .extra_check = null, .use_temp_file = false }, // 204a
        .{ .name = "json", .args = "--checksum --json 'SELECT name, age FROM t ORDER BY age'", .input = "name,age\nAlice,30\nBob,25\n", .expected_output = "[{\"name\":\"Bob\",\"age\":25},{\"name\":\"Alice\",\"age\":30}]\n", .check_type = .checksum_match, .extra_check = null, .use_temp_file = false }, // 204b
        .{ .name = "tsv", .args = "--checksum -O tsv 'SELECT name, age FROM t ORDER BY age'", .input = "name,age\nAlice,30\nBob,25\n", .expected_output = "Bob\t25\nAlice\t30\n", .check_type = .checksum_match, .extra_check = null, .use_temp_file = false }, // 204c
        .{ .name = "table", .args = "--checksum --table 'SELECT * FROM t'", .input = "name,age\nAlice,30\nBob,25\n", .expected_output = null, .check_type = .checksum_match, .extra_check = null, .use_temp_file = false }, // 204d
        .{ .name = "markdown", .args = "--checksum -O markdown 'SELECT * FROM t ORDER BY name'", .input = "name,age\nAlice,30\nBob,25\n", .expected_output = null, .check_type = .checksum_match, .extra_check = null, .use_temp_file = false }, // 204e
        .{ .name = "output_file", .args = "--checksum --output \"$tmp\" 'SELECT name FROM t ORDER BY age'", .input = "name,age\nAlice,30\nBob,25\n", .expected_output = null, .check_type = .checksum_match, .extra_check = null, .use_temp_file = true }, // 204f
        .{ .name = "header", .args = "--checksum --header 'SELECT name, age FROM t ORDER BY age'", .input = "name,age\nAlice,30\nBob,25\n", .expected_output = "name,age\nBob,25\nAlice,30\n", .check_type = .checksum_match, .extra_check = null, .use_temp_file = false }, // 204g
        .{ .name = "sql", .args = "--checksum -O sql 'SELECT * FROM t ORDER BY name'", .input = "name,age\nAlice,30\nBob,25\n", .expected_output = null, .check_type = .checksum_match, .extra_check = null, .use_temp_file = false }, // 204h
        .{ .name = "html", .args = "--checksum -O html 'SELECT * FROM t ORDER BY name'", .input = "name,age\nAlice,30\nBob,25\n", .expected_output = null, .check_type = .checksum_match, .extra_check = null, .use_temp_file = false }, // 204i
        .{ .name = "xml", .args = "--checksum -O xml 'SELECT * FROM t ORDER BY name'", .input = "name,age\nAlice,30\nBob,25\n", .expected_output = null, .check_type = .checksum_match, .extra_check = null, .use_temp_file = false }, // 204j
        .{ .name = "ndjson", .args = "--checksum -O ndjson 'SELECT name, age FROM t ORDER BY age'", .input = "name,age\nAlice,30\nBob,25\n", .expected_output = "{\"name\":\"Bob\",\"age\":25}\n{\"name\":\"Alice\",\"age\":30}\n", .check_type = .checksum_match, .extra_check = null, .use_temp_file = false }, // 204k
        .{ .name = "empty", .args = "--checksum 'SELECT name FROM t WHERE age > 100'", .input = "name,age\nAlice,30\n", .expected_output = "", .check_type = .checksum_match, .extra_check = null, .use_temp_file = false }, // 204l
        .{ .name = "disk", .args = "--checksum --disk 'SELECT name FROM t WHERE age > 27'", .input = "name,age\nAlice,30\nBob,25\n", .expected_output = "Alice\n", .check_type = .checksum_match, .extra_check = null, .use_temp_file = false }, // 204m
        .{ .name = "null_value", .args = "--checksum --null-value 'N/A' 'SELECT name, score FROM t ORDER BY name'", .input = "name,score\nAlice,30\nBob,\n", .expected_output = null, .check_type = .checksum_match, .extra_check = null, .use_temp_file = false }, // 204n
        .{ .name = "verbose", .args = "--checksum --verbose 'SELECT name FROM t ORDER BY name'", .input = "name,age\nAlice,30\nBob,25\nCarol,35\n", .expected_output = null, .check_type = .checksum_present, .extra_check = "grep -q 'Loaded 3 rows' \"$err_file\"", .use_temp_file = false }, // 204o
        .{ .name = "explain", .args = "--checksum --explain 'SELECT name FROM t ORDER BY name'", .input = "name,age\nAlice,30\nBob,25\n", .expected_output = null, .check_type = .checksum_present, .extra_check = "grep -q 'QUERY PLAN:' \"$err_file\"", .use_temp_file = false }, // 204p
        .{ .name = "save", .args = "--checksum --save \"$tmp\" 'SELECT name FROM t ORDER BY name'", .input = "name,age\nAlice,30\nBob,25\n", .expected_output = null, .check_type = .checksum_present, .extra_check = "[ \"$(head -c 15 \"$tmp\")\" = \"SQLite format 3\" ]", .use_temp_file = true }, // 204q
        .{ .name = "repl", .args = "--checksum --repl --no-stdin", .input = "SELECT 1 as one;\n.exit\n", .expected_output = null, .check_type = .checksum_present, .extra_check = null, .use_temp_file = false }, // 204r
        .{ .name = "silent", .args = "--checksum --silent 'SELECT name FROM t'", .input = "name,age\nAlice,30\nBob,25\n", .expected_output = "Alice\nBob\n", .check_type = .checksum_match, .extra_check = null, .use_temp_file = false }, // 204z
        .{ .name = "repl_multi", .args = "--checksum --repl --no-stdin", .input = "SELECT 1 as one;\nSELECT 2 as two;\nSELECT 3 as three;\n.exit\n", .expected_output = null, .check_type = .checksum_present, .extra_check = "[ \"$(grep -c 'checksum:' \"$err_file\")\" = \"3\" ]", .use_temp_file = false }, // 204aa
        .{ .name = "columns", .args = "--checksum --columns", .input = "name,age\nAlice,30\n", .expected_output = null, .check_type = .checksum_absent, .extra_check = null, .use_temp_file = false }, // 204s
        .{ .name = "validate", .args = "--checksum --validate", .input = "name,age\nAlice,30\n", .expected_output = null, .check_type = .checksum_absent, .extra_check = null, .use_temp_file = false }, // 204t
        .{ .name = "sample", .args = "--checksum --sample 1", .input = "name,age\nAlice,30\n", .expected_output = null, .check_type = .checksum_absent, .extra_check = null, .use_temp_file = false }, // 204u
        .{ .name = "stats", .args = "--checksum --stats", .input = "name,age\nAlice,30\n", .expected_output = null, .check_type = .checksum_absent, .extra_check = null, .use_temp_file = false }, // 204v
        .{ .name = "schema", .args = "--checksum --schema", .input = "name,age\nAlice,30\n", .expected_output = null, .check_type = .checksum_absent, .extra_check = null, .use_temp_file = false }, // 204w
        .{ .name = "help", .args = "--help", .input = null, .expected_output = null, .check_type = .help_flag, .extra_check = null, .use_temp_file = false }, // 204x
        .{ .name = "completions", .args = "--completions bash", .input = null, .expected_output = null, .check_type = .completions_flag, .extra_check = null, .use_temp_file = false }, // 204y
    };

    for (checksum_tests) |t| {
        const script = switch (t.check_type) {
            .help_flag => b.allocator.dupe(u8, "./zig-out/bin/sql-pipe --help 2>&1 >/dev/null | grep -q -- '--checksum'") catch unreachable,
            .completions_flag => b.allocator.dupe(u8, "./zig-out/bin/sql-pipe --completions bash | grep -q -- '--checksum'") catch unreachable,
            .checksum_absent => std.fmt.allocPrint(b.allocator,
                \\set -euo pipefail
                \\err_file=$(mktemp)
                \\stdout=$(printf '{s}' | ./zig-out/bin/sql-pipe {s} 2>"$err_file")
                \\! grep -q 'checksum:' "$err_file"
                \\rm -f "$err_file"
            , .{ t.input.?, t.args }) catch unreachable,
            .checksum_present => if (t.use_temp_file)
                std.fmt.allocPrint(b.allocator,
                    \\set -euo pipefail
                    \\tmp=$(mktemp)
                    \\err_file=$(mktemp)
                    \\stdout=$(printf '{s}' | ./zig-out/bin/sql-pipe {s} 2>"$err_file")
                    \\grep -q 'checksum:' "$err_file"
                    \\{s}
                    \\rm -f "$tmp" "$err_file"
                , .{ t.input.?, t.args, t.extra_check.? }) catch unreachable
            else
                std.fmt.allocPrint(b.allocator,
                    \\set -euo pipefail
                    \\err_file=$(mktemp)
                    \\stdout=$(printf '{s}' | ./zig-out/bin/sql-pipe {s} 2>"$err_file")
                    \\grep -q 'checksum:' "$err_file"
                    \\{s}
                    \\rm -f "$err_file"
                , .{ t.input.?, t.args, t.extra_check orelse "" }) catch unreachable,
            .checksum_match => if (t.use_temp_file)
                std.fmt.allocPrint(b.allocator,
                    \\set -euo pipefail
                    \\tmp=$(mktemp)
                    \\err_file=$(mktemp)
                    \\stdout=$(printf '{s}' | ./zig-out/bin/sql-pipe {s} 2>"$err_file")
                    \\checksum=$(grep 'checksum:' "$err_file" | sed 's/.*checksum: //')
                    \\expected=$(cat "$tmp" | sha256sum | awk '{{print $1}}')
                    \\[ "$checksum" = "$expected" ]
                    \\rm -f "$tmp" "$err_file"
                , .{ t.input.?, t.args }) catch unreachable
            else if (t.expected_output) |expected|
                std.fmt.allocPrint(b.allocator,
                    \\set -euo pipefail
                    \\err_file=$(mktemp)
                    \\stdout=$(printf '{s}' | ./zig-out/bin/sql-pipe {s} 2>"$err_file")
                    \\checksum=$(grep 'checksum:' "$err_file" | sed 's/.*checksum: //')
                    \\expected=$(printf '{s}' | sha256sum | awk '{{print $1}}')
                    \\[ "$checksum" = "$expected" ]
                    \\rm -f "$err_file"
                , .{ t.input.?, t.args, expected }) catch unreachable
            else
                // Hash redirected stdout: $( ) capture strips trailing newlines,
                // which would break the checksum comparison.
                std.fmt.allocPrint(b.allocator,
                    \\set -euo pipefail
                    \\tmp=$(mktemp)
                    \\err_file=$(mktemp)
                    \\printf '{s}' | ./zig-out/bin/sql-pipe {s} > "$tmp" 2>"$err_file"
                    \\checksum=$(grep 'checksum:' "$err_file" | sed 's/.*checksum: //')
                    \\expected=$(sha256sum "$tmp" | awk '{{print $1}}')
                    \\[ "$checksum" = "$expected" ]
                    \\rm -f "$tmp" "$err_file"
                , .{ t.input.?, t.args }) catch unreachable,
        };
        const test_checksum = b.addSystemCommand(&.{ "bash", "-c", script });
        test_checksum.step.dependOn(b.getInstallStep());
        test_step.dependOn(&test_checksum.step);
    }
}
