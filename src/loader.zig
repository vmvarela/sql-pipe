const std = @import("std");
const c = @import("c");
const csv_mod = @import("csv.zig");
const sqlite_mod = @import("sqlite.zig");
const args_mod = @import("args.zig");

const ColumnType = sqlite_mod.ColumnType;
const sqlite_static = sqlite_mod.sqlite_static;

const fatal = sqlite_mod.fatal;
const fatalSqlWithContext = sqlite_mod.fatalSqlWithContext;

pub const inference_buffer_size: usize = 100;

pub const progress_interval: usize = 10_000;

pub fn isInteger(val: []const u8) bool {
    if (val.len == 0) return false;
    const number = unsignedPart(val);
    return number.len != 0 and allDigits(number);
}

fn unsignedPart(val: []const u8) []const u8 {
    return if (val[0] == '+' or val[0] == '-') val[1..] else val;
}

pub fn isReal(val: []const u8) bool {
    if (val.len == 0) return false;
    _ = std.fmt.parseFloat(f64, val) catch return false;
    return true;
}

fn twoDigits(s: []const u8) u8 {
    return (s[0] - '0') * 10 + (s[1] - '0');
}

fn allDigits(s: []const u8) bool {
    for (s) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

pub fn isDate(val: []const u8) bool {
    if (val.len != 10) return false;
    const iso = val[4] == '-' and val[7] == '-';
    const slash = val[2] == '/' and val[5] == '/';
    if (!iso and !slash and !(val[2] == '-' and val[5] == '-')) return false;
    const year = if (iso) val[0..4] else val[6..10];
    const month = if (iso) val[5..7] else val[3..5];
    const day = if (iso) val[8..10] else val[0..2];
    if (!allDigits(year) or !allDigits(month) or !allDigits(day)) return false;
    const m = twoDigits(month);
    const d = twoDigits(day);
    if (m == 0 or d == 0 or m > 31 or d > 31) return false;
    return m <= 12 or (slash and d <= 12);
}

pub fn isDateTime(val: []const u8) bool {
    switch (val.len) {
        16 => if (val[2] != '/' or val[10] != ' ') return false,
        19 => {
            if (val[4] != '-' or (val[10] != ' ' and val[10] != 'T')) return false;
            if (val[16] != ':' or !allDigits(val[17..]) or twoDigits(val[17..]) > 59) return false;
        },
        else => return false,
    }
    return isDate(val[0..10]) and val[13] == ':' and
        allDigits(val[11..13]) and twoDigits(val[11..13]) < 24 and
        allDigits(val[14..16]) and twoDigits(val[14..16]) < 60;
}

const SlashOrder = enum { unknown, eu, us, contradictory };

fn accumSlashOrder(current: SlashOrder, vote: SlashOrder) SlashOrder {
    if (current == .unknown) return vote;
    if (vote == .unknown or current == vote) return current;
    return .contradictory;
}

const ColumnInference = struct {
    const Kind = enum { empty, integer, real, date, datetime, slash_date, slash_datetime, text };

    kind: Kind = .empty,
    order: SlashOrder = .unknown,

    fn classify(val: []const u8) Kind {
        if (isDate(val)) return if (val[2] == '/') .slash_date else .date;
        if (isDateTime(val)) return if (val.len == 16) .slash_datetime else .datetime;
        if (!isInteger(val)) return if (isReal(val)) .real else .text;
        const number = unsignedPart(val);
        return if (number.len > 1 and number[0] == '0') .text else .integer;
    }

    fn observe(self: *ColumnInference, val: []const u8) void {
        if (val.len == 0 or self.kind == .text) return;
        const kind = classify(val);
        if (self.kind == .empty) self.kind = kind;
        if (self.kind != kind) {
            const numeric = (self.kind == .integer or self.kind == .real) and (kind == .integer or kind == .real);
            self.kind = if (numeric) .real else .text;
            return;
        }
        if (kind == .slash_date or kind == .slash_datetime) {
            const vote: SlashOrder = if (twoDigits(val) > 12) .eu else if (twoDigits(val[3..]) > 12) .us else .unknown;
            self.order = accumSlashOrder(self.order, vote);
        }
    }

    fn result(self: ColumnInference) ColumnType {
        return switch (self.kind) {
            .empty, .text => .TEXT,
            .integer => .INTEGER,
            .real => .REAL,
            .date => .DATE,
            .datetime => .DATETIME,
            .slash_date, .slash_datetime => switch (self.order) {
                .eu => if (self.kind == .slash_date) .DATE_EU else .DATETIME_EU,
                .us => if (self.kind == .slash_date) .DATE_US else .DATETIME_US,
                .unknown, .contradictory => .TEXT,
            },
        };
    }
};

pub fn inferTypes(allocator: std.mem.Allocator, buffer: []const [][]u8, num_cols: usize) ![]ColumnType {
    const types = try allocator.alloc(ColumnType, num_cols);
    for (types, 0..) |*column, i| {
        var inference: ColumnInference = .{};
        for (buffer) |row| {
            if (i < row.len) inference.observe(row[i]);
            if (inference.kind == .text) break;
        }
        column.* = inference.result();
    }
    return types;
}

pub fn parseHeader(
    allocator: std.mem.Allocator,
    record: [][]u8,
    stderr_writer: *std.Io.Writer,
) ![][]const u8 {
    if (record.len == 0) return error.NoColumns;

    const bom = "\xEF\xBB\xBF";
    var cols: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (cols.items) |col| allocator.free(col);
        cols.deinit(allocator);
    }

    var emitted = std.StringHashMap(void).init(allocator);
    defer emitted.deinit();

    for (record, 0..) |field, i| {
        const name = if (i == 0 and std.mem.startsWith(u8, field, bom)) field[bom.len..] else field;
        const base = std.mem.trim(u8, name, " \t\r");
        if (base.len == 0) return error.EmptyColumnName;

        const col: []const u8 = if (!emitted.contains(base))
            try allocator.dupe(u8, base)
        else blk: {
            var n: usize = 2;
            while (true) : (n += 1) {
                const cand = try std.fmt.allocPrint(allocator, "{s}_{d}", .{ base, n });
                if (!emitted.contains(cand)) {
                    stderr_writer.print("warning: duplicate column \"{s}\" renamed to \"{s}\"\n", .{ base, cand }) catch |err| {
                        std.log.err("failed to write warning: {}", .{err});
                    };
                    break :blk cand;
                }
                allocator.free(cand);
            }
        };
        errdefer allocator.free(col);
        try emitted.put(col, {});
        try cols.append(allocator, col);
    }

    return cols.toOwnedSlice(allocator);
}

fn dateMatchesType(col_type: ColumnType, val: []const u8) bool {
    if (!isDate(val)) return false;
    return switch (col_type) {
        .DATE => val[4] == '-' or val[2] == '-',
        .DATE_EU, .DATE_US => val[2] == '/',
        else => false,
    };
}

fn dateTimeMatchesType(col_type: ColumnType, val: []const u8) bool {
    if (!isDateTime(val)) return false;
    return switch (col_type) {
        .DATETIME => val.len == 19,
        .DATETIME_EU, .DATETIME_US => val.len == 16,
        else => false,
    };
}

fn bindValue(stmt: *c.sqlite3_stmt, index: c_int, kind: ColumnType, value: []const u8) c_int {
    if (value.len == 0) return c.sqlite3_bind_null(stmt, index);
    var buffer: [19]u8 = undefined;
    switch (kind) {
        .INTEGER => if (std.fmt.parseInt(i64, value, 10)) |n| {
            return c.sqlite3_bind_int64(stmt, index, n);
        } else |_| {},
        .REAL => if (std.fmt.parseFloat(f64, value)) |n| {
            return c.sqlite3_bind_double(stmt, index, n);
        } else |_| {},
        .DATE, .DATE_EU, .DATE_US => if (dateMatchesType(kind, value)) {
            const iso = normalizeDateToIso(kind, value, buffer[0..10]);
            return c.sqlite3_bind_text(stmt, index, iso.ptr, @intCast(iso.len), sqlite_mod.sqliteTransient());
        },
        .DATETIME, .DATETIME_EU, .DATETIME_US => if (dateTimeMatchesType(kind, value)) {
            const iso = normalizeDateTimeToIso(kind, value, &buffer);
            return c.sqlite3_bind_text(stmt, index, iso.ptr, @intCast(iso.len), sqlite_mod.sqliteTransient());
        },
        .TEXT => {},
    }
    return c.sqlite3_bind_text(stmt, index, value.ptr, @intCast(value.len), sqlite_static);
}

fn insertRowTyped(stmt: *c.sqlite3_stmt, row: [][]u8, types: []const ColumnType) !void {
    _ = c.sqlite3_reset(stmt);
    defer _ = c.sqlite3_clear_bindings(stmt);
    for (types, 0..) |kind, i| {
        if (i == row.len) break;
        if (bindValue(stmt, @intCast(i + 1), kind, row[i]) != c.SQLITE_OK) return error.BindFailed;
    }
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
}

fn normalizeDateToIso(col_type: ColumnType, val: []const u8, buf: *[10]u8) []const u8 {
    if (val[4] == '-') return val[0..10];
    const us = col_type == .DATE_US or col_type == .DATETIME_US;
    @memcpy(buf[0..4], val[6..10]);
    buf[4] = '-';
    @memcpy(buf[5..7], if (us) val[0..2] else val[3..5]);
    buf[7] = '-';
    @memcpy(buf[8..10], if (us) val[3..5] else val[0..2]);
    return buf;
}

fn normalizeDateTimeToIso(col_type: ColumnType, val: []const u8, buf: *[19]u8) []const u8 {
    if (col_type == .DATETIME) {
        @memcpy(buf, val);
        buf[10] = ' ';
    } else {
        _ = normalizeDateToIso(col_type, val, buf[0..10]);
        @memcpy(buf[10..16], val[10..16]);
        @memcpy(buf[16..19], ":00");
    }
    return buf;
}

pub fn fmtThousands(buf: []u8, n: usize) []const u8 {
    var tmp: [32]u8 = undefined;
    const digits = std.fmt.bufPrint(&tmp, "{d}", .{n}) catch unreachable;
    var out_len: usize = 0;
    for (digits, 0..) |ch, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) {
            buf[out_len] = ',';
            out_len += 1;
        }
        buf[out_len] = ch;
        out_len += 1;
    }
    return buf[0..out_len];
}

pub fn printProgress(writer: *std.Io.Writer, n: usize, max_rows: ?usize) void {
    var count_buf: [32]u8 = undefined;
    const count_str = fmtThousands(&count_buf, n);
    if (max_rows) |limit| {
        var limit_buf: [32]u8 = undefined;
        const limit_str = fmtThousands(&limit_buf, limit);
        writer.print("Loading... {s} / {s} rows\r", .{ count_str, limit_str }) catch |err| {
            std.log.err("failed to write progress: {}", .{err});
        };
    } else {
        writer.print("Loading... {s} rows\r", .{count_str}) catch |err| {
            std.log.err("failed to write progress: {}", .{err});
        };
    }
    writer.flush() catch |err| std.log.err("failed to flush progress: {}", .{err});
}

pub const CsvInput = struct {
    records: csv_mod.CsvReader,
    stderr: *std.Io.Writer,
    number: usize = 1,
    sample: std.ArrayList([][]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, reader: *std.Io.Reader, delimiter: []const u8, stderr: *std.Io.Writer) CsvInput {
        return .{ .records = .init(allocator, reader, delimiter), .stderr = stderr };
    }

    pub fn deinit(self: *CsvInput) void {
        for (self.sample.items) |row| self.records.freeRecord(row);
        self.sample.deinit(self.records.allocator);
    }

    pub fn header(self: *CsvInput) ?[][]const u8 {
        const record = self.records.nextRecord() catch |err| switch (err) {
            error.UnterminatedQuotedField => fatal("row 1: unterminated quoted field", self.stderr, .csv_error, .{}),
            else => fatal("row 1: failed to parse CSV header", self.stderr, .csv_error, .{}),
        } orelse return null;
        defer self.records.freeRecord(record);
        return parseHeader(self.records.allocator, record, self.stderr) catch |err| switch (err) {
            error.EmptyColumnName => fatal("row 1: empty column name in header", self.stderr, .csv_error, .{}),
            error.NoColumns => fatal("row 1: no columns found in header", self.stderr, .csv_error, .{}),
            else => fatal("row 1: failed to parse header", self.stderr, .csv_error, .{}),
        };
    }

    pub fn next(self: *CsvInput) ?[][]u8 {
        while (true) {
            self.number += 1;
            const row = self.records.nextRecord() catch |err| switch (err) {
                error.UnterminatedQuotedField => fatal("row {d}: unterminated quoted field", self.stderr, .csv_error, .{self.number}),
                else => fatal("row {d}: failed to parse CSV", self.stderr, .csv_error, .{self.number}),
            } orelse return null;
            if (row.len > 0) return row;
            self.records.freeRecord(row);
        }
    }

    pub fn readSample(self: *CsvInput, limit: usize) void {
        while (self.sample.items.len < limit) {
            const row = self.next() orelse break;
            self.sample.append(self.records.allocator, row) catch
                fatal("out of memory while buffering rows", self.stderr, .csv_error, .{});
        }
    }

    pub fn columnTypes(self: CsvInput, count: usize, infer: bool) []ColumnType {
        const allocator = self.records.allocator;
        if (infer) return inferTypes(allocator, self.sample.items, count) catch
            fatal("out of memory during type inference", self.stderr, .csv_error, .{});
        const types = allocator.alloc(ColumnType, count) catch fatal("out of memory", self.stderr, .csv_error, .{});
        @memset(types, .TEXT);
        return types;
    }
};

pub fn loadCsvInput(
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *c.sqlite3,
    table_name: []const u8,
    reader: *std.Io.Reader,
    parsed: args_mod.ParsedArgs,
    stderr_writer: *std.Io.Writer,
) usize {
    var input = CsvInput.init(allocator, reader, parsed.delimiter, stderr_writer);
    defer input.deinit();
    const cols = input.header() orelse return 0;
    defer {
        for (cols) |col| allocator.free(col);
        allocator.free(cols);
    }
    const num_cols = cols.len;
    if (parsed.type_inference) input.readSample(inference_buffer_size);
    const types = input.columnTypes(num_cols, parsed.type_inference);
    defer allocator.free(types);

    sqlite_mod.createTable(allocator, db, table_name, cols, types, stderr_writer);

    sqlite_mod.beginTransaction(db, stderr_writer);

    const stmt = sqlite_mod.prepareInsertStmt(allocator, db, table_name, num_cols, stderr_writer);
    defer _ = c.sqlite3_finalize(stmt);

    const is_tty = std.Io.File.isTty(std.Io.File.stderr(), io) catch false;
    var rows_inserted: usize = 0;

    while (true) {
        const buffered = rows_inserted < input.sample.items.len;
        const row = if (buffered) input.sample.items[rows_inserted] else input.next() orelse break;
        defer if (!buffered) input.records.freeRecord(row);
        rows_inserted += 1;
        sqlite_mod.checkMaxRows(rows_inserted, parsed.max_rows, stderr_writer);
        insertRowTyped(stmt, row, types) catch
            fatalSqlWithContext(allocator, db, table_name, std.mem.span(c.sqlite3_errmsg(db)), stderr_writer);
        if (is_tty and rows_inserted % progress_interval == 0)
            printProgress(stderr_writer, rows_inserted, parsed.max_rows);
    }

    sqlite_mod.commitTransaction(db, stderr_writer);

    return rows_inserted;
}

test "isDate: valid ISO dates" {
    try std.testing.expect(isDate("2024-01-15"));
    try std.testing.expect(isDate("1999-12-31"));
    try std.testing.expect(isDate("2000-02-29")); // range check only — calendar validity not enforced
}

test "isDate: valid EU dash dates" {
    try std.testing.expect(isDate("15-01-2024"));
    try std.testing.expect(isDate("31-12-1999"));
}

test "isDate: valid slash dates" {
    try std.testing.expect(isDate("15/01/2024")); // EU slash (d1=15 > 12)
    try std.testing.expect(isDate("01/15/2024")); // US slash (d2=15 > 12)
    try std.testing.expect(isDate("05/06/2024")); // ambiguous (both ≤ 12)
}

test "isDate: invalid inputs" {
    try std.testing.expect(!isDate(""));
    try std.testing.expect(!isDate("2024-1-15")); // single-digit month
    try std.testing.expect(!isDate("not-a-date"));
    try std.testing.expect(!isDate("2024-00-15")); // month 0
    try std.testing.expect(!isDate("2024-13-01")); // month 13
    try std.testing.expect(!isDate("2024-01-00")); // day 0
    try std.testing.expect(!isDate("2024-01-32")); // day 32
    try std.testing.expect(!isDate("20240115")); // no separators
    try std.testing.expect(!isDate("2024/01/15")); // YYYY/MM/DD not supported
    try std.testing.expect(!isDate("13/13/2024")); // both > 12, no valid month
}

test "isDate does not match datetimes" {
    // datetime values are 16 or 19 chars; isDate is length-gated to 10
    try std.testing.expect(!isDate("2024-01-15 10:30:00"));
    try std.testing.expect(!isDate("2024-01-15T10:30:00"));
    try std.testing.expect(!isDate("15/01/2024 10:30"));
}

test "isDateTime: valid ISO datetimes" {
    try std.testing.expect(isDateTime("2024-01-15 10:30:00"));
    try std.testing.expect(isDateTime("2024-01-15T10:30:00"));
    try std.testing.expect(isDateTime("1999-12-31 23:59:59"));
    try std.testing.expect(isDateTime("2000-01-01 00:00:00"));
}

test "isDateTime: valid slash datetimes" {
    try std.testing.expect(isDateTime("15/01/2024 10:30")); // EU (d1=15 > 12)
    try std.testing.expect(isDateTime("01/15/2024 10:30")); // US (d2=15 > 12)
    try std.testing.expect(isDateTime("05/06/2024 08:00")); // ambiguous
}

test "isDateTime: invalid inputs" {
    try std.testing.expect(!isDateTime(""));
    try std.testing.expect(!isDateTime("2024-01-15 25:00:00")); // hour 25
    try std.testing.expect(!isDateTime("2024-01-15 10:60:00")); // min 60
    try std.testing.expect(!isDateTime("2024-01-15 10:30:60")); // sec 60
    try std.testing.expect(!isDateTime("2024-13-15 10:30:00")); // month 13
    try std.testing.expect(!isDateTime("13/13/2024 10:30")); // both > 12, no valid month
    try std.testing.expect(!isDateTime("2024-01-15")); // date only, length 10
    try std.testing.expect(!isDateTime("not-a-datetime"));
}

test "accumSlashOrder: merging votes" {
    try std.testing.expectEqual(SlashOrder.eu, accumSlashOrder(.unknown, .eu));
    try std.testing.expectEqual(SlashOrder.us, accumSlashOrder(.unknown, .us));
    try std.testing.expectEqual(SlashOrder.eu, accumSlashOrder(.eu, .eu));
    try std.testing.expectEqual(SlashOrder.us, accumSlashOrder(.us, .us));
    try std.testing.expectEqual(SlashOrder.unknown, accumSlashOrder(.unknown, .unknown));
    try std.testing.expectEqual(SlashOrder.eu, accumSlashOrder(.eu, .unknown));
    try std.testing.expectEqual(SlashOrder.us, accumSlashOrder(.us, .unknown));
    try std.testing.expectEqual(SlashOrder.contradictory, accumSlashOrder(.eu, .us));
    try std.testing.expectEqual(SlashOrder.contradictory, accumSlashOrder(.us, .eu));
    try std.testing.expectEqual(SlashOrder.contradictory, accumSlashOrder(.contradictory, .eu));
}

test "normalizeDateToIso: ISO passthrough" {
    var buf: [10]u8 = undefined;
    const result = normalizeDateToIso(.DATE, "2024-01-15", &buf);
    try std.testing.expectEqualStrings("2024-01-15", result);
}

test "normalizeDateToIso: EU dash to ISO" {
    var buf: [10]u8 = undefined;
    const result = normalizeDateToIso(.DATE, "15-01-2024", &buf);
    try std.testing.expectEqualStrings("2024-01-15", result);
}

test "normalizeDateToIso: EU slash to ISO" {
    var buf: [10]u8 = undefined;
    const result = normalizeDateToIso(.DATE_EU, "15/01/2024", &buf);
    try std.testing.expectEqualStrings("2024-01-15", result);
}

test "normalizeDateToIso: US slash to ISO" {
    var buf: [10]u8 = undefined;
    const result = normalizeDateToIso(.DATE_US, "01/15/2024", &buf);
    try std.testing.expectEqualStrings("2024-01-15", result);
}

test "normalizeDateTimeToIso: ISO T-separator normalized to space" {
    var buf: [19]u8 = undefined;
    const result = normalizeDateTimeToIso(.DATETIME, "2024-01-15T10:30:00", &buf);
    try std.testing.expectEqualStrings("2024-01-15 10:30:00", result);
}

test "normalizeDateTimeToIso: ISO space-separator passthrough" {
    var buf: [19]u8 = undefined;
    const result = normalizeDateTimeToIso(.DATETIME, "2024-01-15 10:30:00", &buf);
    try std.testing.expectEqualStrings("2024-01-15 10:30:00", result);
}

test "normalizeDateTimeToIso: EU slash to ISO" {
    var buf: [19]u8 = undefined;
    const result = normalizeDateTimeToIso(.DATETIME_EU, "15/01/2024 10:30", &buf);
    try std.testing.expectEqualStrings("2024-01-15 10:30:00", result);
}

test "normalizeDateTimeToIso: US slash to ISO" {
    var buf: [19]u8 = undefined;
    const result = normalizeDateTimeToIso(.DATETIME_US, "01/15/2024 10:30", &buf);
    try std.testing.expectEqualStrings("2024-01-15 10:30:00", result);
}

test "dateMatchesType: rejects non-conforming late values (Issue #232)" {
    try std.testing.expect(dateMatchesType(.DATE, "2024-01-15"));
    try std.testing.expect(dateMatchesType(.DATE_EU, "15/01/2024"));
    try std.testing.expect(!dateMatchesType(.DATE, "x")); // OOB before fix
    try std.testing.expect(!dateMatchesType(.DATE, "15/01/2024")); // cross-variant garbage before fix
    try std.testing.expect(!dateMatchesType(.DATE_EU, "2024-01-15"));
}

test "dateTimeMatchesType: rejects cross-length late values (Issue #232)" {
    try std.testing.expect(dateTimeMatchesType(.DATETIME, "2024-01-15 10:30:00"));
    try std.testing.expect(dateTimeMatchesType(.DATETIME_EU, "15/01/2024 10:30"));
    try std.testing.expect(!dateTimeMatchesType(.DATETIME, "15/01/2024 10:30")); // len 16 → OOB in memcpy val[0..19]
    try std.testing.expect(!dateTimeMatchesType(.DATETIME_EU, "2024-01-15 10:30:00"));
    try std.testing.expect(!dateTimeMatchesType(.DATETIME, "x"));
}

test "inferTypes: empty buffer → all TEXT" {
    const allocator = std.testing.allocator;
    const buffer: []const [][]u8 = &.{};
    const types = try inferTypes(allocator, buffer, 3);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.TEXT, types[0]);
    try std.testing.expectEqual(ColumnType.TEXT, types[1]);
    try std.testing.expectEqual(ColumnType.TEXT, types[2]);
}

test "inferTypes: detects INTEGER" {
    const allocator = std.testing.allocator;
    var f1: [2][]u8 = .{ @constCast("42"), @constCast("hello") };
    var f2: [2][]u8 = .{ @constCast("-7"), @constCast("world") };
    const rows: []const [][]u8 = &.{ &f1, &f2 };
    const types = try inferTypes(allocator, rows, 2);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.INTEGER, types[0]);
    try std.testing.expectEqual(ColumnType.TEXT, types[1]);
}

test "inferTypes: detects REAL" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("3.14")};
    const rows: []const [][]u8 = &.{&f1};
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.REAL, types[0]);
}

test "inferTypes: detects DATE (ISO YYYY-MM-DD)" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("2024-01-15")};
    var f2: [1][]u8 = .{@constCast("1999-12-31")};
    const rows: []const [][]u8 = &.{ &f1, &f2 };
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.DATE, types[0]);
}

test "inferTypes: detects DATE_EU (slash with d1 > 12)" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("15/01/2024")};
    const rows: []const [][]u8 = &.{&f1};
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.DATE_EU, types[0]);
}

test "inferTypes: detects DATE_US (slash with d2 > 12)" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("01/15/2024")};
    const rows: []const [][]u8 = &.{&f1};
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.DATE_US, types[0]);
}

test "inferTypes: ambiguous slash date → TEXT" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("05/06/2024")};
    const rows: []const [][]u8 = &.{&f1};
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.TEXT, types[0]);
}

test "inferTypes: contradictory slash votes → TEXT" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("15/01/2024")}; // EU vote (d1=15 > 12)
    var f2: [1][]u8 = .{@constCast("01/15/2024")}; // US vote (d2=15 > 12)
    const rows: []const [][]u8 = &.{ &f1, &f2 };
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.TEXT, types[0]);
}

test "inferTypes: detects DATETIME (ISO space)" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("2024-01-15 10:30:00")};
    const rows: []const [][]u8 = &.{&f1};
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.DATETIME, types[0]);
}

test "inferTypes: detects DATETIME (ISO T-separator)" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("2024-01-15T10:30:00")};
    const rows: []const [][]u8 = &.{&f1};
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.DATETIME, types[0]);
}

test "inferTypes: DATETIME beats DATE — datetime column stays DATETIME" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("2024-01-15T10:30:00")};
    var f2: [1][]u8 = .{@constCast("1999-12-31 23:59:59")};
    const rows: []const [][]u8 = &.{ &f1, &f2 };
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.DATETIME, types[0]);
}

test "inferTypes: mixed date and datetime → TEXT" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("2024-01-15")};
    var f2: [1][]u8 = .{@constCast("2024-01-16 10:30:00")};
    const rows: []const [][]u8 = &.{ &f1, &f2 };
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.TEXT, types[0]);
}

test "inferTypes: mixed ISO and slash datetime → TEXT" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("2024-01-15 10:30:00")}; // ISO datetime
    var f2: [1][]u8 = .{@constCast("15/01/2024 10:30")}; // EU slash datetime
    const rows: []const [][]u8 = &.{ &f1, &f2 };
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.TEXT, types[0]);
}

test "inferTypes: empty values ignored in type inference" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("")}; // empty → skip
    var f2: [1][]u8 = .{@constCast("2024-01-15")};
    const rows: []const [][]u8 = &.{ &f1, &f2 };
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.DATE, types[0]);
}

test "inferTypes: detects DATE (EU-dash DD-MM-YYYY)" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("15-01-2024")};
    var f2: [1][]u8 = .{@constCast("31-12-1999")};
    const rows: []const [][]u8 = &.{ &f1, &f2 };
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.DATE, types[0]);
}

test "inferTypes: mixed ISO and EU-dash dates → DATE" {
    // Both YYYY-MM-DD and DD-MM-YYYY are non-slash; both infer to .DATE.
    // bind-time detection distinguishes them via val[4]=='-'.
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("2024-01-15")}; // ISO
    var f2: [1][]u8 = .{@constCast("15-01-2024")}; // EU dash
    const rows: []const [][]u8 = &.{ &f1, &f2 };
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.DATE, types[0]);
}

test "inferTypes: detects DATETIME_EU (slash datetime with d1 > 12)" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("15/01/2024 10:30")};
    const rows: []const [][]u8 = &.{&f1};
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.DATETIME_EU, types[0]);
}

test "inferTypes: detects DATETIME_US (slash datetime with d2 > 12)" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("01/15/2024 10:30")};
    const rows: []const [][]u8 = &.{&f1};
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.DATETIME_US, types[0]);
}

test "inferTypes: mixed ISO date and slash date → TEXT" {
    // Exercises loader.zig line 287: inferences[j].d_has_nonslash and inferences[j].d_has_slash → TEXT
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("2024-01-15")}; // ISO → d_has_nonslash
    var f2: [1][]u8 = .{@constCast("15/01/2024")}; // EU slash → d_has_slash
    const rows: []const [][]u8 = &.{ &f1, &f2 };
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.TEXT, types[0]);
}

test "inferTypes: leading-zero integer becomes TEXT" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("007")};
    const rows: []const [][]u8 = &.{&f1};
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.TEXT, types[0]);
}

test "inferTypes: negative leading-zero integer becomes TEXT" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("-007")};
    const rows: []const [][]u8 = &.{&f1};
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.TEXT, types[0]);
}

test "inferTypes: single zero stays INTEGER" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("0")};
    var f2: [1][]u8 = .{@constCast("42")};
    const rows: []const [][]u8 = &.{ &f1, &f2 };
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.INTEGER, types[0]);
}

test "inferTypes: negative zero stays INTEGER" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("-0")};
    var f2: [1][]u8 = .{@constCast("42")};
    const rows: []const [][]u8 = &.{ &f1, &f2 };
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.INTEGER, types[0]);
}

test "inferTypes: positive zero stays INTEGER" {
    const allocator = std.testing.allocator;
    var f1: [1][]u8 = .{@constCast("+0")};
    var f2: [1][]u8 = .{@constCast("42")};
    const rows: []const [][]u8 = &.{ &f1, &f2 };
    const types = try inferTypes(allocator, rows, 1);
    defer allocator.free(types);
    try std.testing.expectEqual(ColumnType.INTEGER, types[0]);
}

test "leading zeros survive mixed numeric columns regardless of sample order" {
    var first: [2][]u8 = .{ @constCast("1.5"), @constCast("007") };
    var second: [2][]u8 = .{ @constCast("007"), @constCast("1.5") };
    const types = try inferTypes(std.testing.allocator, &.{ &first, &second }, 2);
    defer std.testing.allocator.free(types);
    try std.testing.expectEqualSlices(ColumnType, &.{ .TEXT, .TEXT }, types);
}
