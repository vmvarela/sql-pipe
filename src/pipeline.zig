const std = @import("std");
const c = @import("c");
const json = @import("json.zig");
const xml = @import("xml.zig");
const format = @import("format.zig");
const args_mod = @import("args.zig");
const sqlite_mod = @import("sqlite.zig");
const loader = @import("loader.zig");
const yaml_mod = @import("yaml.zig");
const http_mod = @import("http.zig");
const parquet_mod = @import("parquet.zig");
const ParsedArgs = args_mod.ParsedArgs;
const loadCsvInput = loader.loadCsvInput;
const fatal = sqlite_mod.fatal;

const InputFormat = format.InputFormat;

const GzipReader = struct {
    reader: std.Io.Reader,
    decompress: std.compress.flate.Decompress,
    stderr: *std.Io.Writer,

    fn stream(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *GzipReader = @fieldParentPtr("reader", reader);
        return self.decompress.reader.stream(writer, limit) catch |err| {
            if (err == error.ReadFailed) {
                if (self.decompress.err) |detail|
                    fatal("gzip decompression failed: {s}", self.stderr, .csv_error, .{@errorName(detail)});
            }
            return err;
        };
    }
};

fn loadFile(allocator: std.mem.Allocator, io: std.Io, db: *c.sqlite3, parsed: ParsedArgs, file: std.Io.File, input: ?args_mod.FileInput, stderr: *std.Io.Writer) usize {
    var buf: [4096]u8 = undefined;
    var source = file.reader(io, &buf);
    const compressed = if (input) |f| InputFormat.isGzipExtension(f.path) else isGzip(&source.interface);
    const name = if (input) |f| f.table_name else if (parsed.urls.len + parsed.files.len > 0) "stdin" else "t";
    const kind = if (input) |f| f.format else parsed.input_format;
    var options = parsed;
    if (input) |f| options.json_path = f.json_path orelse parsed.json_path;
    if (!compressed) return loadInput(allocator, io, db, name, kind, &source.interface, options, stderr);

    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var buffer: [4096]u8 = undefined;
    var gzip: GzipReader = .{
        .reader = .{ .vtable = &.{ .stream = GzipReader.stream }, .buffer = &buffer, .seek = 0, .end = 0 },
        .decompress = .init(&source.interface, .gzip, &window),
        .stderr = stderr,
    };
    return loadInput(allocator, io, db, name, kind, &gzip.reader, options, stderr);
}

fn isGzip(reader: *std.Io.Reader) bool {
    const magic = reader.peek(2) catch return false;
    return std.mem.eql(u8, magic, "\x1f\x8b");
}

fn loadInput(
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *c.sqlite3,
    table_name: []const u8,
    input_format: InputFormat,
    reader: *std.Io.Reader,
    parsed: ParsedArgs,
    stderr_writer: *std.Io.Writer,
) usize {
    return switch (input_format) {
        .csv => loadCsvInput(allocator, io, db, table_name, reader, parsed, stderr_writer),
        .tsv => blk: {
            var tsv_parsed = parsed;
            tsv_parsed.delimiter = "\t";
            break :blk loadCsvInput(allocator, io, db, table_name, reader, tsv_parsed, stderr_writer);
        },
        .json => json.loadJsonInput(allocator, reader, db, table_name, parsed.max_rows, parsed.json_path, stderr_writer),
        .ndjson => json.loadNdjsonInput(allocator, reader, db, table_name, parsed.max_rows, stderr_writer),
        .xml => xml.loadXmlInput(allocator, reader, db, table_name, parsed.xml_root_input, parsed.xml_row_input, parsed.max_rows, stderr_writer),
        .yaml => yaml_mod.loadYamlInput(allocator, reader, db, table_name, parsed.max_rows, stderr_writer),
        .parquet => parquet_mod.loadParquetInput(allocator, io, db, table_name, reader, parsed.max_rows, stderr_writer),
    };
}

pub fn loadPipelineInputs(
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *c.sqlite3,
    parsed: ParsedArgs,
    stderr_writer: *std.Io.Writer,
) usize {
    var total_rows: usize = 0;
    var needs_json = parsed.json_path != null and !parsed.hasLocalJson(parsed.has_stdin);

    for (parsed.urls, 0..) |url_input, i| {
        var http_status: ?u16 = null;
        const fetch_result = http_mod.fetchUrl(allocator, io, url_input.url, url_input.headers, parsed.max_body_size, &http_status) catch |err| switch (err) {
            error.HttpHeaderFileFailed => fatal("HTTP header file is unreadable or exceeds 64 KiB", stderr_writer, .usage, .{}),
            error.InvalidUrl => fatal("invalid URL: {s}", stderr_writer, .usage, .{url_input.url}),
            error.InvalidHttpHeader => fatal("invalid --http-header value", stderr_writer, .usage, .{}),
            error.UrlFetchFailed => if (http_status) |status|
                fatal("failed to fetch URL: {s} (HTTP {d})", stderr_writer, .usage, .{ url_input.url, status })
            else
                fatal("failed to fetch URL: {s}", stderr_writer, .usage, .{url_input.url}),
            error.UrlFetchTimeout => fatal("failed to fetch URL: {s} (timed out)", stderr_writer, .usage, .{url_input.url}),
            error.UrlFetchProxyFailed => fatal("failed to fetch URL: {s} (proxy error; check proxy environment variables)", stderr_writer, .usage, .{url_input.url}),
            error.UrlFetchTlsFailed => fatal("failed to fetch URL: {s} (TLS verification failed)", stderr_writer, .usage, .{url_input.url}),
            error.UrlFetchRedirectBlocked => fatal("failed to fetch URL: {s} (redirect blocked by policy)", stderr_writer, .usage, .{url_input.url}),
        };
        defer allocator.free(fetch_result.body);

        var body_reader = std.Io.Reader.fixed(fetch_result.body);

        const input_format = url_input.format orelse fetch_result.format;
        if (url_input.json_path != null and input_format != .json)
            fatal("--json-path requires JSON input for '{s}', detected {s}", stderr_writer, .usage, .{ url_input.table_name, @tagName(input_format) });
        if (input_format == .json) needs_json = false;
        if (needs_json and i + 1 == parsed.urls.len)
            fatal("--json-path requires at least one JSON input", stderr_writer, .usage, .{});

        var options = parsed;
        options.json_path = url_input.json_path orelse parsed.json_path;
        total_rows += loadInput(allocator, io, db, url_input.table_name, input_format, &body_reader, options, stderr_writer);
    }

    for (parsed.files) |input| {
        const file = std.Io.Dir.cwd().openFile(io, input.path, .{}) catch |err|
            fatal("cannot open file '{s}': {s}", stderr_writer, .csv_error, .{ input.path, @errorName(err) });
        defer file.close(io);
        const rows = loadFile(allocator, io, db, parsed, file, input, stderr_writer);
        if (rows == 0) fatal("empty input file: '{s}'", stderr_writer, .csv_error, .{input.path});
        total_rows += rows;
    }
    if (parsed.has_stdin)
        total_rows += loadFile(allocator, io, db, parsed, std.Io.File.stdin(), null, stderr_writer);

    if (total_rows == 0 and (parsed.has_stdin or parsed.files.len > 0 or parsed.urls.len > 0)) {
        stderr_writer.print("warning: no rows loaded — tables not created; query may fail\n", .{}) catch |err|
            std.log.err("failed to write no-rows warning: {}", .{err});
    }

    return total_rows;
}

pub fn mainTableName(parsed: ParsedArgs) []const u8 {
    if (parsed.urls.len > 0) return parsed.urls[0].table_name;
    if (parsed.files.len > 0) return parsed.files[0].table_name;
    return "t";
}
