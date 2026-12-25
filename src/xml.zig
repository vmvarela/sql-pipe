//! XML row-based I/O — input loading and output formatting.
//!
//! Input
//! ─────
//!   loadXmlInput      — read row-based XML from stdin, create table `t`, insert rows.
//!   getXmlColumnNames — parse XML and return column names from the first row.
//!   summarizeXml      — parse XML, count rows, return column names (for --validate).
//!
//! Output
//! ──────
//!   writeXmlHeader  — emit the XML declaration and opening root element.
//!   writeXmlRow     — emit one SQLite result row as a compact XML row element.
//!   writeXmlFooter  — emit the closing root element.
//!
//! XML format (output)
//! ───────────────────
//!   <?xml version="1.0" encoding="UTF-8"?>
//!   <results>
//!   <row><name>Alice</name><age>30</age></row>
//!   </results>
//!
//! XML format (input)
//! ──────────────────
//!   Row-based only: each direct child of the root element is a row.
//!   Each child of a row element is a column (element name = column name,
//!   text content = value). Nested elements inside a column are captured as
//!   raw XML strings. Supported entities: &amp; &lt; &gt; &quot; &apos;
//!   CDATA sections are preserved as raw markup. Input must be well-formed UTF-8 XML; no DTDs.

const std = @import("std");
const xml = @import("zig_xml");
const c = @import("c");

const sqlite_helpers = @import("sqlite.zig");

const createAllTextTable = sqlite_helpers.createAllTextTable;
const prepareInsertStmt = sqlite_helpers.prepareInsertStmt;
const beginTransaction = sqlite_helpers.beginTransaction;
const commitTransaction = sqlite_helpers.commitTransaction;
const fatal = sqlite_helpers.fatal;
const sqlite_static = sqlite_helpers.sqlite_static;

// ─── XML escaping ─────────────────────────────────────

/// writeXmlEscaped(writer, s) → !void
///
/// Pre:  s is a valid UTF-8 slice
/// Post: s is emitted to writer with XML character entity escaping:
///       '&' → "&amp;", '<' → "&lt;", '>' → "&gt;",
///       '"' → "&quot;", '\'' → "&apos;"
pub fn writeXmlEscaped(writer: *std.Io.Writer, s: []const u8) !void {
    for (s) |ch| {
        switch (ch) {
            '&' => try writer.writeAll("&amp;"),
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            '"' => try writer.writeAll("&quot;"),
            '\'' => try writer.writeAll("&apos;"),
            else => try writer.writeByte(ch),
        }
    }
}

/// decodeEntities(allocator, s) → ![]u8
///
/// Pre:  s is a valid UTF-8 slice, possibly containing XML entity references
/// Post: &amp;→&, &lt;→<, &gt;→>, &quot;→", &apos;→'
///       Returns a newly allocated slice; caller must free.
fn decodeEntities(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') {
            if (std.mem.startsWith(u8, s[i..], "&amp;")) {
                try out.append(allocator, '&');
                i += 5;
            } else if (std.mem.startsWith(u8, s[i..], "&lt;")) {
                try out.append(allocator, '<');
                i += 4;
            } else if (std.mem.startsWith(u8, s[i..], "&gt;")) {
                try out.append(allocator, '>');
                i += 4;
            } else if (std.mem.startsWith(u8, s[i..], "&quot;")) {
                try out.append(allocator, '"');
                i += 6;
            } else if (std.mem.startsWith(u8, s[i..], "&apos;")) {
                try out.append(allocator, '\'');
                i += 6;
            } else if (std.mem.startsWith(u8, s[i..], "&#")) {
                // Numeric character reference: &#NNN; (decimal) or &#xNNN; (hex)
                const ref_start = i;
                i += 2; // past "&#"
                const is_hex = i < s.len and (s[i] == 'x' or s[i] == 'X');
                if (is_hex) i += 1;
                const digits_start = i;
                while (i < s.len and s[i] != ';') : (i += 1) {}
                if (i < s.len and i > digits_start) {
                    const digits = s[digits_start..i];
                    i += 1; // past ';'
                    const codepoint = if (is_hex)
                        std.fmt.parseInt(u21, digits, 16) catch null
                    else
                        std.fmt.parseInt(u21, digits, 10) catch null;
                    if (codepoint) |cp| {
                        var utf8_buf: [4]u8 = undefined;
                        const len = std.unicode.utf8Encode(cp, &utf8_buf) catch {
                            // Invalid codepoint — pass through as-is
                            try out.appendSlice(allocator, s[ref_start..i]);
                            continue;
                        };
                        try out.appendSlice(allocator, utf8_buf[0..len]);
                        continue;
                    }
                }
                // Malformed numeric reference — pass through as-is
                try out.appendSlice(allocator, s[ref_start..i]);
            } else {
                // Unknown named entity — pass through as-is
                try out.append(allocator, s[i]);
                i += 1;
            }
        } else {
            try out.append(allocator, s[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

// ─── Output formatting ────────────────────────────────

/// writeXmlHeader(writer, root_name) → !void
///
/// Pre:  root_name is a valid XML element name
/// Post: XML declaration and opening root element written:
///       <?xml version="1.0" encoding="UTF-8"?>\n<root_name>\n
pub fn writeXmlHeader(writer: *std.Io.Writer, root_name: []const u8) !void {
    try writer.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
    try writer.writeByte('<');
    try writer.writeAll(root_name);
    try writer.writeAll(">\n");
}

/// writeXmlRow(stmt, col_count, col_names, writer, row_name) → !void
///
/// Pre:  sqlite3_step returned SQLITE_ROW for stmt
///       col_count = sqlite3_column_count(stmt) > 0
///       col_names.len ≥ col_count; row_name is a valid XML element name
/// Post: compact row written: <row_name><col>value</col>...</row_name>\n
///       NULL → empty element body; all text values are XML-escaped
pub fn writeXmlRow(
    stmt: *c.sqlite3_stmt,
    col_count: c_int,
    col_names: []const [*:0]const u8,
    writer: *std.Io.Writer,
    row_name: []const u8,
    null_value: ?[]const u8,
) !void {
    try writer.writeByte('<');
    try writer.writeAll(row_name);
    try writer.writeByte('>');
    var i: c_int = 0;
    while (i < col_count) : (i += 1) {
        const name = std.mem.span(col_names[@intCast(i)]);
        try writer.writeByte('<');
        try writer.writeAll(name);
        try writer.writeByte('>');
        switch (c.sqlite3_column_type(stmt, i)) {
            c.SQLITE_NULL => {
                const text = null_value orelse "";
                try writeXmlEscaped(writer, text);
            },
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
                    try writeXmlEscaped(writer, text);
                }
            },
        }
        try writer.writeAll("</");
        try writer.writeAll(name);
        try writer.writeByte('>');
    }
    try writer.writeAll("</");
    try writer.writeAll(row_name);
    try writer.writeAll(">\n");
}

/// writeXmlFooter(writer, root_name) → !void
///
/// Pre:  root_name is a valid XML element name
/// Post: closing root element written: </root_name>\n
pub fn writeXmlFooter(writer: *std.Io.Writer, root_name: []const u8) !void {
    try writer.writeAll("</");
    try writer.writeAll(root_name);
    try writer.writeAll(">\n");
}

// zig-xml validates the document; this adapter only maps its events to rows.
const XmlParser = struct {
    reader: xml.Reader.Static,
    allocator: std.mem.Allocator,
    stderr: *std.Io.Writer,

    const Column = struct {
        name: []const u8,
        value: ?[]u8,
    };

    fn init(allocator: std.mem.Allocator, data: []const u8, stderr: *std.Io.Writer) XmlParser {
        return .{
            .reader = .init(allocator, data, .{ .namespace_aware = false, .updateLocation = countBytes }),
            .allocator = allocator,
            .stderr = stderr,
        };
    }

    fn deinit(self: *XmlParser) void {
        self.reader.deinit();
    }

    // Use the reader's public location callback to preserve original byte slices.
    fn countBytes(loc: *xml.Location, bytes: []const u8) void {
        loc.column += bytes.len;
    }

    fn failAt(self: *XmlParser, byte_offset: usize, comptime fmt: []const u8, args: anytype) noreturn {
        var loc: xml.Location = .{ .line = 1, .column = 1 };
        xml.Location.updateBytes(&loc, self.reader.data[0..byte_offset]);
        fatal("xml: line {d}, col {d}: " ++ fmt, self.stderr, .csv_error, .{ loc.line, loc.column } ++ args);
    }

    fn readError(self: *XmlParser, err: xml.Reader.ReadError) noreturn {
        if (err == error.MalformedXml)
            self.failAt(self.reader.interface.errorLocation().column - 1, "{s}", .{@tagName(self.reader.interface.errorCode())});
        fatal("xml: {s}", self.stderr, .csv_error, .{@errorName(err)});
    }

    fn read(self: *XmlParser) xml.Reader.Node {
        return self.reader.interface.read() catch |err| self.readError(err);
    }

    fn offset(self: *XmlParser) usize {
        return self.reader.interface.location().column - 1;
    }

    fn name(self: *XmlParser) []const u8 {
        const start = self.offset() + 1;
        const len = self.reader.interface.elementName().len;
        return self.reader.data[start..][0..len];
    }

    fn skipElement(self: *XmlParser) void {
        self.reader.interface.skipElement() catch |err| self.readError(err);
    }

    fn finish(self: *XmlParser) void {
        while (self.read() != .eof) {}
    }

    fn openContainer(self: *XmlParser, root: ?[]const u8) void {
        self.reader.interface.skipProlog() catch |err| self.readError(err);
        const wanted = root orelse return;
        if (std.mem.eql(u8, self.name(), wanted)) return;
        while (true) switch (self.read()) {
            .element_start => {
                if (std.mem.eql(u8, self.name(), wanted)) return;
                self.skipElement();
            },
            .element_end, .eof => self.failAt(self.offset(), "element '{s}' not found as a direct child of the root", .{wanted}),
            else => {},
        };
    }

    fn nextTag(self: *XmlParser) xml.Reader.Node {
        while (true) switch (self.read()) {
            .element_start => return .element_start,
            .element_end => return .element_end,
            .comment, .pi => {},
            .text => if (std.mem.trim(u8, self.reader.interface.textRaw(), " \t\r\n").len != 0)
                self.failAt(self.offset(), "expected element", .{}),
            else => self.failAt(self.offset(), "expected element", .{}),
        };
    }

    fn readValue(self: *XmlParser) !?[]u8 {
        const open = self.offset();
        var node = self.read();
        const start = self.offset();
        if (node == .element_end and start == open) return null;
        var depth: usize = 0;
        var mixed = false;
        while (true) : (node = self.read()) switch (node) {
            .element_start => {
                mixed = true;
                depth += 1;
            },
            .element_end => {
                if (depth == 0) {
                    const raw = self.reader.data[start..self.offset()];
                    return if (mixed) try self.allocator.dupe(u8, raw) else try decodeEntities(self.allocator, raw);
                }
                depth -= 1;
            },
            .comment, .pi, .cdata => mixed = true,
            .eof => self.failAt(self.offset(), "unexpected end of element", .{}),
            else => {},
        };
    }

    fn nextRow(self: *XmlParser, row_filter: ?[]const u8) !?[]Column {
        while (self.nextTag() == .element_start) {
            if (row_filter) |filter| if (!std.mem.eql(u8, self.name(), filter)) {
                self.skipElement();
                continue;
            };
            var cols: std.ArrayList(Column) = .empty;
            errdefer {
                for (cols.items) |col| if (col.value) |v| self.allocator.free(v);
                cols.deinit(self.allocator);
            }
            while (self.nextTag() == .element_start) {
                const col_name = self.name();
                try cols.ensureUnusedCapacity(self.allocator, 1);
                cols.appendAssumeCapacity(.{ .name = col_name, .value = try self.readValue() });
            }
            return try cols.toOwnedSlice(self.allocator);
        }
        self.finish();
        return null;
    }
};

/// Fatal with a message that the XML document has no row elements.
/// When xml_row is non-null, the message includes the expected row tag name.
fn fatalNoRows(xml_row: ?[]const u8, stderr_writer: *std.Io.Writer) noreturn {
    if (xml_row) |row_tag|
        fatal("XML document has no '{s}' elements (check --xml-row value)", stderr_writer, .csv_error, .{row_tag})
    else
        fatal("XML document has no row elements", stderr_writer, .csv_error, .{});
}

// ─── Public input functions ───────────────────────────

/// getXmlColumnNames(allocator, reader, xml_root, xml_row, stderr_writer) → [][]const u8
///
/// Pre:  reader is positioned at the start of a row-based XML document
/// Post: returns an allocated slice of column names (from the first row);
///       caller must free each name and the slice
///       aborts on any parse or I/O error
///
/// xml_root: when non-null, navigate to this element as the row container
/// xml_row:  when non-null, only elements with this tag are treated as rows
pub fn getXmlColumnNames(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    xml_root: ?[]const u8,
    xml_row: ?[]const u8,
    stderr_writer: *std.Io.Writer,
) [][]const u8 {
    const buf = sqlite_helpers.readAllInput(allocator, reader, stderr_writer, "XML input");
    defer allocator.free(buf);
    if (buf.len == 0) fatal("empty input", stderr_writer, .csv_error, .{});

    var p = XmlParser.init(allocator, buf, stderr_writer);
    defer p.deinit();
    p.openContainer(xml_root);

    const cols = p.nextRow(xml_row) catch
        fatal("out of memory parsing XML", stderr_writer, .csv_error, .{});
    if (cols == null) fatalNoRows(xml_row, stderr_writer);
    p.finish();
    defer {
        for (cols.?) |col| if (col.value) |v| allocator.free(v);
        allocator.free(cols.?);
    }

    var names: std.ArrayList([]const u8) = .empty;
    for (cols.?) |col| {
        const owned = allocator.dupe(u8, col.name) catch
            fatal("out of memory", stderr_writer, .csv_error, .{});
        names.append(allocator, owned) catch fatal("out of memory", stderr_writer, .csv_error, .{});
    }
    return names.toOwnedSlice(allocator) catch fatal("out of memory", stderr_writer, .csv_error, .{});
}

/// XmlSummary — result of summarizeXml.
pub const XmlSummary = struct {
    /// Total row element count.
    row_count: usize,
    /// Column names from the first row; all are reported as TEXT.
    /// Owned: caller must free each name and the slice.
    col_names: [][]const u8,
};

/// summarizeXml(allocator, reader, xml_root, xml_row, stderr_writer) → XmlSummary
///
/// Pre:  reader is positioned at the start of a row-based XML document
/// Post: parses the entire document; returns row count and column names
///       aborts on any parse or I/O error
///
/// xml_root: when non-null, navigate to this element as the row container
/// xml_row:  when non-null, only elements with this tag are treated as rows
pub fn summarizeXml(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    xml_root: ?[]const u8,
    xml_row: ?[]const u8,
    stderr_writer: *std.Io.Writer,
) XmlSummary {
    const buf = sqlite_helpers.readAllInput(allocator, reader, stderr_writer, "XML input");
    defer allocator.free(buf);
    if (buf.len == 0) fatal("empty input", stderr_writer, .csv_error, .{});

    var p = XmlParser.init(allocator, buf, stderr_writer);
    defer p.deinit();
    p.openContainer(xml_root);

    var row_count: usize = 0;
    var col_names: ?[][]const u8 = null;

    while (true) {
        const cols = p.nextRow(xml_row) catch
            fatal("out of memory parsing XML", stderr_writer, .csv_error, .{});
        if (cols == null) break;
        defer {
            for (cols.?) |col| if (col.value) |v| allocator.free(v);
            allocator.free(cols.?);
        }
        row_count += 1;
        if (col_names == null) {
            var names: std.ArrayList([]const u8) = .empty;
            for (cols.?) |col| {
                const owned = allocator.dupe(u8, col.name) catch
                    fatal("out of memory", stderr_writer, .csv_error, .{});
                names.append(allocator, owned) catch fatal("out of memory", stderr_writer, .csv_error, .{});
            }
            col_names = names.toOwnedSlice(allocator) catch
                fatal("out of memory", stderr_writer, .csv_error, .{});
        }
    }

    if (col_names == null) fatalNoRows(xml_row, stderr_writer);
    return .{ .row_count = row_count, .col_names = col_names.? };
}

/// loadXmlInput(allocator, reader, db, table_name, xml_root, xml_row, max_rows, stderr_writer) → usize
///
/// Pre:  reader is positioned at the start of a row-based XML document
///       db is an open, empty SQLite database
/// Post: table is created with TEXT columns from the first row's element names;
///       all row elements are inserted; transaction is committed
///       result = number of rows inserted
///       aborts the process on any parse, I/O, or SQL error
///
/// table_name: name of the SQLite table to create
/// xml_root: when non-null, navigate to this element as the row container
/// xml_row:  when non-null, only elements with this tag are treated as rows
pub fn loadXmlInput(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    db: *c.sqlite3,
    table_name: []const u8,
    xml_root: ?[]const u8,
    xml_row: ?[]const u8,
    max_rows: ?usize,
    stderr_writer: *std.Io.Writer,
) usize {
    const buf = sqlite_helpers.readAllInput(allocator, reader, stderr_writer, "XML input");
    defer allocator.free(buf);
    if (buf.len == 0) return 0; // Empty input - return 0 rows gracefully

    var p = XmlParser.init(allocator, buf, stderr_writer);
    defer p.deinit();
    p.openContainer(xml_root);

    // Column names determined from the first row; kept for schema consistency
    var col_names: ?[][]const u8 = null;
    defer if (col_names) |names| {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    };

    var insert_stmt: ?*c.sqlite3_stmt = null;
    defer if (insert_stmt) |s| {
        _ = c.sqlite3_finalize(s);
    };

    var rows_inserted: usize = 0;
    var in_transaction = false;

    while (true) {
        const cols = p.nextRow(xml_row) catch
            fatal("out of memory parsing XML", stderr_writer, .csv_error, .{});
        if (cols == null) break;

        defer {
            for (cols.?) |col| if (col.value) |v| allocator.free(v);
            allocator.free(cols.?);
        }

        rows_inserted += 1;
        sqlite_helpers.checkMaxRows(rows_inserted, max_rows, stderr_writer);

        if (col_names == null) {
            // First row: extract schema, create table, begin transaction
            var names: std.ArrayList([]const u8) = .empty;
            for (cols.?) |col| {
                const owned = allocator.dupe(u8, col.name) catch
                    fatal("out of memory", stderr_writer, .csv_error, .{});
                names.append(allocator, owned) catch fatal("out of memory", stderr_writer, .csv_error, .{});
            }
            if (names.items.len == 0)
                fatal("first XML row element has no column children", stderr_writer, .csv_error, .{});
            col_names = names.toOwnedSlice(allocator) catch fatal("out of memory", stderr_writer, .csv_error, .{});

            createAllTextTable(allocator, db, table_name, col_names.?, stderr_writer);
            beginTransaction(db, stderr_writer);
            in_transaction = true;
            insert_stmt = prepareInsertStmt(allocator, db, table_name, col_names.?.len, stderr_writer);
        }

        // Bind column values by name (order in row may differ from schema order)
        const stmt = insert_stmt.?;
        _ = c.sqlite3_reset(stmt);
        _ = c.sqlite3_clear_bindings(stmt);

        for (col_names.?, 0..) |col_name, j| {
            const param_idx: c_int = @intCast(j + 1);
            // Find this column's value in the current row (linear search; n is small)
            const value: ?[]u8 = blk: {
                for (cols.?) |col| {
                    if (std.mem.eql(u8, col.name, col_name)) break :blk col.value;
                }
                break :blk null; // column absent in this row → NULL
            };
            if (value) |v| {
                if (c.sqlite3_bind_text(stmt, param_idx, v.ptr, @intCast(v.len), sqlite_static) != c.SQLITE_OK)
                    fatal("{s}", stderr_writer, .sql_error, .{std.mem.span(c.sqlite3_errmsg(db))});
            } else {
                if (c.sqlite3_bind_null(stmt, param_idx) != c.SQLITE_OK)
                    fatal("{s}", stderr_writer, .sql_error, .{std.mem.span(c.sqlite3_errmsg(db))});
            }
        }

        if (c.sqlite3_step(stmt) != c.SQLITE_DONE)
            fatal("{s}", stderr_writer, .sql_error, .{std.mem.span(c.sqlite3_errmsg(db))});
    }

    if (col_names == null) fatalNoRows(xml_row, stderr_writer);
    if (in_transaction) commitTransaction(db, stderr_writer);
    return rows_inserted;
}

// ─── Unit tests ───────────────────────────────────────

test "decodeEntities: predefined XML entities" {
    const allocator = std.testing.allocator;
    const result = try decodeEntities(allocator, "&amp;&lt;&gt;&quot;&apos;");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("&<>\"'", result);
}

test "decodeEntities: plain text unchanged" {
    const allocator = std.testing.allocator;
    const result = try decodeEntities(allocator, "hello world");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("hello world", result);
}

test "decodeEntities: unknown entity passthrough" {
    const allocator = std.testing.allocator;
    const result = try decodeEntities(allocator, "&copy;");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("&copy;", result);
}

test "decodeEntities: numeric decimal reference" {
    const allocator = std.testing.allocator;
    const result = try decodeEntities(allocator, "&#65;"); // 'A'
    defer allocator.free(result);
    try std.testing.expectEqualStrings("A", result);
}

test "decodeEntities: numeric hex reference" {
    const allocator = std.testing.allocator;
    const result = try decodeEntities(allocator, "&#x41;"); // 'A'
    defer allocator.free(result);
    try std.testing.expectEqualStrings("A", result);
}

test "writeXmlEscaped: escapes special characters" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try writeXmlEscaped(&writer, "a&b<c>d\"e'f");
    const written = std.Io.Writer.buffered(&writer);
    try std.testing.expectEqualStrings("a&amp;b&lt;c&gt;d&quot;e&apos;f", written);
}

test "writeXmlEscaped: plain text unchanged" {
    var buf: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try writeXmlEscaped(&writer, "hello world 123");
    const written = std.Io.Writer.buffered(&writer);
    try std.testing.expectEqualStrings("hello world 123", written);
}

test "writeXmlHeader and writeXmlFooter" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try writeXmlHeader(&writer, "results");
    try writeXmlFooter(&writer, "results");
    const written = std.Io.Writer.buffered(&writer);
    try std.testing.expectEqualStrings(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<results>\n</results>\n",
        written,
    );
}

test "XmlParser.nextRow: simple row with two columns" {
    const allocator = std.testing.allocator;
    var err_buf: [256]u8 = undefined;
    var err_writer: std.Io.Writer = .fixed(&err_buf);

    const input = "<results><row><name>Alice</name><age>30</age></row></results>";
    var p = XmlParser.init(std.testing.allocator, input, &err_writer);
    defer p.deinit();
    p.openContainer(null);

    const cols = try p.nextRow(null);
    try std.testing.expect(cols != null);
    defer {
        for (cols.?) |col| if (col.value) |v| allocator.free(v);
        allocator.free(cols.?);
    }
    try std.testing.expectEqual(@as(usize, 2), cols.?.len);
    try std.testing.expectEqualStrings("name", cols.?[0].name);
    try std.testing.expectEqualStrings("Alice", cols.?[0].value.?);
    try std.testing.expectEqualStrings("age", cols.?[1].name);
    try std.testing.expectEqualStrings("30", cols.?[1].value.?);

    // No more rows
    const next = try p.nextRow(null);
    try std.testing.expect(next == null);
}

test "XmlParser.nextRow: self-closing column is null" {
    const allocator = std.testing.allocator;
    var err_buf: [256]u8 = undefined;
    var err_writer: std.Io.Writer = .fixed(&err_buf);

    const input = "<r><row><name/><age>5</age></row></r>";
    var p = XmlParser.init(std.testing.allocator, input, &err_writer);
    defer p.deinit();
    p.openContainer(null);

    const cols = try p.nextRow(null);
    try std.testing.expect(cols != null);
    defer {
        for (cols.?) |col| if (col.value) |v| allocator.free(v);
        allocator.free(cols.?);
    }
    try std.testing.expectEqual(@as(usize, 2), cols.?.len);
    try std.testing.expectEqualStrings("name", cols.?[0].name);
    try std.testing.expect(cols.?[0].value == null); // self-closing → null
    try std.testing.expectEqualStrings("5", cols.?[1].value.?);
}

test "XmlParser.nextRow: entities decoded in content" {
    const allocator = std.testing.allocator;
    var err_buf: [256]u8 = undefined;
    var err_writer: std.Io.Writer = .fixed(&err_buf);

    const input = "<r><row><val>Alice &amp; Bob &lt;test&gt;</val></row></r>";
    var p = XmlParser.init(std.testing.allocator, input, &err_writer);
    defer p.deinit();
    p.openContainer(null);

    const cols = try p.nextRow(null);
    try std.testing.expect(cols != null);
    defer {
        for (cols.?) |col| if (col.value) |v| allocator.free(v);
        allocator.free(cols.?);
    }
    try std.testing.expectEqualStrings("Alice & Bob <test>", cols.?[0].value.?);
}

test "XmlParser.nextRow: empty document returns null" {
    var err_buf: [256]u8 = undefined;
    var err_writer: std.Io.Writer = .fixed(&err_buf);

    const input = "<r></r>";
    var p = XmlParser.init(std.testing.allocator, input, &err_writer);
    defer p.deinit();
    p.openContainer(null);

    const cols = try p.nextRow(null);
    try std.testing.expect(cols == null);
}

test "XmlParser: XML declaration in prologue" {
    var err_buf: [256]u8 = undefined;
    var err_writer: std.Io.Writer = .fixed(&err_buf);

    const input = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<results></results>";
    var p = XmlParser.init(std.testing.allocator, input, &err_writer);
    defer p.deinit();
    p.openContainer(null);
    try std.testing.expectEqualStrings("results", p.name());
    try std.testing.expect(try p.nextRow(null) == null);
}

test "XmlParser: nested markup preserved" {
    const allocator = std.testing.allocator;
    var err_buf: [256]u8 = undefined;
    var err_writer: std.Io.Writer = .fixed(&err_buf);

    const input = "<r><row><col><a><b>text</b></a></col></row></r>";
    var p = XmlParser.init(std.testing.allocator, input, &err_writer);
    defer p.deinit();
    p.openContainer(null);

    const cols = try p.nextRow(null);
    try std.testing.expect(cols != null);
    defer {
        for (cols.?) |col| if (col.value) |v| allocator.free(v);
        allocator.free(cols.?);
    }
    try std.testing.expectEqual(@as(usize, 1), cols.?.len);
    try std.testing.expectEqualStrings("col", cols.?[0].name);
    // Mixed/nested content is returned as raw XML substring
    try std.testing.expectEqualStrings("<a><b>text</b></a>", cols.?[0].value.?);
}

test "XmlParser: processing instruction preserved as raw markup" {
    const allocator = std.testing.allocator;
    var err_buf: [256]u8 = undefined;
    var err_writer: std.Io.Writer = .fixed(&err_buf);

    const input = "<r><row><c><?p a&amp;b?></c></row></r>";
    var p = XmlParser.init(std.testing.allocator, input, &err_writer);
    defer p.deinit();
    p.openContainer(null);

    const cols = try p.nextRow(null);
    try std.testing.expect(cols != null);
    defer {
        for (cols.?) |col| if (col.value) |v| allocator.free(v);
        allocator.free(cols.?);
    }
    try std.testing.expectEqual(@as(usize, 1), cols.?.len);
    // A PI is markup, not text: its bytes must not be entity-decoded.
    try std.testing.expectEqualStrings("<?p a&amp;b?>", cols.?[0].value.?);
}

test "XmlParser.nextRow: row_tag_filter skips non-matching elements" {
    const allocator = std.testing.allocator;
    var err_buf: [256]u8 = undefined;
    var err_writer: std.Io.Writer = .fixed(&err_buf);

    const input = "<root><meta><x>1</x></meta><item><name>Alice</name></item>" ++
        "<meta><x>2</x></meta><item><name>Bob</name></item></root>";
    var p = XmlParser.init(std.testing.allocator, input, &err_writer);
    defer p.deinit();
    p.openContainer(null);

    const row1 = try p.nextRow("item");
    try std.testing.expect(row1 != null);
    defer {
        for (row1.?) |col| if (col.value) |v| allocator.free(v);
        allocator.free(row1.?);
    }
    try std.testing.expectEqualStrings("Alice", row1.?[0].value.?);

    const row2 = try p.nextRow("item");
    try std.testing.expect(row2 != null);
    defer {
        for (row2.?) |col| if (col.value) |v| allocator.free(v);
        allocator.free(row2.?);
    }
    try std.testing.expectEqualStrings("Bob", row2.?[0].value.?);

    const row3 = try p.nextRow("item");
    try std.testing.expect(row3 == null);
}
