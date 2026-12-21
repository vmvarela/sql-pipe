const std = @import("std");
const c = @import("c");
const args = @import("../args.zig");
const sqlite = @import("../sqlite.zig");
const json = @import("../json.zig");
const xml = @import("../xml.zig");
const yaml = @import("../yaml.zig");
const parquet = @import("../parquet.zig");
const loader = @import("../loader.zig");
const format = @import("../format.zig");
const pipeline = @import("../pipeline.zig");
const stats = @import("stats.zig");
const fatal = sqlite.fatal;

const Inspection = @This();
const Writer = std.Io.Writer;
const Reader = std.Io.Reader;
const Strings = []const []const u8;

allocator: std.mem.Allocator,
io: std.Io,
mode: args.InspectMode,
parsed: args.ParsedArgs,
err: *Writer,
out: *Writer,

pub fn runInspect(allocator: std.mem.Allocator, io: std.Io, mode: args.InspectMode, parsed: args.ParsedArgs, err: *Writer, out: *Writer) void {
    const inspection: Inspection = .{ .allocator = allocator, .io = io, .mode = mode, .parsed = parsed, .err = err, .out = out };
    inspection.run() catch |failure| switch (failure) {
        error.OutOfMemory => fatal("out of memory", err, .csv_error, .{}),
        error.WriteFailed => fatal("failed to write output", err, .usage, .{}),
    };
}

fn run(self: Inspection) !void {
    const p = self.parsed;
    if (self.mode == .schema or self.mode == .stats) return self.inspectTables();
    if (self.mode == .sample and p.input_format != .csv and p.input_format != .tsv)
        fatal("--sample is only supported with CSV and TSV input", self.err, .usage, .{});

    const file = if (p.files.len == 0) std.Io.File.stdin() else std.Io.Dir.cwd().openFile(self.io, p.files[0].path, .{}) catch |failure|
        fatal("cannot open file '{s}': {s}", self.err, .csv_error, .{ p.files[0].path, @errorName(failure) });
    defer if (p.files.len > 0) file.close(self.io);
    var buffer: [4096]u8 = undefined;
    var source = file.reader(self.io, &buffer);
    const reader = &source.interface;
    switch (p.input_format) {
        .csv, .tsv => try self.inspectCsv(reader),
        .json => try self.inspectJson(reader),
        .ndjson => try self.inspectNdjson(reader),
        .xml => try self.inspectXml(reader),
        .yaml, .parquet => try self.inspectLoadedFile(reader),
    }
}

fn inspectTables(self: Inspection) !void {
    var p = self.parsed;
    p.max_rows = null;
    p.has_stdin = !p.no_stdin and p.urls.len == 0 and !(std.Io.File.stdin().isTty(self.io) catch false);
    const db = sqlite.openDb(false, null, self.err);
    defer _ = c.sqlite3_close(db);
    const rows = pipeline.loadPipelineInputs(self.allocator, self.io, db, p, self.err);
    if (rows == 0 and (p.has_stdin or p.files.len > 0 or p.urls.len > 0))
        fatal("empty input", self.err, .csv_error, .{});

    const sql = "SELECT name, sql FROM sqlite_master WHERE type='table' ORDER BY rowid";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK)
        fatal("failed to list tables", self.err, .csv_error, .{});
    defer _ = c.sqlite3_finalize(stmt);

    var first = true;
    while (true) switch (c.sqlite3_step(stmt)) {
        c.SQLITE_DONE => return,
        c.SQLITE_ROW => {
            if (self.mode == .schema) {
                const ddl = sqlite.columnText(stmt.?, 1) orelse fatal("sqlite_master.sql is NULL", self.err, .sql_error, .{});
                if (!first) try self.out.writeByte('\n');
                try self.out.print("{s};\n", .{ddl});
                first = false;
            } else {
                const name = sqlite.columnText(stmt.?, 0) orelse continue;
                stats.printTableStats(self.allocator, db, name, self.out, self.err);
                try self.out.writeByte('\n');
            }
        },
        else => fatal("failed to list tables", self.err, .sql_error, .{}),
    };
}

fn report(self: Inspection, rows: usize, names: Strings, types: ?Strings) !void {
    if (self.mode == .validate) {
        var buffer: [32]u8 = undefined;
        try self.out.print("OK: {s} rows, {d} columns (", .{ loader.fmtThousands(&buffer, rows), names.len });
    }
    for (names, 0..) |name, i| {
        if (self.mode == .validate and i > 0) try self.out.writeAll(", ");
        try self.out.writeAll(name);
        if (self.mode == .validate or self.parsed.verbose)
            try self.out.print(" {s}", .{if (types) |t| t[i] else "TEXT"});
        if (self.mode == .columns) try self.out.writeByte('\n');
    }
    if (self.mode == .validate) try self.out.writeAll(")\n");
}

fn freeStrings(self: Inspection, strings: Strings) void {
    for (strings) |s| self.allocator.free(s);
    self.allocator.free(strings);
}

fn inspectLoadedFile(self: Inspection, reader: *Reader) !void {
    const db = sqlite.openDb(false, null, self.err);
    defer _ = c.sqlite3_close(db);
    const is_parquet = self.parsed.input_format == .parquet;
    const rows = if (is_parquet)
        parquet.loadParquetInput(self.allocator, self.io, db, "t", reader, null, self.err)
    else
        yaml.loadYamlInput(self.allocator, reader, db, "t", null, self.err);
    const columns = sqlite.getTableColumnsWithTypes(self.allocator, db, "t", self.err);
    defer columns.deinit(self.allocator);
    try self.report(rows, columns.names, if (is_parquet and self.mode == .columns) columns.types else null);
}

fn inspectXml(self: Inspection, reader: *Reader) !void {
    const root = self.parsed.xml_root_input;
    const row = self.parsed.xml_row_input;
    if (self.mode == .columns) {
        const names = xml.getXmlColumnNames(self.allocator, reader, root, row, self.err);
        defer self.freeStrings(names);
        return self.report(0, names, null);
    }
    const summary = xml.summarizeXml(self.allocator, reader, root, row, self.err);
    defer self.freeStrings(summary.col_names);
    try self.report(summary.row_count, summary.col_names, null);
}

fn inspectJson(self: Inspection, reader: *Reader) !void {
    const input = sqlite.readAllInput(self.allocator, reader, self.err, "JSON input");
    defer self.allocator.free(input);
    if (input.len == 0) fatal("empty input", self.err, .csv_error, .{});
    const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, input, .{}) catch
        fatal("failed to parse JSON input", self.err, .csv_error, .{});
    defer parsed.deinit();
    const result = json.firstJsonObject(parsed.value, self.parsed.json_path, self.err);
    const first = result.first_obj orelse fatal("empty JSON array: cannot determine column names", self.err, .csv_error, .{});
    if (first.count() == 0) fatal("first JSON object has no keys", self.err, .csv_error, .{});
    try self.report(result.row_count, first.keys(), null);
}

fn inspectNdjson(self: Inspection, reader: *Reader) !void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    var rows: usize = 0;
    while (true) {
        const line = json.readLine(self.allocator, reader) catch |failure| switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed => fatal("line {d}: failed to read NDJSON", self.err, .csv_error, .{rows + 1}),
        } orelse break;
        defer self.allocator.free(line);
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        rows += 1;
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, trimmed, .{}) catch
            fatal("line {d}: failed to parse NDJSON", self.err, .csv_error, .{rows});
        defer parsed.deinit();
        if (parsed.value != .object)
            fatal("line {d}: NDJSON element must be a JSON object", self.err, .csv_error, .{rows});
        if (rows > 1) continue;
        const keys = parsed.value.object.keys();
        if (self.mode == .columns) return self.report(rows, keys, null);
        if (keys.len == 0) fatal("line 1: first NDJSON object has no keys", self.err, .csv_error, .{});
        for (keys) |key| try names.append(arena.allocator(), try arena.allocator().dupe(u8, key));
    }
    if (rows == 0) fatal("empty NDJSON input", self.err, .csv_error, .{});
    try self.report(rows, names.items, null);
}

fn inspectCsv(self: Inspection, reader: *Reader) !void {
    const p = self.parsed;
    const delimiter = if (p.input_format == .tsv) "\t" else p.delimiter;
    var input = loader.CsvInput.init(self.allocator, reader, delimiter, self.err);
    defer input.deinit();
    const names = input.header() orelse fatal("empty input (no header row)", self.err, .csv_error, .{});
    defer self.freeStrings(names);
    if (self.mode == .columns and !p.verbose) return self.report(0, names, null);

    const infer = p.type_inference or self.mode == .columns;
    const sample_size = if (self.mode == .sample) p.sample_n else 0;
    if (infer or self.mode == .sample) input.readSample(@max(loader.inference_buffer_size, sample_size));
    const inferred = input.columnTypes(names.len, infer);
    defer self.allocator.free(inferred);
    const types = try self.allocator.alloc([]const u8, names.len);
    defer self.allocator.free(types);
    for (types, inferred) |*name, t| name.* = t.displayName();

    var rows = input.sample.items.len;
    if (self.mode == .validate) {
        var mismatched: usize = 0;
        for (input.sample.items) |row| {
            if (row.len != names.len) mismatched += 1;
        }
        while (input.next()) |row| {
            defer input.records.freeRecord(row);
            rows += 1;
            if (row.len != names.len) mismatched += 1;
        }
        if (mismatched > 0)
            try self.err.print("warning: {d} rows have mismatched column counts (expected {d})\n", .{ mismatched, names.len });
    }

    if (self.mode != .sample) return self.report(rows, names, types);
    var width: usize = 0;
    for (names) |name| width = @max(width, name.len);
    try self.err.print("# Schema ({d} columns):\n", .{names.len});
    for (names, types) |name, t| {
        try self.err.print("#   {s}", .{name});
        try @import("../visual.zig").writeSpaces(self.err, width + 2 - name.len);
        try self.err.print("{s}\n", .{t});
    }
    try self.err.flush();
    try self.writeRecord(names, names.len, delimiter);
    for (input.sample.items[0..@min(sample_size, rows)]) |row|
        try self.writeRecord(row, names.len, delimiter);
}

fn writeRecord(self: Inspection, row: Strings, columns: usize, delimiter: []const u8) !void {
    for (0..columns) |i| {
        if (i > 0) try self.out.writeAll(delimiter);
        try format.writeField(self.out, if (i < row.len) row[i] else "", delimiter);
    }
    try self.out.writeByte('\n');
}
