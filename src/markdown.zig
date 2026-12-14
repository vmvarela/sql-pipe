//! Markdown table output format.
//!
//! Read-only statements stream twice using O(cols) memory. Writable statements
//! run once and retain their result rows until column widths are known.

const std = @import("std");
const c = @import("c");
const sqlite_mod = @import("sqlite.zig");
const visual = @import("visual.zig");

/// Write a Markdown table from SQLite query results to the given writer.
///
/// Pre:  stmt is a valid prepared statement that has NOT been stepped yet
///       col_count = sqlite3_column_count(stmt)
/// Post: all rows are consumed via sqlite3_step, table is written to writer
///
/// Memory: uses an arena allocator internally; all memory is freed on return.
pub fn writeMarkdown(
    allocator: std.mem.Allocator,
    stmt: *c.sqlite3_stmt,
    col_count: c_int,
    null_value: ?[]const u8,
    writer: *std.Io.Writer,
) (std.mem.Allocator.Error || error{WriteFailed, StepFailed})!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const default_null_text = null_value orelse "";
    const writable = c.sqlite3_stmt_readonly(stmt) == 0;
    const ncols: usize = @intCast(col_count);
    if (ncols == 0) {
        if (writable) {
            var rc = c.sqlite3_step(stmt);
            while (rc == c.SQLITE_ROW) rc = c.sqlite3_step(stmt);
            if (rc != c.SQLITE_DONE) return error.StepFailed;
        }
        return;
    }

    // 1. Collect column names (duped for safety)
    const col_names = try a.alloc([]const u8, ncols);
    for (0..ncols) |i| {
        col_names[i] = try a.dupe(u8, sqlite_mod.columnName(stmt, @intCast(i)) orelse "");
    }

    // 2. Pass 1: Compute column widths and detect numeric columns
    const widths = try a.alloc(usize, ncols);
    for (0..ncols) |i| {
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

    // Minimum width of 1 to avoid zero-width columns
    for (0..ncols) |i| {
        if (widths[i] == 0) widths[i] = 1;
        numeric[i] = numeric[i] and has_value[i];
    }

    if (!writable and c.sqlite3_reset(stmt) != c.SQLITE_OK) return error.StepFailed;
    try writeRow(writer, col_names, widths, null);
    try writeSeparator(writer, widths, numeric);
    if (writable) {
        for (rows.items) |row| try writeRow(writer, row, widths, numeric);
        return;
    }

    const row = try a.alloc([]const u8, ncols);
    rc = c.sqlite3_step(stmt);
    while (rc == c.SQLITE_ROW) {
        for (row, 0..) |*cell, i| cell.* = sqlite_mod.columnText(stmt, @intCast(i)) orelse default_null_text;
        try writeRow(writer, row, widths, numeric);
        rc = c.sqlite3_step(stmt);
    }
    if (rc != c.SQLITE_DONE) return error.StepFailed;
}

/// Write a header or data row with pipe-delimited cells.
/// When `numeric` is null, all cells are left-aligned (used for header).
fn writeRow(
    writer: *std.Io.Writer,
    values: []const []const u8,
    widths: []const usize,
    numeric: ?[]const bool,
) error{WriteFailed}!void {
    try writer.writeByte('|');
    for (values, 0..) |val, i| {
        try writer.writeByte(' ');
        const w = widths[i];
        const vw = visual.visualWidth(val);
        const padding = w - vw;
        if (numeric != null and numeric.?[i]) {
            try visual.writeSpaces(writer, padding);
            try writer.writeAll(val);
        } else {
            try writer.writeAll(val);
            try visual.writeSpaces(writer, padding);
        }
        try writer.writeByte(' ');
        try writer.writeByte('|');
    }
    try writer.writeByte('\n');
}

/// Write the header separator line: |------|------|
/// Dashes fill the column width (plus 1 space padding each side).
fn writeSeparator(
    writer: *std.Io.Writer,
    widths: []const usize,
    numeric: []const bool,
) error{WriteFailed}!void {
    _ = numeric;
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
    try writeMarkdown(std.testing.allocator, stmt.?, 1, "NA", &out.writer);
    try std.testing.expectEqualStrings("| x  |\n| -- |\n|  1 |\n| 22 |\n| NA |\n", out.written());
}
