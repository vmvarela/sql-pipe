const std = @import("std");
const c = @import("c");
const args = @import("args.zig");
const sqlite = @import("sqlite.zig");
const format = @import("format.zig");
const table = @import("table.zig");

const Query = @This();
const Writer = std.Io.Writer;

allocator: std.mem.Allocator,
db: *c.sqlite3,
out: *Writer,
err: *Writer,
output: format.OutputFormat,
options: format.WriteOpts,
use_table: bool,
checksum: bool,

pub fn init(allocator: std.mem.Allocator, db: *c.sqlite3, out: *Writer, err: *Writer, parsed: args.ParsedArgs, use_table: bool) Query {
    return .{
        .allocator = allocator,
        .db = db,
        .out = out,
        .err = err,
        .output = parsed.output_format,
        .options = parsed.write_options,
        .use_table = use_table,
        .checksum = parsed.checksum,
    };
}

pub fn explain(self: Query, sql: []const u8, params: []const args.SqlParam, main_table: []const u8) void {
    const plan = std.fmt.allocPrintSentinel(self.allocator, "EXPLAIN QUERY PLAN {s}", .{sql}, 0) catch
        sqlite.fatal("out of memory", self.err, .csv_error, .{});
    defer self.allocator.free(plan);
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(self.db, plan.ptr, -1, &stmt, null) != c.SQLITE_OK)
        sqlite.fatalSqlWithContext(self.allocator, self.db, main_table, std.mem.span(c.sqlite3_errmsg(self.db)), self.err);
    defer _ = c.sqlite3_finalize(stmt);
    sqlite.bindParams(self.allocator, self.db, self.err, stmt, params);
    while (true) switch (c.sqlite3_step(stmt)) {
        c.SQLITE_ROW => self.err.print("QUERY PLAN: {s}\n", .{sqlite.columnText(stmt.?, 3) orelse ""}) catch |err|
            std.log.err("failed to write query plan: {}", .{err}),
        c.SQLITE_DONE => break,
        else => sqlite.fatalSqlWithContext(self.allocator, self.db, main_table, std.mem.span(c.sqlite3_errmsg(self.db)), self.err),
    };
    self.err.flush() catch |err| std.log.err("failed to flush stderr after query plan: {}", .{err});
}

pub fn execute(self: Query, sql: []const u8, params: []const args.SqlParam) !void {
    const query = try self.allocator.dupeSentinel(u8, sql, 0);
    defer self.allocator.free(query);
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(self.db, query.ptr, -1, &stmt, null) != c.SQLITE_OK)
        return error.PrepareQueryFailed;
    defer _ = c.sqlite3_finalize(stmt);
    sqlite.bindParams(self.allocator, self.db, self.err, stmt, params);
    if (stmt == null and self.aligned()) return;
    try self.writeResults(stmt);
}

pub fn executeScript(self: Query, sql: []const u8) !void {
    const script = try self.allocator.dupeSentinel(u8, sql, 0);
    defer self.allocator.free(script);
    var remaining: [*c]const u8 = script.ptr;
    while (remaining[0] != 0) {
        var prepared: ?*c.sqlite3_stmt = null;
        var tail: [*c]const u8 = null;
        if (c.sqlite3_prepare_v2(self.db, remaining, -1, &prepared, &tail) != c.SQLITE_OK)
            return error.PrepareQueryFailed;
        const stmt = prepared orelse break;
        defer _ = c.sqlite3_finalize(stmt);
        remaining = tail;

        if (c.sqlite3_column_count(stmt) == 0) {
            if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
            continue;
        }
        var result = self;
        if (self.aligned() and c.sqlite3_stmt_readonly(stmt) == 0) {
            result.use_table = false;
            result.output = .csv;
        }
        try result.writeResults(stmt);
    }
}

fn aligned(self: Query) bool {
    return self.use_table or self.output == .markdown;
}

fn writeResults(self: Query, stmt: ?*c.sqlite3_stmt) !void {
    if (!self.checksum) return self.render(stmt, self.out);

    var buffer = Writer.Allocating.init(self.allocator);
    defer buffer.deinit();
    try self.render(stmt, &buffer.writer);
    const bytes = buffer.writer.buffered();
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    try self.out.writeAll(bytes);
    try self.err.print("checksum: {s}\n", .{std.fmt.bytesToHex(hash, .lower)});
    try self.err.flush();
}

fn render(self: Query, stmt: ?*c.sqlite3_stmt, writer: *Writer) !void {
    if (self.aligned()) {
        const style: table.Style = if (self.use_table) .box else .markdown;
        return table.writeTable(self.allocator, stmt.?, style, self.options.null_value, writer);
    }

    const count = if (stmt) |s| c.sqlite3_column_count(s) else 0;
    var output: format.OutputWriter = .{ .format = self.output, .opts = self.options };
    defer output.deinit(self.allocator);
    try output.begin(self.allocator, stmt, count, writer);
    if (stmt) |s| {
        while (true) switch (c.sqlite3_step(s)) {
            c.SQLITE_ROW => try output.writeRow(s, writer),
            c.SQLITE_DONE => break,
            else => return error.StepFailed,
        };
    }
    try output.end(writer);
}
