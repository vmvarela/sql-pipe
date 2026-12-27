const std = @import("std");
const c = @import("c");
const json = @import("json.zig");
const http = @import("http.zig");
const sqlite = @import("sqlite.zig");

pub const Source = union(enum) {
    json: []const u8,
    file: []const u8,
    url: []const u8,
};

pub const Options = struct {
    table: []const u8 = "t",
    json_path: ?[]const u8 = null,
    max_rows: ?usize = null,
    max_body_size: usize = 100 * 1024 * 1024,
    max_result_rows: usize = 100_000,
    max_result_bytes: usize = 100 * 1024 * 1024,
    headers: []const []const u8 = &.{},
};

pub const Cell = union(enum) {
    null,
    integer: i64,
    real: f64,
    text: []const u8,
    blob: []const u8,
};

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    columns: []const []const u8,
    rows: []const []const Cell,

    pub fn deinit(self: *Result) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Experimental JSON-only API. Returns owned rows; release with Result.deinit().
/// Input and query strings are borrowed for the duration of this call only.
pub fn queryJson(allocator: std.mem.Allocator, io: std.Io, source: Source, sql: []const u8, options: Options) !Result {
    const owned: ?[]u8 = switch (source) {
        .json => null,
        .file => |path| try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(options.max_body_size)),
        .url => |url| blk: {
            var status: ?u16 = null;
            const fetched = try http.fetchUrl(allocator, io, url, options.headers, options.max_body_size, &status);
            break :blk fetched.body;
        },
    };
    defer if (owned) |data| allocator.free(data);
    const input: []const u8 = if (owned) |data| data else source.json;
    if (input.len > options.max_body_size) return error.InputTooLarge;
    if (std.mem.indexOfScalar(u8, options.table, 0) != null or
        std.mem.indexOfScalar(u8, sql, 0) != null) return error.InvalidArgument;

    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    if (c.sqlite3_open(":memory:", &db) != c.SQLITE_OK) return error.SqlFailed;
    var diagnostics = std.Io.Writer.Discarding.init(&.{});
    _ = try json.tryLoadJson(allocator, input, db.?, options.table, options.max_rows, options.json_path, &diagnostics.writer);

    if (c.sqlite3_set_authorizer(db, authorize, null) != c.SQLITE_OK) return error.SqlFailed;
    const prepared = sqlite.prepareQuery(allocator, db.?, sql, true) catch |err| {
        if (err == error.PrepareQueryFailed and c.sqlite3_errcode(db) == c.SQLITE_AUTH)
            return error.ReadOnlyQueryRequired;
        return err;
    };
    const stmt = prepared orelse return error.EmptyQuery;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_stmt_readonly(stmt) == 0) return error.ReadOnlyQueryRequired;
    const count: usize = @intCast(c.sqlite3_column_count(stmt));

    var result: Result = .{
        .arena = std.heap.ArenaAllocator.init(allocator),
        .columns = &.{},
        .rows = &.{},
    };
    errdefer result.deinit();
    const a = result.arena.allocator();
    var remaining = options.max_result_bytes;
    try charge(&remaining, count * @sizeOf([]const u8));
    const columns = try a.alloc([]const u8, count);
    for (columns, 0..) |*column, i| {
        const name = sqlite.columnName(stmt, @intCast(i)) orelse return error.SqlFailed;
        try charge(&remaining, name.len);
        column.* = try a.dupe(u8, name);
    }

    var rows: std.ArrayList([]const Cell) = .empty;
    while (true) switch (c.sqlite3_step(stmt)) {
        c.SQLITE_ROW => {
            if (rows.items.len >= options.max_result_rows) return error.ResultLimitExceeded;
            try charge(&remaining, count * @sizeOf(Cell) + @sizeOf([]const Cell));
            const row = try a.alloc(Cell, count);
            for (row, 0..) |*cell, i| cell.* = try readCell(a, stmt, @intCast(i), &remaining);
            try rows.append(a, row);
        },
        c.SQLITE_DONE => break,
        else => return error.StepFailed,
    };
    result.columns = columns;
    result.rows = try rows.toOwnedSlice(a);
    return result;
}

fn authorize(_: ?*anyopaque, action: c_int, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8) callconv(.c) c_int {
    return switch (action) {
        c.SQLITE_SELECT, c.SQLITE_READ, c.SQLITE_FUNCTION, c.SQLITE_RECURSIVE => c.SQLITE_OK,
        else => c.SQLITE_DENY,
    };
}

fn charge(remaining: *usize, bytes: usize) error{ResultLimitExceeded}!void {
    if (bytes > remaining.*) return error.ResultLimitExceeded;
    remaining.* -= bytes;
}

fn readCell(a: std.mem.Allocator, stmt: *c.sqlite3_stmt, index: c_int, remaining: *usize) !Cell {
    return switch (c.sqlite3_column_type(stmt, index)) {
        c.SQLITE_NULL => .null,
        c.SQLITE_INTEGER => .{ .integer = c.sqlite3_column_int64(stmt, index) },
        c.SQLITE_FLOAT => .{ .real = c.sqlite3_column_double(stmt, index) },
        c.SQLITE_TEXT => blk: {
            const ptr = c.sqlite3_column_text(stmt, index);
            const len: usize = @intCast(c.sqlite3_column_bytes(stmt, index));
            if (ptr == null) return error.OutOfMemory;
            try charge(remaining, len);
            break :blk .{ .text = try a.dupe(u8, ptr[0..len]) };
        },
        c.SQLITE_BLOB => blk: {
            const ptr = c.sqlite3_column_blob(stmt, index);
            const len: usize = @intCast(c.sqlite3_column_bytes(stmt, index));
            if (len == 0) break :blk .{ .blob = &.{} };
            if (ptr == null) return error.OutOfMemory;
            const bytes: [*]const u8 = @ptrCast(ptr);
            try charge(remaining, len);
            break :blk .{ .blob = try a.dupe(u8, bytes[0..len]) };
        },
        else => unreachable,
    };
}
