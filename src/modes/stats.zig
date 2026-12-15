const std = @import("std");
const c = @import("c");
const sqlite_mod = @import("../sqlite.zig");
const args_mod = @import("../args.zig");
const table = @import("../table.zig");

const ExitCode = args_mod.ExitCode;
const fatal = sqlite_mod.fatal;

pub fn printTableStats(
    allocator: std.mem.Allocator,
    db: *c.sqlite3,
    table_name: []const u8,
    stdout_writer: *std.Io.Writer,
    stderr_writer: *std.Io.Writer,
) void {
    const info = sqlite_mod.getTableColumnsWithTypes(allocator, db, table_name, stderr_writer);
    defer info.deinit(allocator);
    if (info.names.len == 0) return;

    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(allocator);
    sql.appendSlice(allocator, "SELECT \"column\", \"type\", \"non-null\", \"min\", \"max\", \"mean\" FROM (") catch
        fatal("out of memory", stderr_writer, .csv_error, .{});

    for (info.names, info.types, 0..) |name, kind, i| {
        if (i > 0) sql.appendSlice(allocator, " UNION ALL ") catch fatal("out of memory", stderr_writer, .csv_error, .{});
        sql.print(allocator,
            \\SELECT {[0]f} AS "column", {[1]f} AS "type", COUNT({[2]f}) AS "non-null",
            \\       MIN({[2]f}) AS "min", MAX({[2]f}) AS "max",
            \\       CASE WHEN {[1]f} IN ('INTEGER','REAL') THEN CAST(AVG({[2]f}) AS TEXT) ELSE '' END AS "mean",
            \\       {[3]d} AS "cid" FROM {[4]f}
        , .{ sqlite_mod.literal(name), sqlite_mod.literal(kind), sqlite_mod.identifier(name), i, sqlite_mod.identifier(table_name) }) catch
            fatal("out of memory", stderr_writer, .csv_error, .{});
    }
    sql.appendSlice(allocator, ") ORDER BY \"cid\"\x00") catch fatal("out of memory", stderr_writer, .csv_error, .{});

    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql.items.ptr, -1, &stmt, null) != c.SQLITE_OK)
        fatal("failed to prepare stats query", stderr_writer, .sql_error, .{});

    defer _ = c.sqlite3_finalize(stmt);
    table.writeTable(allocator, stmt.?, .box, null, stdout_writer) catch |err| {
        std.log.err("failed to write stats table: {}", .{err});
        std.process.exit(@backingInt(ExitCode.usage));
    };
}
