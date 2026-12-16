const std = @import("std");
const c = @import("c");
const json_mod = @import("json.zig");
const sqlite_mod = @import("sqlite.zig");
const xml_mod = @import("xml.zig");

pub const InputFormat = enum {
    csv,
    tsv,
    json,
    ndjson,
    xml,
    yaml,
    parquet,

    pub fn parse(s: []const u8) error{InvalidInputFormat}!InputFormat {
        return std.meta.stringToEnum(InputFormat, s) orelse error.InvalidInputFormat;
    }

    pub fn fromExtension(filename: []const u8) ?InputFormat {
        const inner = stripGzExtension(filename);
        const ext = std.fs.path.extension(inner);
        if (ext.len == 0) return null;
        const ext_no_dot = ext[1..];
        if (std.mem.eql(u8, ext_no_dot, "yml")) return .yaml;
        return std.meta.stringToEnum(InputFormat, ext_no_dot);
    }

    pub fn isGzipExtension(filename: []const u8) bool {
        return std.mem.endsWith(u8, filename, ".gz");
    }

    pub fn stripGzExtension(filename: []const u8) []const u8 {
        if (!isGzipExtension(filename)) return filename;
        return filename[0 .. filename.len - 3];
    }
};

pub const OutputFormat = enum {
    csv,
    tsv,
    json,
    ndjson,
    xml,
    markdown,
    html,
    sql,

    pub fn parse(s: []const u8) error{InvalidOutputFormat}!OutputFormat {
        if (std.mem.eql(u8, s, "md")) return .markdown;
        return std.meta.stringToEnum(OutputFormat, s) orelse error.InvalidOutputFormat;
    }

    pub fn fromExtension(filename: []const u8) ?OutputFormat {
        const ext = std.fs.path.extension(filename);
        if (ext.len == 0) return null;
        return parse(ext[1..]) catch null;
    }
};

pub const WriteOpts = struct {
    header: bool = false,
    xml_root: []const u8 = "results",
    xml_row: []const u8 = "row",
    sql_table: []const u8 = "t",
    html_class: []const u8 = "",
    null_value: ?[]const u8 = null,
};

pub const OutputWriter = struct {
    format: OutputFormat,
    opts: WriteOpts,
    first_row: bool = true,
    col_names: []const [*:0]const u8 = &.{},
    col_count: c_int = 0,

    pub fn deinit(self: *OutputWriter, allocator: std.mem.Allocator) void {
        allocator.free(self.col_names);
    }

    pub fn begin(
        self: *OutputWriter,
        allocator: std.mem.Allocator,
        stmt: ?*c.sqlite3_stmt,
        col_count: c_int,
        writer: *std.Io.Writer,
    ) !void {
        self.col_count = col_count;

        switch (self.format) {
            .json, .ndjson, .xml, .html, .sql => {
                const names = try allocator.alloc([*:0]const u8, @intCast(col_count));
                var i: c_int = 0;
                while (i < col_count) : (i += 1) {
                    names[@intCast(i)] = c.sqlite3_column_name(stmt, i);
                }
                self.col_names = names;
            },
            .csv, .tsv => {
                if (self.opts.header and col_count > 0)
                    try csvPrintHeaderRow(stmt.?, col_count, writer, self.csvDelimiter());
            },
            .markdown => unreachable,
        }

        switch (self.format) {
            .json => try writer.writeByte('['),
            .xml => try xml_mod.writeXmlHeader(writer, self.opts.xml_root),
            .html => {
                try writer.writeAll("<table");
                if (self.opts.html_class.len > 0) {
                    try writer.writeAll(" class=\"");
                    try xml_mod.writeXmlEscaped(writer, self.opts.html_class);
                    try writer.writeByte('"');
                }
                try writer.writeAll(">\n");
                if (self.opts.header) {
                    try writer.writeAll("<thead><tr>");
                    var i: c_int = 0;
                    while (i < col_count) : (i += 1) {
                        try writer.writeAll("<th>");
                        try xml_mod.writeXmlEscaped(writer, std.mem.span(self.col_names[@intCast(i)]));
                        try writer.writeAll("</th>");
                    }
                    try writer.writeAll("</tr></thead>\n");
                }
                try writer.writeAll("<tbody>\n");
            },
            else => {},
        }
    }

    pub fn writeRow(
        self: *OutputWriter,
        stmt: *c.sqlite3_stmt,
        writer: *std.Io.Writer,
    ) !void {
        switch (self.format) {
            .json => {
                try json_mod.printJsonRow(stmt, self.col_count, self.col_names, writer, self.first_row);
                self.first_row = false;
            },
            .ndjson => try json_mod.printNdjsonRow(stmt, self.col_count, self.col_names, writer),
            .csv, .tsv => try csvPrintRow(stmt, self.col_count, writer, self.csvDelimiter(), self.opts.null_value),
            .xml => try xml_mod.writeXmlRow(
                stmt,
                self.col_count,
                self.col_names,
                writer,
                self.opts.xml_row,
                self.opts.null_value,
            ),
            .sql => try self.writeSqlRow(stmt, writer),
            .html => try writeHtmlRow(stmt, self.col_count, writer, self.opts.null_value),
            .markdown => unreachable,
        }
    }

    pub fn end(self: *OutputWriter, writer: *std.Io.Writer) !void {
        switch (self.format) {
            .json => try writer.writeAll("]\n"),
            .xml => try xml_mod.writeXmlFooter(writer, self.opts.xml_root),
            .html => try writer.writeAll("</tbody>\n</table>\n"),
            else => {},
        }
    }

    fn csvDelimiter(self: OutputWriter) []const u8 {
        return if (self.format == .tsv) "\t" else ",";
    }

    fn writeSqlRow(self: *OutputWriter, stmt: *c.sqlite3_stmt, writer: *std.Io.Writer) !void {
        try writer.writeAll("INSERT INTO ");
        try sqlite_mod.identifier(self.opts.sql_table).format(writer);
        try writer.writeAll(" (");
        const col_count: usize = @intCast(self.col_count);
        for (0..col_count) |j| {
            if (j > 0) try writer.writeAll(", ");
            try sqlite_mod.identifier(std.mem.span(self.col_names[j])).format(writer);
        }
        try writer.writeAll(") VALUES (");
        for (0..col_count) |j| {
            const i: c_int = @intCast(j);
            if (j > 0) try writer.writeAll(", ");
            switch (c.sqlite3_column_type(stmt, i)) {
                c.SQLITE_NULL => try writer.writeAll("NULL"),
                c.SQLITE_INTEGER => try writer.print("{d}", .{c.sqlite3_column_int64(stmt, i)}),
                c.SQLITE_FLOAT => try writeSqlFloat(writer, c.sqlite3_column_double(stmt, i)),
                c.SQLITE_BLOB => {
                    const len = c.sqlite3_column_bytes(stmt, i);
                    if (len == 0) {
                        try writer.writeAll("X''");
                    } else {
                        const blob = c.sqlite3_column_blob(stmt, i) orelse unreachable;
                        const data = @as([*]const u8, @ptrCast(blob))[0..@intCast(len)];
                        const hex = "0123456789ABCDEF";
                        try writer.writeAll("X'");
                        for (data) |byte| {
                            try writer.writeByte(hex[byte >> 4]);
                            try writer.writeByte(hex[byte & 0x0F]);
                        }
                        try writer.writeByte('\'');
                    }
                },
                else => {
                    if (sqlite_mod.columnText(stmt, i)) |text| {
                        try sqlite_mod.literal(text).format(writer);
                    } else {
                        try writer.writeAll("NULL");
                    }
                },
            }
        }
        try writer.writeAll(");\n");
    }
};

fn writeSqlFloat(writer: *std.Io.Writer, value: f64) !void {
    // SQLite parses bare digits as an integer, so print the exact digits when they fit.
    const limit: f64 = 1 << 63;
    if (value >= -limit and value < limit and value == @trunc(value))
        return writer.print("{d}", .{@as(i64, @intFromFloat(value))});
    return writer.print("{d}", .{value});
}

pub fn writeField(writer: *std.Io.Writer, value: []const u8, delimiter: []const u8) !void {
    const needs_quoting = std.mem.indexOf(u8, value, delimiter) != null or
        std.mem.indexOfAny(u8, value, "\"\n\r") != null;
    if (needs_quoting) {
        try writer.writeByte('"');
        for (value) |ch| {
            if (ch == '"') try writer.writeByte('"');
            try writer.writeByte(ch);
        }
        try writer.writeByte('"');
    } else {
        try writer.writeAll(value);
    }
}

fn csvPrintRow(
    stmt: *c.sqlite3_stmt,
    col_count: c_int,
    writer: *std.Io.Writer,
    delimiter: []const u8,
    null_value: ?[]const u8,
) !void {
    var i: c_int = 0;
    while (i < col_count) : (i += 1) {
        if (i > 0) try writer.writeAll(delimiter);
        if (c.sqlite3_column_type(stmt, i) == c.SQLITE_NULL) {
            const text = null_value orelse "NULL";
            try writeField(writer, text, delimiter);
        } else {
            if (sqlite_mod.columnText(stmt, i)) |text| {
                try writeField(writer, text, delimiter);
            } else {
                try writer.writeAll("NULL");
            }
        }
    }
    try writer.writeByte('\n');
}

fn csvPrintHeaderRow(
    stmt: *c.sqlite3_stmt,
    col_count: c_int,
    writer: *std.Io.Writer,
    delimiter: []const u8,
) !void {
    var i: c_int = 0;
    while (i < col_count) : (i += 1) {
        if (i > 0) try writer.writeAll(delimiter);
        if (sqlite_mod.columnName(stmt, i)) |name| {
            try writeField(writer, name, delimiter);
        }
    }
    try writer.writeByte('\n');
}

fn writeHtmlRow(
    stmt: *c.sqlite3_stmt,
    col_count: c_int,
    writer: *std.Io.Writer,
    null_value: ?[]const u8,
) !void {
    try writer.writeAll("<tr>");
    var i: c_int = 0;
    while (i < col_count) : (i += 1) {
        try writer.writeAll("<td>");
        if (c.sqlite3_column_type(stmt, i) == c.SQLITE_NULL) {
            const text = null_value orelse "";
            try xml_mod.writeXmlEscaped(writer, text);
        } else {
            if (sqlite_mod.columnText(stmt, i)) |text| {
                try xml_mod.writeXmlEscaped(writer, text);
            }
        }
        try writer.writeAll("</td>");
    }
    try writer.writeAll("</tr>\n");
}

test "OutputFormat.fromExtension maps known extensions" {
    const cases = [_]struct { []const u8, OutputFormat }{
        .{ "r.csv", .csv },
        .{ "r.tsv", .tsv },
        .{ "r.json", .json },
        .{ "r.ndjson", .ndjson },
        .{ "r.xml", .xml },
        .{ "r.md", .markdown },
        .{ "r.html", .html },
        .{ "r.sql", .sql },
    };
    for (cases) |case| {
        try std.testing.expect(OutputFormat.fromExtension(case[0]) == case[1]);
    }
}

test "OutputFormat.fromExtension returns null for unknown or missing extension" {
    try std.testing.expect(OutputFormat.fromExtension("r.txt") == null);
    try std.testing.expect(OutputFormat.fromExtension("r") == null);
    try std.testing.expect(OutputFormat.fromExtension("") == null);
}
