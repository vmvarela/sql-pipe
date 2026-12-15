const std = @import("std");
const c = @import("c");
const sqlite_mod = @import("sqlite.zig");
const visual = @import("visual.zig");

pub const Style = enum { box, markdown };

pub fn writeTable(
    allocator: std.mem.Allocator,
    stmt: *c.sqlite3_stmt,
    style: Style,
    null_value: ?[]const u8,
    writer: *std.Io.Writer,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const default_null_text = null_value orelse if (style == .box) "NULL" else "";
    const writable = c.sqlite3_stmt_readonly(stmt) == 0;
    const ncols: usize = @intCast(c.sqlite3_column_count(stmt));
    if (ncols == 0) {
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
        return;
    }

    const col_names = try a.alloc([]const u8, ncols);

    const widths = try a.alloc(usize, ncols);
    for (0..ncols) |i| {
        col_names[i] = try a.dupe(u8, sqlite_mod.columnName(stmt, @intCast(i)) orelse "");
        widths[i] = visual.visualWidth(col_names[i]);
    }
    const numeric = try a.alloc(bool, ncols);
    @memset(numeric, true);
    const has_value = try a.alloc(bool, ncols);
    @memset(has_value, false);

    var rows: std.ArrayList([]const []const u8) = .empty;
    var rc = c.sqlite3_step(stmt);
    while (rc == c.SQLITE_ROW) {
        const row = if (writable) try a.alloc([]const u8, ncols) else null;
        for (0..ncols) |i| {
            const idx: c_int = @intCast(i);
            const col_type = c.sqlite3_column_type(stmt, idx);
            const text = if (col_type == c.SQLITE_NULL) default_null_text else blk: {
                has_value[i] = true;
                if (col_type != c.SQLITE_INTEGER and col_type != c.SQLITE_FLOAT) {
                    numeric[i] = false;
                }
                break :blk sqlite_mod.columnText(stmt, idx) orelse return error.OutOfMemory;
            };
            widths[i] = @max(widths[i], visual.visualWidth(text));
            if (row) |cells| cells[i] = try a.dupe(u8, text);
        }
        if (row) |cells| try rows.append(a, cells);
        rc = c.sqlite3_step(stmt);
    }
    if (rc != c.SQLITE_DONE) return error.StepFailed;

    for (0..ncols) |i| {
        if (widths[i] == 0) widths[i] = 1;
        numeric[i] = numeric[i] and has_value[i];
    }

    if (!writable and c.sqlite3_reset(stmt) != c.SQLITE_OK) return error.StepFailed;
    if (style == .box) try writeBorder(writer, widths, "┌", "┬", "┐");
    const separator = if (style == .box) "│" else "|";
    try writeRow(writer, col_names, widths, null, separator);
    switch (style) {
        .box => try writeBorder(writer, widths, "├", "┼", "┤"),
        .markdown => try writeSeparator(writer, widths),
    }
    if (writable) {
        for (rows.items) |row| try writeRow(writer, row, widths, numeric, separator);
    } else {
        const row = try a.alloc([]const u8, ncols);
        while (true) switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => {
                for (row, 0..) |*cell, i| cell.* = sqlite_mod.columnText(stmt, @intCast(i)) orelse default_null_text;
                try writeRow(writer, row, widths, numeric, separator);
            },
            c.SQLITE_DONE => break,
            else => return error.StepFailed,
        };
    }
    if (style == .box) try writeBorder(writer, widths, "└", "┴", "┘");
}

fn writeBorder(writer: *std.Io.Writer, widths: []const usize, left: []const u8, cross: []const u8, right: []const u8) !void {
    try writer.writeAll(left);
    for (widths, 0..) |width, i| {
        if (i > 0) try writer.writeAll(cross);
        try visual.writeCharRepeated(writer, "─", width + 2);
    }
    try writer.writeAll(right);
    try writer.writeByte('\n');
}

fn writeRow(
    writer: *std.Io.Writer,
    values: []const []const u8,
    widths: []const usize,
    numeric: ?[]const bool,
    separator: []const u8,
) !void {
    try writer.writeAll(separator);
    for (values, widths, 0..) |val, width, i| {
        const padding = width -| visual.visualWidth(val);
        const right = if (numeric) |columns| columns[i] else false;
        try writer.writeByte(' ');
        if (right) try visual.writeSpaces(writer, padding);
        try writer.writeAll(val);
        if (!right) try visual.writeSpaces(writer, padding);
        try writer.writeByte(' ');
        try writer.writeAll(separator);
    }
    try writer.writeByte('\n');
}

fn writeSeparator(
    writer: *std.Io.Writer,
    widths: []const usize,
) error{WriteFailed}!void {
    try writer.writeByte('|');
    for (widths) |w| {
        try writer.writeByte(' ');
        try visual.writeCharRepeated(writer, "-", w);
        try writer.writeByte(' ');
        try writer.writeByte('|');
    }
    try writer.writeByte('\n');
}

test "Markdown retains all RETURNING rows from a single write" {
    var db: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &db));
    defer _ = c.sqlite3_close(db);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, "CREATE TABLE q(x UNIQUE)", null, null, null));
    var stmt: ?*c.sqlite3_stmt = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, "INSERT INTO q VALUES (1),(22),(NULL) RETURNING x", -1, &stmt, null));
    defer _ = c.sqlite3_finalize(stmt);
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try writeTable(std.testing.allocator, stmt.?, .markdown, "NA", &out.writer);
    try std.testing.expectEqualStrings("| x  |\n| -- |\n|  1 |\n| 22 |\n| NA |\n", out.written());
}

test "box aligns numbers and NULL independently of text columns" {
    var db: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &db));
    defer _ = c.sqlite3_close(db);
    const sql = "SELECT 1 AS num, '2' AS str UNION ALL SELECT NULL, '3'";
    var stmt: ?*c.sqlite3_stmt = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, sql, -1, &stmt, null));
    defer _ = c.sqlite3_finalize(stmt);
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try writeTable(std.testing.allocator, stmt.?, .box, "-", &out.writer);
    try std.testing.expectEqualStrings("┌─────┬─────┐\n" ++
        "│ num │ str │\n" ++
        "├─────┼─────┤\n" ++
        "│   1 │ 2   │\n" ++
        "│   - │ 3   │\n" ++
        "└─────┴─────┘\n", out.written());
}

test "box executes RETURNING once and retains every result" {
    var db: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &db));
    defer _ = c.sqlite3_close(db);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, "CREATE TABLE q(x)", null, null, null));
    var stmt: ?*c.sqlite3_stmt = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, "INSERT INTO q VALUES (1),(22) RETURNING x", -1, &stmt, null));
    defer _ = c.sqlite3_finalize(stmt);
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try writeTable(std.testing.allocator, stmt.?, .box, null, &out.writer);
    try std.testing.expectEqual(2, c.sqlite3_total_changes(db));
    try std.testing.expectEqualStrings("┌────┐\n│ x  │\n├────┤\n│  1 │\n│ 22 │\n└────┘\n", out.written());
}
