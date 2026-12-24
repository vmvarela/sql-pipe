const std = @import("std");
const c = @import("c");
const build_options = @import("build_options");
const args_mod = @import("args.zig");
const sqlite_mod = @import("sqlite.zig");
const loader = @import("loader.zig");
const pipeline = @import("pipeline.zig");
const Query = @import("query.zig");

const inspect_mode = @import("modes/inspect.zig");
const repl_mode = @import("modes/repl.zig");
const completions_mod = @import("completions.zig");
const builtin = @import("builtin");

const Dword = std.os.windows.DWORD;
const Handle = std.os.windows.HANDLE;
const Bool = std.os.windows.BOOL;
const Uint = std.os.windows.UINT;
const Lpdword = *Dword;

const std_output_handle: Dword = @bitCast(@as(i32, -11));
const enable_virtual_terminal_processing: Dword = 0x0004;
const invalid_handle_value: Handle = @ptrFromInt(std.math.maxInt(usize));

extern "kernel32" fn SetConsoleOutputCP(wCodePageID: Uint) callconv(.winapi) Bool;
extern "kernel32" fn GetStdHandle(nStdHandle: Dword) callconv(.winapi) Handle;
extern "kernel32" fn GetConsoleMode(hConsoleHandle: Handle, lpMode: Lpdword) callconv(.winapi) Bool;
extern "kernel32" fn SetConsoleMode(hConsoleHandle: Handle, dwMode: Dword) callconv(.winapi) Bool;

fn setupConsoleOutput() void {
    if (builtin.target.os.tag == .windows) {
        _ = SetConsoleOutputCP(65001);
        const handle = GetStdHandle(std_output_handle);
        if (handle == invalid_handle_value) return;
        var mode: Dword = 0;
        _ = GetConsoleMode(handle, &mode);
        _ = SetConsoleMode(handle, mode | enable_virtual_terminal_processing);
    }
}

const fatal = sqlite_mod.fatal;

test {
    _ = args_mod;
    _ = @import("csv.zig");
    _ = @import("json.zig");
    _ = @import("xml.zig");
    _ = @import("loader.zig");
    _ = @import("format.zig");
    _ = @import("http.zig");
    _ = @import("table.zig");
    _ = @import("visual.zig");
    _ = @import("parquet.zig");
}

fn openOutput(io: std.Io, output: ?[]const u8, stderr_writer: *std.Io.Writer, options: std.Io.Dir.CreateFileOptions) std.Io.File {
    const path = output orelse return std.Io.File.stdout();
    return std.Io.Dir.cwd().createFile(io, path, options) catch |err|
        fatal("cannot create output file '{s}': {s}", stderr_writer, .usage, .{ path, @errorName(err) });
}

fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    parsed: args_mod.ParsedArgs,
    stderr_writer: *std.Io.Writer,
    use_table: bool,
    repl: bool,
) void {
    const query = parsed.query;
    const defer_output = parsed.hasJsonPath() or (parsed.output != null and parsed.hasHttpHeaderFile());
    const atomic_load = defer_output and parsed.save_path != null;
    const ready_output = if (defer_output) null else openOutput(io, parsed.output, stderr_writer, .{});

    const db = sqlite_mod.openDb(parsed.disk, parsed.save_path, stderr_writer);
    defer _ = c.sqlite3_close(db);

    if (atomic_load) sqlite_mod.beginImport(db, stderr_writer);
    const start_ts = std.Io.Timestamp.now(io, .awake);
    const total_rows = pipeline.loadPipelineInputs(allocator, io, db, parsed, stderr_writer);

    const output = ready_output orelse openOutput(io, parsed.output, stderr_writer, .{ .truncate = !atomic_load });
    defer if (parsed.output != null) output.close(io);
    if (atomic_load) {
        const truncate = parsed.output != null and (output.stat(io) catch |err|
            fatal("cannot stat output file: {s}", stderr_writer, .usage, .{@errorName(err)})).kind == .file;
        sqlite_mod.commitImport(db, stderr_writer);
        if (truncate) output.setLength(io, 0) catch |err|
            fatal("cannot truncate output file: {s}", stderr_writer, .usage, .{@errorName(err)});
    }

    var buffer: [4096]u8 = undefined;
    var writer = output.writer(io, &buffer);
    const stdout_writer = &writer.interface;
    defer stdout_writer.flush() catch |err| std.log.err("failed to flush output: {}", .{err});

    const main_table = pipeline.mainTableName(parsed);
    const session = Query.init(allocator, db, stdout_writer, stderr_writer, parsed, use_table);
    if (repl) return repl_mode.runRepl(io, session, main_table, if (parsed.silent) null else total_rows);

    const is_tty = std.Io.File.isTty(std.Io.File.stderr(), io) catch false;
    if (!parsed.silent and (parsed.verbose or is_tty)) {
        const end_ts = std.Io.Timestamp.now(io, .awake);
        const elapsed_ns: i96 = end_ts.nanoseconds - start_ts.nanoseconds;
        const elapsed_ms: u64 = @intCast(@max(@as(i96, 0), @divTrunc(elapsed_ns, std.time.ns_per_ms)));
        var count_buf: [32]u8 = undefined;
        const count_str = loader.fmtThousands(&count_buf, total_rows);
        const secs = elapsed_ms / 1000;
        const frac = (elapsed_ms % 1000) / 100;
        if (is_tty and total_rows >= loader.progress_interval) {
            stderr_writer.writeAll("\r\x1b[K") catch |err| std.log.err("failed to clear progress line: {}", .{err});
        }
        stderr_writer.print("Loaded {s} rows in {d}.{d}s\n", .{ count_str, secs, frac }) catch |err| {
            std.log.err("failed to write row count: {}", .{err});
        };
        stderr_writer.flush() catch |err| std.log.err("failed to flush stderr: {}", .{err});
    }

    if (parsed.explain) session.explain(query, parsed.params, main_table);
    session.execute(query, parsed.params) catch |err| {
        stdout_writer.flush() catch |flush_err| std.log.err("failed to flush output before fatal: {}", .{flush_err});
        switch (err) {
            error.PrepareQueryFailed, error.StepFailed => sqlite_mod.fatalSqlWithContext(allocator, db, main_table, std.mem.span(c.sqlite3_errmsg(db)), stderr_writer),
            error.OutOfMemory => fatal("out of memory", stderr_writer, .csv_error, .{}),
            else => fatal("{s}", stderr_writer, .csv_error, .{@errorName(err)}),
        }
    };
}

pub fn main(init: std.process.Init.Minimal) void {
    const allocator = std.heap.c_allocator;

    setupConsoleOutput();

    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    var stderr_buf: [1024]u8 = undefined;
    var stderr_file_writer = std.Io.File.writer(std.Io.File.stderr(), io, &stderr_buf);
    const stderr_writer: *std.Io.Writer = &stderr_file_writer.interface;

    var stdout_buf: [4096]u8 = undefined;
    var stdout_file_writer = std.Io.File.writer(std.Io.File.stdout(), io, &stdout_buf);
    const stdout_writer: *std.Io.Writer = &stdout_file_writer.interface;

    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();
    const args = init.args.toSlice(args_arena.allocator()) catch
        fatal("failed to read process arguments", stderr_writer, .usage, .{});

    const args_result = args_mod.parseArgsWithSources(args_arena.allocator(), args, io) catch |err| {
        if (args_mod.errorMessage(err)) |message| fatal("{s}", stderr_writer, .usage, .{message});
        if (err == error.MissingQuery)
            stderr_writer.writeAll("error: no SQL query provided\n") catch |werr| std.log.err("failed to write error: {}", .{werr});
        args_mod.printUsage(stderr_writer) catch |werr| std.log.err("failed to write usage: {}", .{werr});
        stderr_writer.flush() catch |ferr| std.log.err("failed to flush: {}", .{ferr});
        std.process.exit(@backingInt(args_mod.ExitCode.usage));
    };

    defer stderr_writer.flush() catch |err| std.log.err("failed to flush stderr: {}", .{err});
    defer stdout_writer.flush() catch |err| std.log.err("failed to flush stdout: {}", .{err});

    var parsed = switch (args_result) {
        .help => return args_mod.printUsage(stderr_writer) catch |err| std.log.err("failed to write usage: {}", .{err}),
        .version => return stderr_writer.print("sql-pipe {s}\n", .{build_options.version}) catch |err| std.log.err("failed to write version: {}", .{err}),
        .completions => |shell| return completions_mod.generateCompletions(shell, stdout_writer) catch |err|
            std.log.err("failed to write completions: {}", .{err}),
        .inspect => |options| {
            if (options.deprecated) {
                const mode_str = @tagName(options.mode);
                stderr_writer.print("warning: --{s} is deprecated, use --inspect {s}\n", .{ mode_str, mode_str }) catch |err|
                    std.log.err("failed to write deprecation warning: {}", .{err});
                stderr_writer.flush() catch |err| std.log.err("failed to flush stderr: {}", .{err});
            }
            return inspect_mode.runInspect(allocator, io, options.mode, options.parsed, stderr_writer, stdout_writer);
        },
        .parsed, .repl => |options| options,
    };
    parsed.has_stdin = !parsed.no_stdin and !(std.Io.File.stdin().isTty(io) catch false);
    if (parsed.query_file) |path| {
        const contents = std.Io.Dir.cwd().readFileAlloc(io, path, args_arena.allocator(), .limited(10 * 1024 * 1024)) catch |err| {
            fatal("cannot read query file '{s}': {s}", stderr_writer, .usage, .{ path, @errorName(err) });
        };
        const trimmed = std.mem.trim(u8, contents, " \t\r\n");
        if (trimmed.len == 0) {
            fatal("query file '{s}' is empty", stderr_writer, .usage, .{path});
        }
        parsed.query = trimmed;
    }
    const stdout_is_tty = std.Io.File.isTty(std.Io.File.stdout(), io) catch false;
    const use_table = switch (parsed.table_mode) {
        .always => true,
        .never => false,
        .auto => stdout_is_tty and (parsed.output_format == .csv or parsed.output_format == .tsv),
    };

    run(allocator, io, parsed, stderr_writer, use_table and parsed.output == null, args_result == .repl);
}
