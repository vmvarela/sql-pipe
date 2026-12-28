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

const max_pages: usize = 100;
const pagination_timeout_ns: u64 = 30 * std.time.ns_per_s;

/// Load one `pagination: link` source: follow same-origin `rel="next"`
/// links, appending every JSON page to one table. Pages share one 30s
/// deadline, one cumulative --max-body-size budget and the cumulative
/// --max-rows limit; any failure rolls the whole source back and exits.
fn loadPaginatedSource(
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *c.sqlite3,
    parsed: ParsedArgs,
    url_input: args_mod.UrlInput,
    stderr_writer: *std.Io.Writer,
) usize {
    var appender = json.JsonAppender.init(allocator, db, url_input.table_name, parsed.max_rows, url_input.json_path orelse parsed.json_path, stderr_writer);
    const pageFatal = struct {
        fn call(app: *json.JsonAppender, comptime fmt: []const u8, writer: *std.Io.Writer, code: sqlite_mod.ExitCode, args: anytype) noreturn {
            app.rollback();
            fatal(fmt, writer, code, args);
        }
        fn fetch(app: *json.JsonAppender, err: anyerror, original_url: []const u8, table: []const u8, status: ?u16, writer: *std.Io.Writer) noreturn {
            switch (err) {
                error.HttpHeaderFileFailed => call(app, "HTTP header file is unreadable or exceeds 64 KiB", writer, .usage, .{}),
                error.InvalidUrl => call(app, "invalid URL: {s}", writer, .usage, .{original_url}),
                error.InvalidHttpHeader => call(app, "invalid --http-header value", writer, .usage, .{}),
                error.InvalidLink => call(app, "malformed Link header in paginated response for '{s}'", writer, .usage, .{table}),
                error.UrlFetchTimeout => call(app, "failed to fetch URL: {s} (timed out)", writer, .usage, .{original_url}),
                error.UrlFetchProxyFailed => call(app, "failed to fetch URL: {s} (proxy error; check proxy environment variables)", writer, .usage, .{original_url}),
                error.UrlFetchTlsFailed => call(app, "failed to fetch URL: {s} (TLS verification failed)", writer, .usage, .{original_url}),
                error.UrlFetchRedirectBlocked => call(app, "failed to fetch URL: {s} (redirect blocked by policy)", writer, .usage, .{original_url}),
                else => if (status) |code|
                    call(app, "failed to fetch URL: {s} (HTTP {d})", writer, .usage, .{ original_url, code })
                else
                    call(app, "failed to fetch URL: {s}", writer, .usage, .{original_url}),
            }
        }
    };

    // Expand @header files once: re-reading per page would exhaust one-shot
    // sources such as an inherited /dev/fd/3 pipe after the first page.
    const expanded_headers = http_mod.expandHeaderFiles(allocator, io, url_input.headers) catch |err|
        pageFatal.fetch(&appender, err, url_input.url, url_input.table_name, null, stderr_writer);
    defer {
        for (expanded_headers) |owned| allocator.free(owned);
        allocator.free(expanded_headers);
    }

    const deadline_start = std.Io.Timestamp.now(io, .awake);
    var remaining_body: usize = parsed.max_body_size;
    var current: []u8 = allocator.dupe(u8, url_input.url) catch pageFatal.call(&appender, "out of memory", stderr_writer, .usage, .{});
    defer allocator.free(current);
    var visited: std.ArrayList([]u8) = .empty;
    defer {
        for (visited.items) |seen_url| allocator.free(seen_url);
        visited.deinit(allocator);
    }

    var pages: usize = 0;
    while (true) : (pages += 1) {
        if (pages >= max_pages)
            pageFatal.call(&appender, "paginated source '{s}' exceeds maximum of {d} pages", stderr_writer, .usage, .{ url_input.table_name, max_pages });
        for (visited.items) |seen_url| {
            if (std.mem.eql(u8, seen_url, current))
                pageFatal.call(&appender, "pagination loop detected for source '{s}'", stderr_writer, .usage, .{url_input.table_name});
        }
        visited.append(allocator, allocator.dupe(u8, current) catch pageFatal.call(&appender, "out of memory", stderr_writer, .usage, .{})) catch
            pageFatal.call(&appender, "out of memory", stderr_writer, .usage, .{});

        const elapsed_ns = std.Io.Timestamp.now(io, .awake).nanoseconds - deadline_start.nanoseconds;
        if (elapsed_ns >= pagination_timeout_ns)
            pageFatal.call(&appender, "failed to fetch URL: {s} (timed out)", stderr_writer, .usage, .{url_input.url});
        const timeout_ns: u64 = @intCast(pagination_timeout_ns - @as(u64, @intCast(elapsed_ns)));
        if (remaining_body == 0)
            pageFatal.call(&appender, "paginated source '{s}' exceeds --max-body-size limit ({d} bytes)", stderr_writer, .usage, .{ url_input.table_name, parsed.max_body_size });

        var http_status: ?u16 = null;
        const fetch_result = http_mod.fetchUrlTimed(allocator, io, current, expanded_headers, remaining_body, timeout_ns, true, &http_status) catch |err|
            pageFatal.fetch(&appender, err, url_input.url, url_input.table_name, http_status, stderr_writer);
        remaining_body -= fetch_result.body.len;

        // A response URL that differs textually from the requested URL
        // (redirects are disabled here, so this is client normalization)
        // must not revisit an earlier page under a different spelling.
        if (!std.mem.eql(u8, fetch_result.final_url, current)) {
            for (visited.items) |seen_url| {
                if (std.mem.eql(u8, seen_url, fetch_result.final_url)) {
                    allocator.free(fetch_result.body);
                    if (fetch_result.next_link) |owned| allocator.free(owned);
                    allocator.free(fetch_result.final_url);
                    pageFatal.call(&appender, "pagination loop detected for source '{s}'", stderr_writer, .usage, .{url_input.table_name});
                }
            }
            visited.append(allocator, allocator.dupe(u8, fetch_result.final_url) catch pageFatal.call(&appender, "out of memory", stderr_writer, .usage, .{})) catch
                pageFatal.call(&appender, "out of memory", stderr_writer, .usage, .{});
        }

        const input_format = url_input.format orelse fetch_result.format;
        if (input_format != .json) {
            allocator.free(fetch_result.body);
            if (fetch_result.next_link) |owned| allocator.free(owned);
            allocator.free(fetch_result.final_url);
            pageFatal.call(&appender, "pagination requires JSON input for '{s}', detected {s}", stderr_writer, .usage, .{ url_input.table_name, @tagName(input_format) });
        }
        _ = appender.appendPage(fetch_result.body) catch |err| {
            allocator.free(fetch_result.body);
            if (fetch_result.next_link) |owned| allocator.free(owned);
            allocator.free(fetch_result.final_url);
            appender.rollback();
            sqlite_mod.exitWithError(switch (err) {
                error.RowLimitExceeded => .usage,
                error.SqlFailed => .sql_error,
                else => .csv_error,
            });
        };
        allocator.free(fetch_result.body);

        const next_raw = fetch_result.next_link orelse {
            allocator.free(fetch_result.final_url);
            break;
        };
        const resolved = http_mod.resolveNextLink(allocator, fetch_result.final_url, next_raw) catch |err| {
            allocator.free(next_raw);
            allocator.free(fetch_result.final_url);
            if (err == error.OutOfMemory)
                pageFatal.call(&appender, "out of memory", stderr_writer, .usage, .{});
            pageFatal.call(&appender, "malformed Link header in paginated response for '{s}'", stderr_writer, .usage, .{url_input.table_name});
        };
        const same_origin = http_mod.sameOrigin(fetch_result.final_url, resolved);
        allocator.free(next_raw);
        allocator.free(fetch_result.final_url);
        if (!same_origin) {
            allocator.free(resolved);
            pageFatal.call(&appender, "pagination next link crosses origin for source '{s}'", stderr_writer, .usage, .{url_input.table_name});
        }
        allocator.free(current);
        current = resolved;
    }

    appender.commit() catch |err| {
        appender.rollback();
        sqlite_mod.exitWithError(switch (err) {
            error.RowLimitExceeded => .usage,
            error.SqlFailed => .sql_error,
            else => .csv_error,
        });
    };
    return appender.inserted;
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
        if (url_input.pagination) {
            needs_json = false;
            total_rows += loadPaginatedSource(allocator, io, db, parsed, url_input, stderr_writer);
            continue;
        }
        var http_status: ?u16 = null;
        const fetch_result = http_mod.fetchUrl(allocator, io, url_input.url, url_input.headers, parsed.max_body_size, &http_status) catch |err| switch (err) {
            error.HttpHeaderFileFailed => fatal("HTTP header file is unreadable or exceeds 64 KiB", stderr_writer, .usage, .{}),
            error.InvalidUrl => fatal("invalid URL: {s}", stderr_writer, .usage, .{url_input.url}),
            error.InvalidHttpHeader => fatal("invalid --http-header value", stderr_writer, .usage, .{}),
            error.InvalidLink => fatal("malformed Link header in response from URL: {s}", stderr_writer, .usage, .{url_input.url}),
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
        defer if (fetch_result.next_link) |owned| allocator.free(owned);
        defer allocator.free(fetch_result.final_url);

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
