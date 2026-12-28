//! JSON and NDJSON I/O — input loading and output formatting.
//!
//! Input
//! ─────
//!   loadJsonInput    — read all of `reader` as a JSON array of objects or
//!                      one root object, create table `t` in `db`, and insert every row.
//!   loadNdjsonInput  — stream `reader` line-by-line as NDJSON objects,
//!                      create table `t` in `db`, and insert every row.
//!
//! Output
//! ──────
//!   writeJsonString  — emit a JSON string literal with RFC 8259 escaping.
//!   printJsonRow     — emit one SQLite result row as a JSON object.
//!   printNdjsonRow   — emit one SQLite result row as an NDJSON line.
//!
//! Shared helpers
//! ──────────────
//!   bindJsonValue      — bind a std.json.Value to a prepared-statement parameter.
//!   insertRowFromJson  — bind all fields of a JSON object and step the statement.
//!   readLine           — read one line from a reader (also used by runColumns in main).

const std = @import("std");
const c = @import("c");

const sqlite_helpers = @import("sqlite.zig");

const createAllTextTable = sqlite_helpers.createAllTextTable;
const prepareInsertStmt = sqlite_helpers.prepareInsertStmt;
const beginTransaction = sqlite_helpers.beginTransaction;
const commitTransaction = sqlite_helpers.commitTransaction;
const fatal = sqlite_helpers.fatal;
const ExitCode = sqlite_helpers.ExitCode;
const sqlite_static = sqlite_helpers.sqlite_static;

// ─── Shared helpers ───────────────────────────────────

/// Read one line from reader, stripping the line terminator (LF and optional preceding CR).
///
/// Pre:  reader is positioned at the start of the next line (or EOF)
/// Post: result = null  ⟺  reader was at EOF before any bytes were read
///       result = line  ⟺  bytes up to (but not including) the next '\n' are returned;
///                         trailing '\r' before the '\n' is stripped; heap-allocated
pub fn readLine(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
) (std.mem.Allocator.Error || error{ReadFailed})!?[]u8 {
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(allocator);
    var got_any = false;
    while (true) {
        const byte = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => {
                if (!got_any) {
                    line.deinit(allocator);
                    return null;
                }
                break;
            },
            error.ReadFailed => return error.ReadFailed,
        };
        got_any = true;
        if (byte == '\n') break;
        try line.append(allocator, byte);
    }
    // Strip trailing \r for \r\n line endings
    if (line.items.len > 0 and line.items[line.items.len - 1] == '\r') {
        line.items.len -= 1;
    }
    const result = try line.toOwnedSlice(allocator);
    return result;
}

/// bindJsonValue(allocator, stmt, col_idx, value, deferred_allocs) → void
///
/// Pre:  stmt is a prepared statement; col_idx ≥ 1
///       deferred_allocs collects allocations to keep alive until the bindings are cleared
/// Post: value is bound to parameter col_idx:
///         .null           → sqlite3_bind_null
///         .bool           → sqlite3_bind_int64  (1 / 0)
///         .integer        → sqlite3_bind_int64
///         .float          → sqlite3_bind_double
///         .number_string  → sqlite3_bind_text  (STATIC; caller owns the string)
///         .string         → sqlite3_bind_text  (STATIC; caller owns the string)
///         .array/.object  → sqlite3_bind_text  (JSON-serialised; owned by deferred_allocs)
///       error.BindFailed on any sqlite3_bind_* failure
pub fn bindJsonValue(
    allocator: std.mem.Allocator,
    stmt: *c.sqlite3_stmt,
    col_idx: c_int,
    value: std.json.Value,
    deferred_allocs: *std.ArrayList([]u8),
) (error{BindFailed} || std.mem.Allocator.Error)!void {
    switch (value) {
        .null => {
            if (c.sqlite3_bind_null(stmt, col_idx) != c.SQLITE_OK) return error.BindFailed;
        },
        .bool => |b| {
            if (c.sqlite3_bind_int64(stmt, col_idx, if (b) 1 else 0) != c.SQLITE_OK) return error.BindFailed;
        },
        .integer => |n| {
            if (c.sqlite3_bind_int64(stmt, col_idx, n) != c.SQLITE_OK) return error.BindFailed;
        },
        .float => |f| {
            if (c.sqlite3_bind_double(stmt, col_idx, f) != c.SQLITE_OK) return error.BindFailed;
        },
        .number_string => |s| {
            if (c.sqlite3_bind_text(stmt, col_idx, s.ptr, @intCast(s.len), sqlite_static) != c.SQLITE_OK)
                return error.BindFailed;
        },
        .string => |s| {
            if (c.sqlite3_bind_text(stmt, col_idx, s.ptr, @intCast(s.len), sqlite_static) != c.SQLITE_OK)
                return error.BindFailed;
        },
        .array, .object => {
            // Keep the serialized text alive until the caller clears the binding.
            const serialized = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(value, .{})});
            deferred_allocs.append(allocator, serialized) catch |err| {
                allocator.free(serialized);
                return err;
            };
            if (c.sqlite3_bind_text(stmt, col_idx, serialized.ptr, @intCast(serialized.len), sqlite_static) != c.SQLITE_OK)
                return error.BindFailed;
        },
    }
}

/// insertRowFromJson(allocator, stmt, cols, obj) → void
///
/// Pre:  stmt is a prepared INSERT with cols.len parameters, ready for reset
///       cols is the ordered list of column names used to look up values in obj
///       obj is a JSON object
/// Post: each column in cols was inserted from obj (SQL NULL when the key is absent);
///       parameter bindings are cleared on success and error
///       error.BindFailed / error.StepFailed on SQLite errors
pub fn insertRowFromJson(
    allocator: std.mem.Allocator,
    stmt: *c.sqlite3_stmt,
    cols: []const []const u8,
    obj: std.json.ObjectMap,
) (error{ BindFailed, StepFailed } || std.mem.Allocator.Error)!void {
    _ = c.sqlite3_reset(stmt);

    var deferred_allocs: std.ArrayList([]u8) = .empty;
    defer {
        // SQLITE_STATIC values must outlive their bindings, not just sqlite3_step.
        _ = c.sqlite3_clear_bindings(stmt);
        for (deferred_allocs.items) |s| allocator.free(s);
        deferred_allocs.deinit(allocator);
    }

    for (cols, 0..) |col, j| {
        const col_idx: c_int = @intCast(j + 1);
        if (obj.get(col)) |val| {
            try bindJsonValue(allocator, stmt, col_idx, val, &deferred_allocs);
        } else {
            if (c.sqlite3_bind_null(stmt, col_idx) != c.SQLITE_OK) return error.BindFailed;
        }
    }

    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
}

test "JSON insert clears parameter bindings on success and SQL error" {
    const allocator = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"name\":\"Ada\"}", .{});
    defer parsed.deinit();

    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &db));
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, "CREATE TABLE t (name TEXT UNIQUE)", null, null, null));

    var stmt: ?*c.sqlite3_stmt = null;
    defer _ = c.sqlite3_finalize(stmt);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, "INSERT INTO t VALUES (?1)", -1, &stmt, null));

    for (0..2) |attempt| {
        const result = insertRowFromJson(allocator, stmt.?, &.{"name"}, parsed.value.object);
        if (attempt == 0) {
            try result;
        } else {
            try std.testing.expectError(error.StepFailed, result);
            try std.testing.expectEqual(c.SQLITE_CONSTRAINT, c.sqlite3_errcode(db));
        }

        const expanded = c.sqlite3_expanded_sql(stmt);
        defer c.sqlite3_free(expanded);
        try std.testing.expect(expanded != null);
        try std.testing.expectEqualStrings("INSERT INTO t VALUES (NULL)", std.mem.span(expanded));
    }
}

/// navigateJsonPath(value, path, stderr_writer) → std.json.Value
///
/// Pre:  value is a parsed JSON value; path is a non-empty dot-separated key sequence
/// Post: returns the JSON value at the given path
///       returns an error if any segment is empty, not found, or not an object
fn navigateJsonPath(
    value: std.json.Value,
    path: []const u8,
    stderr_writer: *std.Io.Writer,
) !std.json.Value {
    var current = value;
    var remaining = path;
    while (remaining.len > 0) {
        const dot = std.mem.indexOfScalar(u8, remaining, '.') orelse remaining.len;
        const key = remaining[0..dot];
        remaining = if (dot < remaining.len) remaining[dot + 1 ..] else &.{};
        if (key.len == 0)
            return invalidJson("--json-path '{s}': empty key segment (check for double dots or leading/trailing dots)", stderr_writer, .{path});
        const obj = switch (current) {
            .object => |o| o,
            else => return invalidJson("--json-path '{s}': '{s}' is not an object", stderr_writer, .{ path, key }),
        };
        current = obj.get(key) orelse
            return invalidJson("--json-path '{s}': key '{s}' not found in JSON document", stderr_writer, .{ path, key });
    }
    return current;
}

/// Borrowed rows selected from the parsed JSON value and their first object.
pub const FirstJsonResult = struct {
    rows: []const std.json.Value,
    first_obj: ?std.json.ObjectMap,
};

/// Navigate a parsed JSON value to an array, or borrow its root object as one row.
/// `--json-path` always requires an array. Returns `first_obj = null` for empty arrays.
pub fn firstJsonObject(
    parsed_value: *const std.json.Value,
    json_path: ?[]const u8,
    stderr_writer: *std.Io.Writer,
) FirstJsonResult {
    return tryFirstJsonObject(parsed_value, json_path, stderr_writer) catch sqlite_helpers.exitWithError(.csv_error);
}

fn tryFirstJsonObject(
    parsed_value: *const std.json.Value,
    json_path: ?[]const u8,
    stderr_writer: *std.Io.Writer,
) !FirstJsonResult {
    const target: std.json.Value = if (json_path) |path|
        try navigateJsonPath(parsed_value.*, path, stderr_writer)
    else
        parsed_value.*;

    const rows: []const std.json.Value = if (json_path == null and target == .object) single: {
        if (target.object.keys().len == 0)
            return invalidJson("first JSON object has no keys", stderr_writer, .{});
        break :single @as(*const [1]std.json.Value, @ptrCast(parsed_value));
    } else switch (target) {
        .array => |a| a.items,
        else => if (json_path) |path|
            return invalidJson("--json-path '{s}': resolved to a non-array value; expected an array of objects", stderr_writer, .{path})
        else
            return invalidJson("JSON input must be an object or an array of objects", stderr_writer, .{}),
    };
    if (rows.len == 0) return .{ .rows = rows, .first_obj = null };

    const first_obj = switch (rows[0]) {
        .object => |o| o,
        else => return invalidJson("JSON array elements must be objects", stderr_writer, .{}),
    };
    return .{ .rows = rows, .first_obj = first_obj };
}

// ─── Input loading ────────────────────────────────────

/// loadJsonInput(allocator, reader, db, table_name, max_rows, json_path, stderr_writer) → usize
///
/// Pre:  reader is positioned at the start of a JSON document
///       db is an open, empty SQLite database
/// Post: table is created with TEXT columns derived from the first object's keys;
///       all array elements or the root object are inserted as rows
///       result = number of rows inserted
///       aborts the process on any parse, I/O, or SQL error
pub fn loadJsonInput(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    db: *c.sqlite3,
    table_name: []const u8,
    max_rows: ?usize,
    json_path: ?[]const u8,
    stderr_writer: *std.Io.Writer,
) usize {
    // Read all input into a buffer using block reads instead of byte-by-byte takeByte()
    const buf = sqlite_helpers.readAllInput(allocator, reader, stderr_writer, "JSON input");
    defer allocator.free(buf);

    return tryLoadJson(allocator, buf, db, table_name, max_rows, json_path, stderr_writer) catch |err|
        sqlite_helpers.exitWithError(switch (err) {
            error.RowLimitExceeded => .usage,
            error.SqlFailed => .sql_error,
            else => .csv_error,
        });
}

fn invalidJson(comptime message: []const u8, writer: *std.Io.Writer, args: anytype) error{InvalidJson} {
    sqlite_helpers.reportError(message, writer, args);
    return error.InvalidJson;
}

fn sqlFailed(db: *c.sqlite3, writer: *std.Io.Writer) error{SqlFailed} {
    sqlite_helpers.reportError("{s}", writer, .{std.mem.span(c.sqlite3_errmsg(db))});
    return error.SqlFailed;
}

fn allocationFailed(writer: *std.Io.Writer) error{OutOfMemory} {
    sqlite_helpers.reportError("out of memory", writer, .{});
    return error.OutOfMemory;
}

// Shared JSON loading path. Callers own the database; a failed load leaves no table.
pub fn tryLoadJson(
    allocator: std.mem.Allocator,
    buf: []const u8,
    db: *c.sqlite3,
    table_name: []const u8,
    max_rows: ?usize,
    json_path: ?[]const u8,
    stderr_writer: *std.Io.Writer,
) error{ InvalidJson, RowLimitExceeded, OutOfMemory, SqlFailed }!usize {
    if (buf.len == 0) return 0;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, buf, .{}) catch |err| {
        sqlite_helpers.reportError("failed to parse JSON input", stderr_writer, .{});
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
    };
    defer parsed.deinit();

    const fj = try tryFirstJsonObject(&parsed.value, json_path, stderr_writer);
    const first_obj = fj.first_obj orelse return 0;
    const cols = first_obj.keys();
    if (cols.len == 0) return invalidJson("first JSON object has no keys", stderr_writer, .{});

    if (c.sqlite3_exec(db, "SAVEPOINT input", null, null, null) != c.SQLITE_OK)
        return sqlFailed(db, stderr_writer);
    errdefer {
        _ = c.sqlite3_exec(db, "ROLLBACK TO input", null, null, null);
        _ = c.sqlite3_exec(db, "RELEASE input", null, null, null);
    }

    sqlite_helpers.tryCreateTable(allocator, db, table_name, cols, null) catch |err| switch (err) {
        error.OutOfMemory => return allocationFailed(stderr_writer),
        error.SqlFailed => return sqlFailed(db, stderr_writer),
    };
    const stmt = sqlite_helpers.tryPrepareInsertStmt(allocator, db, table_name, cols.len) catch |err| switch (err) {
        error.OutOfMemory => return allocationFailed(stderr_writer),
        error.SqlFailed => return sqlFailed(db, stderr_writer),
    };
    defer _ = c.sqlite3_finalize(stmt);

    for (fj.rows, 1..) |item, row| {
        const obj = switch (item) {
            .object => |o| o,
            else => return invalidJson("JSON array element is not an object", stderr_writer, .{}),
        };
        if (max_rows) |limit| if (row > limit) {
            sqlite_helpers.reportError("input exceeds --max-rows limit ({d} rows)", stderr_writer, .{limit});
            return error.RowLimitExceeded;
        };
        insertRowFromJson(allocator, stmt, cols, obj) catch |err| switch (err) {
            error.OutOfMemory => return allocationFailed(stderr_writer),
            else => return sqlFailed(db, stderr_writer),
        };
    }

    if (c.sqlite3_exec(db, "RELEASE input", null, null, null) != c.SQLITE_OK)
        return sqlFailed(db, stderr_writer);
    return fj.rows.len;
}

pub const JsonPageError = error{ InvalidJson, RowLimitExceeded, OutOfMemory, SqlFailed };

/// Multi-page JSON loader for HTTP Link pagination: every page contributes
/// rows to one table whose schema comes from the first non-empty page.
/// Pages are inserted under a single `input` savepoint; commit() releases
/// it, rollback() (or deinit before commit) undoes every page. A page with
/// no rows creates nothing, so a trailing empty page is harmless.
pub const JsonAppender = struct {
    allocator: std.mem.Allocator,
    db: *c.sqlite3,
    table_name: []const u8,
    max_rows: ?usize,
    json_path: ?[]const u8,
    stderr_writer: *std.Io.Writer,
    cols: ?[][]u8 = null,
    stmt: ?*c.sqlite3_stmt = null,
    savepoint_active: bool = false,
    committed: bool = false,
    inserted: usize = 0,

    pub fn init(allocator: std.mem.Allocator, db: *c.sqlite3, table_name: []const u8, max_rows: ?usize, json_path: ?[]const u8, stderr_writer: *std.Io.Writer) JsonAppender {
        return .{ .allocator = allocator, .db = db, .table_name = table_name, .max_rows = max_rows, .json_path = json_path, .stderr_writer = stderr_writer };
    }

    pub fn appendPage(self: *JsonAppender, buf: []const u8) JsonPageError!usize {
        // A zero-length page is a truncation, not an empty result set: fail
        // instead of silently committing a partial import. `[]` is fine.
        if (buf.len == 0) return invalidJson("empty JSON page", self.stderr_writer, .{});
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, buf, .{}) catch |err| {
            sqlite_helpers.reportError("failed to parse JSON input", self.stderr_writer, .{});
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
        };
        defer parsed.deinit();

        const fj = try tryFirstJsonObject(&parsed.value, self.json_path, self.stderr_writer);
        const first_obj = fj.first_obj orelse return 0;

        if (self.cols == null) {
            const page_cols = first_obj.keys();
            if (page_cols.len == 0) return invalidJson("first JSON object has no keys", self.stderr_writer, .{});
            if (c.sqlite3_exec(self.db, "SAVEPOINT input", null, null, null) != c.SQLITE_OK)
                return sqlFailed(self.db, self.stderr_writer);
            self.savepoint_active = true;
            errdefer self.rollback();
            sqlite_helpers.tryCreateTable(self.allocator, self.db, self.table_name, page_cols, null) catch |err| switch (err) {
                error.OutOfMemory => return allocationFailed(self.stderr_writer),
                error.SqlFailed => return sqlFailed(self.db, self.stderr_writer),
            };
            self.stmt = sqlite_helpers.tryPrepareInsertStmt(self.allocator, self.db, self.table_name, page_cols.len) catch |err| switch (err) {
                error.OutOfMemory => return allocationFailed(self.stderr_writer),
                error.SqlFailed => return sqlFailed(self.db, self.stderr_writer),
            };
            // Columns must outlive this page's parsed document.
            const duped = self.allocator.alloc([]u8, page_cols.len) catch return allocationFailed(self.stderr_writer);
            var duped_count: usize = 0;
            errdefer {
                for (duped[0..duped_count]) |col| self.allocator.free(col);
                self.allocator.free(duped);
            }
            for (page_cols, 0..) |col, i| {
                duped[i] = self.allocator.dupe(u8, col) catch return allocationFailed(self.stderr_writer);
                duped_count += 1;
            }
            self.cols = duped;
        }

        const cols: []const []const u8 = @ptrCast(self.cols.?);
        for (fj.rows) |item| {
            const obj = switch (item) {
                .object => |o| o,
                else => return invalidJson("JSON array element is not an object", self.stderr_writer, .{}),
            };
            if (self.max_rows) |limit| if (self.inserted + 1 > limit) {
                sqlite_helpers.reportError("input exceeds --max-rows limit ({d} rows)", self.stderr_writer, .{limit});
                return error.RowLimitExceeded;
            };
            insertRowFromJson(self.allocator, self.stmt.?, cols, obj) catch |err| switch (err) {
                error.OutOfMemory => return allocationFailed(self.stderr_writer),
                else => return sqlFailed(self.db, self.stderr_writer),
            };
            self.inserted += 1;
        }
        return fj.rows.len;
    }

    pub fn commit(self: *JsonAppender) JsonPageError!void {
        if (self.stmt) |stmt| {
            _ = c.sqlite3_finalize(stmt);
            self.stmt = null;
        }
        if (self.cols) |cols| {
            for (cols) |col| self.allocator.free(col);
            self.allocator.free(cols);
            self.cols = null;
        }
        if (self.savepoint_active) {
            self.savepoint_active = false;
            if (c.sqlite3_exec(self.db, "RELEASE input", null, null, null) != c.SQLITE_OK)
                return sqlFailed(self.db, self.stderr_writer);
        }
        self.committed = true;
    }

    pub fn rollback(self: *JsonAppender) void {
        if (self.committed) return;
        if (self.stmt) |stmt| {
            _ = c.sqlite3_finalize(stmt);
            self.stmt = null;
        }
        if (self.savepoint_active) {
            _ = c.sqlite3_exec(self.db, "ROLLBACK TO input", null, null, null);
            _ = c.sqlite3_exec(self.db, "RELEASE input", null, null, null);
            self.savepoint_active = false;
        }
        if (self.cols) |cols| {
            for (cols) |col| self.allocator.free(col);
            self.allocator.free(cols);
            self.cols = null;
        }
    }

    pub fn deinit(self: *JsonAppender) void {
        self.rollback();
    }
};

/// loadNdjsonInput(allocator, reader, db, table_name, max_rows, stderr_writer) → usize
///
/// Pre:  reader is positioned at the start of a newline-delimited JSON stream
///       db is an open, empty SQLite database
/// Post: table is created with TEXT columns from the first non-blank line;
///       every non-blank line is parsed as a JSON object and inserted as a row
///       result = number of rows inserted
///       aborts the process on any parse, I/O, or SQL error
pub fn loadNdjsonInput(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    db: *c.sqlite3,
    table_name: []const u8,
    max_rows: ?usize,
    stderr_writer: *std.Io.Writer,
) usize {
    var line_num: usize = 0;
    // cols_owned: column names duplicated into allocator; populated on first object
    var cols_owned: ?[][]u8 = null;
    defer if (cols_owned) |cs| {
        for (cs) |col| allocator.free(col);
        allocator.free(cs);
    };
    var insert_stmt: ?*c.sqlite3_stmt = null;
    defer if (insert_stmt) |s| {
        _ = c.sqlite3_finalize(s);
    };
    var rows_inserted: usize = 0;
    var in_transaction = false;

    while (true) {
        line_num += 1;
        const line = readLine(allocator, reader) catch |err| switch (err) {
            error.OutOfMemory => fatal("out of memory reading NDJSON", stderr_writer, .csv_error, .{}),
            error.ReadFailed => fatal("line {d}: failed to read NDJSON input", stderr_writer, .csv_error, .{line_num}),
        } orelse break;
        defer allocator.free(line);

        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) {
            line_num -= 1;
            continue; // skip blank lines
        }

        var parsed_line = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch
            fatal("line {d}: failed to parse NDJSON", stderr_writer, .csv_error, .{line_num});
        defer parsed_line.deinit();

        const obj = switch (parsed_line.value) {
            .object => |o| o,
            else => fatal("line {d}: NDJSON element must be a JSON object", stderr_writer, .csv_error, .{line_num}),
        };

        if (cols_owned == null) {
            // First object: extract column names and create table
            var col_list: std.ArrayList([]u8) = .empty;
            errdefer {
                for (col_list.items) |col| allocator.free(col);
                col_list.deinit(allocator);
            }
            var ki = obj.iterator();
            while (ki.next()) |entry| {
                const owned_key = allocator.dupe(u8, entry.key_ptr.*) catch
                    fatal("out of memory building column list", stderr_writer, .csv_error, .{});
                col_list.append(allocator, owned_key) catch
                    fatal("out of memory building column list", stderr_writer, .csv_error, .{});
            }
            if (col_list.items.len == 0)
                fatal("line 1: first NDJSON object has no keys", stderr_writer, .csv_error, .{});

            cols_owned = col_list.toOwnedSlice(allocator) catch
                fatal("out of memory", stderr_writer, .csv_error, .{});

            const cols_const: []const []const u8 = @ptrCast(cols_owned.?);
            createAllTextTable(allocator, db, table_name, cols_const, stderr_writer);
            beginTransaction(db, stderr_writer);
            in_transaction = true;

            insert_stmt = prepareInsertStmt(allocator, db, table_name, cols_owned.?.len, stderr_writer);
        }

        rows_inserted += 1;
        sqlite_helpers.checkMaxRows(rows_inserted, max_rows, stderr_writer);

        const cols_const: []const []const u8 = @ptrCast(cols_owned.?);
        insertRowFromJson(allocator, insert_stmt.?, cols_const, obj) catch
            fatal("line {d}: {s}", stderr_writer, .sql_error, .{ line_num, std.mem.span(c.sqlite3_errmsg(db)) });
    }

    if (cols_owned == null)
        return 0; // Empty NDJSON input - return 0 rows gracefully

    if (in_transaction) commitTransaction(db, stderr_writer);
    return rows_inserted;
}

// ─── Output formatting ────────────────────────────────

/// writeJsonString(writer, s) → !void
///
/// Pre:  s is a valid UTF-8 slice
/// Post: s is emitted to writer as a JSON string literal enclosed in double-quotes,
///       with all RFC 8259–required characters escaped
pub fn writeJsonString(writer: *std.Io.Writer, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |ch| {
        switch (ch) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '/' => try writer.writeAll("\\/"),
            '\x08' => try writer.writeAll("\\b"),
            '\x0C' => try writer.writeAll("\\f"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x00...0x07, 0x0B, 0x0E...0x1F => try writer.print("\\u{x:0>4}", .{ch}),
            else => try writer.writeByte(ch),
        }
    }
    try writer.writeByte('"');
}

/// printJsonRow(stmt, col_count, col_names, writer, is_first) → !void
///
/// Pre:  sqlite3_step returned SQLITE_ROW for stmt
///       col_count = sqlite3_column_count(stmt) > 0
///       col_names.len ≥ col_count
/// Post: one JSON object written to writer representing the current row;
///       preceded by a ',' separator when is_first = false
pub fn printJsonRow(
    stmt: *c.sqlite3_stmt,
    col_count: c_int,
    col_names: []const [*:0]const u8,
    writer: *std.Io.Writer,
    is_first: bool,
) !void {
    if (!is_first) try writer.writeByte(',');
    try writer.writeByte('{');
    var i: c_int = 0;
    while (i < col_count) : (i += 1) {
        if (i > 0) try writer.writeByte(',');
        const name = std.mem.span(col_names[@intCast(i)]);
        try writeJsonString(writer, name);
        try writer.writeByte(':');
        switch (c.sqlite3_column_type(stmt, i)) {
            c.SQLITE_NULL => try writer.writeAll("null"),
            c.SQLITE_INTEGER => try writer.print("{d}", .{c.sqlite3_column_int64(stmt, i)}),
            c.SQLITE_FLOAT => {
                const f = c.sqlite3_column_double(stmt, i);
                if (f == @trunc(f) and !std.math.isInf(f) and !std.math.isNan(f)) {
                    try writer.print("{d}", .{@as(i64, @intFromFloat(f))});
                } else {
                    try writer.print("{d}", .{f});
                }
            },
            else => {
                if (sqlite_helpers.columnText(stmt, i)) |text| {
                    try writeJsonString(writer, text);
                } else {
                    try writer.writeAll("null");
                }
            },
        }
    }
    try writer.writeByte('}');
}

/// printNdjsonRow(stmt, col_count, col_names, writer) → !void
///
/// Pre:  sqlite3_step returned SQLITE_ROW for stmt
///       col_count > 0; col_names.len ≥ col_count
/// Post: one JSON object followed by '\n' written to writer
pub fn printNdjsonRow(
    stmt: *c.sqlite3_stmt,
    col_count: c_int,
    col_names: []const [*:0]const u8,
    writer: *std.Io.Writer,
) !void {
    try writer.writeByte('{');
    var i: c_int = 0;
    while (i < col_count) : (i += 1) {
        if (i > 0) try writer.writeByte(',');
        const name = std.mem.span(col_names[@intCast(i)]);
        try writeJsonString(writer, name);
        try writer.writeByte(':');
        switch (c.sqlite3_column_type(stmt, i)) {
            c.SQLITE_NULL => try writer.writeAll("null"),
            c.SQLITE_INTEGER => try writer.print("{d}", .{c.sqlite3_column_int64(stmt, i)}),
            c.SQLITE_FLOAT => {
                const f = c.sqlite3_column_double(stmt, i);
                if (f == @trunc(f) and !std.math.isInf(f) and !std.math.isNan(f)) {
                    try writer.print("{d}", .{@as(i64, @intFromFloat(f))});
                } else {
                    try writer.print("{d}", .{f});
                }
            },
            else => {
                if (sqlite_helpers.columnText(stmt, i)) |text| {
                    try writeJsonString(writer, text);
                } else {
                    try writer.writeAll("null");
                }
            },
        }
    }
    try writer.writeAll("}\n");
}
