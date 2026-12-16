const std = @import("std");
const c = @import("c");
const args_mod = @import("../args.zig");
const sqlite_mod = @import("../sqlite.zig");
const pipeline = @import("../pipeline.zig");
const loader = @import("../loader.zig");
const builtin = @import("builtin");

const c_stdio = if (builtin.target.os.tag == .windows) @import("c_stdio") else struct {};

const ParsedArgs = args_mod.ParsedArgs;
const fatal = sqlite_mod.fatal;
const printSqlError = sqlite_mod.printSqlError;
const fmtThousands = loader.fmtThousands;

const Query = @import("../query.zig");

fn readLine(reader: anytype, stderr: *std.Io.Writer, prompt: []const u8, buffer: []u8) ?[]const u8 {
    stderr.writeAll(prompt) catch return null;
    stderr.flush() catch return null;
    var len: usize = 0;
    while (len < buffer.len) {
        const byte: u8 = if (builtin.target.os.tag == .windows) blk: {
            const ch = c_stdio.getc(c_stdio.__acrt_iob_func(0));
            if (ch == -1) break;
            break :blk @intCast(ch);
        } else reader.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return null,
        };
        if (byte == '\n') {
            const line = buffer[0..len];
            // Windows getc already translates CRLF in text mode.
            if (builtin.target.os.tag == .windows) return line;
            return std.mem.cutSuffix(u8, line, "\r") orelse line;
        }
        buffer[len] = byte;
        len += 1;
    }
    if (len == 0) return null;
    if (len == buffer.len)
        stderr.print("warning: input line truncated at {d} bytes\n", .{len}) catch return null;
    return buffer[0..len];
}

const Repl = struct {
    query: Query,
    main_table: []const u8,

    fn execute(self: Repl, sql: []const u8) void {
        const q = self.query;
        defer q.out.flush() catch |err| std.log.err("failed to flush stdout: {}", .{err});
        q.executeScript(sql) catch |err| switch (err) {
            error.PrepareQueryFailed, error.StepFailed => printSqlError(q.allocator, q.db, self.main_table, std.mem.span(c.sqlite3_errmsg(q.db)), q.err),
            else => q.err.print("error: {s}\n", .{@errorName(err)}) catch |write_err|
                std.log.err("failed to write error message: {}", .{write_err}),
        };
    }

    fn handleDotCommand(self: Repl, io: std.Io, command: []const u8) void {
        const allocator = self.query.allocator;
        const stderr_writer = self.query.err;
        const trimmed = command;
        const first_space = std.mem.findAny(u8, trimmed, " \t");
        const cmd = if (first_space) |pos| trimmed[1..pos] else trimmed[1..];
        const arg = if (first_space) |pos| std.mem.trim(u8, trimmed[pos + 1 ..], " \t\r\n") else null;

        if (std.mem.eql(u8, cmd, "help")) {
            stderr_writer.writeAll(
                \\.help                Show this help
                \\.tables              List all table names
                \\.schema [table]      Show CREATE TABLE DDL (all tables if no name given)
                \\.read <file>         Load and execute queries from file
                \\.exit, .quit, .q     Exit the REPL
            ) catch |err| std.log.err("failed to write help text: {}", .{err});
            stderr_writer.flush() catch |err| std.log.err("failed to flush stderr: {}", .{err});
            return;
        }
        if (std.mem.eql(u8, cmd, "tables")) {
            self.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name");
            return;
        }
        if (std.mem.eql(u8, cmd, "schema")) {
            if (arg) |table_name| {
                const sql = std.fmt.allocPrint(allocator, "SELECT sql FROM sqlite_master WHERE type='table' AND name={f}", .{sqlite_mod.literal(table_name)}) catch
                    fatal("out of memory", stderr_writer, .csv_error, .{});
                defer allocator.free(sql);
                self.execute(sql);
            } else {
                self.execute("SELECT sql FROM sqlite_master WHERE type='table'");
            }
            return;
        }
        if (std.mem.eql(u8, cmd, "read")) {
            if (arg == null or arg.?.len == 0) {
                stderr_writer.print("usage: .read <file>\n", .{}) catch |err|
                    std.log.err("failed to write usage message: {}", .{err});
                return;
            }
            const file_contents = std.Io.Dir.cwd().readFileAlloc(io, arg.?, allocator, .limited(10 * 1024 * 1024)) catch |err| {
                stderr_writer.print("error reading file '{s}': {s}\n", .{ arg.?, @errorName(err) }) catch |write_err|
                    std.log.err("failed to write file read error: {}", .{write_err});
                return;
            };
            defer allocator.free(file_contents);
            self.execute(file_contents);
            return;
        }
        stderr_writer.print("unknown command: {s}\n", .{command}) catch |err|
            std.log.err("failed to write unknown command message: {}", .{err});
        return;
    }
};

pub fn runRepl(
    allocator: std.mem.Allocator,
    io: std.Io,
    parsed: ParsedArgs,
    stderr_writer: *std.Io.Writer,
    stdout_writer: *std.Io.Writer,
    use_table: bool,
) void {
    const db = sqlite_mod.openDb(parsed.disk, parsed.save_path, stderr_writer);
    defer _ = c.sqlite3_close(db);

    const total_rows = pipeline.loadPipelineInputs(allocator, io, db, parsed, stderr_writer);

    if (!parsed.silent) {
        var count_buf: [32]u8 = undefined;
        const count_str = fmtThousands(&count_buf, total_rows);
        stderr_writer.print("Loaded {s} rows\n", .{count_str}) catch |err| {
            std.log.err("failed to write row count: {}", .{err});
        };
        stderr_writer.flush() catch |err| std.log.err("failed to flush stderr: {}", .{err});
    }

    const repl: Repl = .{
        .query = Query.init(allocator, db, stdout_writer, stderr_writer, parsed, use_table),
        .main_table = pipeline.mainTableName(parsed),
    };
    var line_buf: [8192]u8 = undefined;

    var stdin_buf: [8192]u8 = undefined;
    var stdin_r = if (builtin.target.os.tag != .windows) std.Io.File.reader(std.Io.File.stdin(), io, &stdin_buf) else {};

    stderr_writer.writeAll("Entering interactive mode. Type .exit, .quit, Ctrl-D, or Ctrl-C to quit.\n") catch |err|
        std.log.err("failed to write REPL banner: {}", .{err});
    stderr_writer.flush() catch |err| std.log.err("failed to flush stderr: {}", .{err});

    var ml_buf: std.ArrayList(u8) = .empty;
    defer ml_buf.deinit(allocator);

    while (true) {
        const prompt = if (ml_buf.items.len > 0) "...> " else "sql> ";
        const content = readLine(&stdin_r, stderr_writer, prompt, &line_buf) orelse break;
        const trimmed = std.mem.trim(u8, content, " \t");

        if (std.mem.eql(u8, trimmed, ".exit") or std.mem.eql(u8, trimmed, ".quit") or std.mem.eql(u8, trimmed, ".q")) break;

        if (ml_buf.items.len == 0) {
            if (trimmed.len == 0) continue;
            if (trimmed[0] == '.') {
                repl.handleDotCommand(io, trimmed);
                continue;
            }
        } else ml_buf.append(allocator, '\n') catch break;
        ml_buf.appendSlice(allocator, content) catch break;
        ml_buf.append(allocator, 0) catch break;
        const complete = c.sqlite3_complete(ml_buf.items.ptr) != 0;
        _ = ml_buf.pop();
        if (!complete) continue;

        repl.execute(ml_buf.items);
        ml_buf.clearRetainingCapacity();
    }
}
