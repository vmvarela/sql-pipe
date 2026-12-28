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
    headers: []const []const u8 = &.{},
    disk: bool = false,
};

pub const Cell = union(enum) {
    null,
    integer: i64,
    real: f64,
    text: []const u8,
    blob: []const u8,
};

/// Values borrow SQLite memory and are valid only until the cursor advances or closes.
/// Copy any text or blob that needs to outlive the row.
pub const Row = struct {
    stmt: *c.sqlite3_stmt,

    pub fn cell(self: Row, index: usize) !Cell {
        if (index >= @as(usize, @intCast(c.sqlite3_column_count(self.stmt)))) return error.InvalidColumn;
        const i: c_int = @intCast(index);
        return switch (c.sqlite3_column_type(self.stmt, i)) {
            c.SQLITE_NULL => .null,
            c.SQLITE_INTEGER => .{ .integer = c.sqlite3_column_int64(self.stmt, i) },
            c.SQLITE_FLOAT => .{ .real = c.sqlite3_column_double(self.stmt, i) },
            c.SQLITE_TEXT => blk: {
                const ptr = c.sqlite3_column_text(self.stmt, i);
                const len: usize = @intCast(c.sqlite3_column_bytes(self.stmt, i));
                if (ptr == null) return error.OutOfMemory;
                break :blk .{ .text = ptr[0..len] };
            },
            c.SQLITE_BLOB => blk: {
                const ptr = c.sqlite3_column_blob(self.stmt, i);
                const len: usize = @intCast(c.sqlite3_column_bytes(self.stmt, i));
                if (len == 0) break :blk .{ .blob = &.{} };
                if (ptr == null) return error.OutOfMemory;
                const bytes: [*]const u8 = @ptrCast(ptr);
                break :blk .{ .blob = bytes[0..len] };
            },
            else => unreachable,
        };
    }
};

pub const Cursor = struct {
    db: *c.sqlite3,
    stmt: *c.sqlite3_stmt,
    state: enum { ready, done, failed } = .ready,

    pub fn deinit(self: *Cursor) void {
        _ = c.sqlite3_finalize(self.stmt);
        _ = c.sqlite3_close(self.db);
        self.* = undefined;
    }

    pub fn columnCount(self: Cursor) usize {
        return @intCast(c.sqlite3_column_count(self.stmt));
    }

    pub fn columnName(self: Cursor, index: usize) ?[]const u8 {
        if (index >= self.columnCount()) return null;
        return sqlite.columnName(self.stmt, @intCast(index));
    }

    /// null means successful completion; a failed cursor keeps returning StepFailed.
    pub fn next(self: *Cursor) error{StepFailed}!?Row {
        switch (self.state) {
            .done => return null,
            .failed => return error.StepFailed,
            .ready => {},
        }
        switch (c.sqlite3_step(self.stmt)) {
            c.SQLITE_ROW => return .{ .stmt = self.stmt },
            c.SQLITE_DONE => {
                self.state = .done;
                return null;
            },
            else => {
                self.state = .failed;
                return error.StepFailed;
            },
        }
    }
};

/// Experimental JSON-only API. The caller owns the cursor and must call deinit().
/// Input and query strings are borrowed for the duration of this call only.
pub fn queryJson(allocator: std.mem.Allocator, io: std.Io, source: Source, sql: []const u8, options: Options) !Cursor {
    if (std.mem.indexOfScalar(u8, options.table, 0) != null or
        std.mem.indexOfScalar(u8, sql, 0) != null) return error.InvalidArgument;
    const owned: ?[]u8 = switch (source) {
        .json => null,
        .file => |path| try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(options.max_body_size)),
        .url => |url| blk: {
            var status: ?u16 = null;
            const fetched = try http.fetchUrl(allocator, io, url, options.headers, options.max_body_size, &status);
            if (fetched.next_link) |owned| allocator.free(owned);
            allocator.free(fetched.final_url);
            break :blk fetched.body;
        },
    };
    defer if (owned) |data| allocator.free(data);
    const input: []const u8 = if (owned) |data| data else source.json;
    if (input.len > options.max_body_size) return error.InputTooLarge;

    var diagnostics = std.Io.Writer.Discarding.init(&.{});
    const db = try sqlite.tryOpenDb(options.disk, null, &diagnostics.writer);
    errdefer _ = c.sqlite3_close(db);
    _ = try json.tryLoadJson(allocator, input, db, options.table, options.max_rows, options.json_path, &diagnostics.writer);

    if (c.sqlite3_set_authorizer(db, authorize, null) != c.SQLITE_OK) return error.SqlFailed;
    const prepared = sqlite.prepareQuery(allocator, db, sql, true) catch |err| {
        if (err == error.PrepareQueryFailed and c.sqlite3_errcode(db) == c.SQLITE_AUTH)
            return error.ReadOnlyQueryRequired;
        return err;
    };
    const stmt = prepared orelse return error.EmptyQuery;
    errdefer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_stmt_readonly(stmt) == 0) return error.ReadOnlyQueryRequired;
    return .{ .db = db, .stmt = stmt };
}

fn authorize(_: ?*anyopaque, action: c_int, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8) callconv(.c) c_int {
    return switch (action) {
        c.SQLITE_SELECT, c.SQLITE_READ, c.SQLITE_FUNCTION, c.SQLITE_RECURSIVE => c.SQLITE_OK,
        else => c.SQLITE_DENY,
    };
}
