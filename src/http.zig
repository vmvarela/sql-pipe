//! HTTP input fetching.

const std = @import("std");
const format = @import("format.zig");
const kite = @import("kite");
const zio = @import("zio");

const InputFormat = format.InputFormat;

const max_http_header_file_size = 64 * 1024;

pub const FetchResult = struct {
    body: []u8,
    format: InputFormat,
};

pub fn fetchUrl(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    headers: []const []const u8,
    max_body_size: usize,
    status_code: *?u16,
) error{ HttpHeaderFileFailed, InvalidUrl, InvalidHttpHeader, UrlFetchFailed }!FetchResult {
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    if ((!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) or uri.host == null)
        return error.InvalidUrl;

    var header_arena = std.heap.ArenaAllocator.init(allocator);
    defer header_arena.deinit();
    var request_headers: std.ArrayList(std.http.Header) = .empty;
    defer request_headers.deinit(allocator);
    for (headers) |header| {
        if (std.mem.startsWith(u8, header, "@")) {
            const path = header[1..];
            if (path.len == 0 or std.mem.eql(u8, path, "-")) return error.InvalidHttpHeader;
            const contents = readHttpHeaderFile(header_arena.allocator(), io, path) catch |err| switch (err) {
                error.HttpHeaderFileFailed => return error.HttpHeaderFileFailed,
                error.OutOfMemory => return error.UrlFetchFailed,
            };
            appendHttpHeaderFile(allocator, &request_headers, contents) catch |err| switch (err) {
                error.HttpHeaderFileFailed => return error.HttpHeaderFileFailed,
                error.InvalidHttpHeader => return error.InvalidHttpHeader,
                error.OutOfMemory => return error.UrlFetchFailed,
            };
        } else {
            appendRequestHeader(allocator, &request_headers, header) catch |err| switch (err) {
                error.InvalidHttpHeader => return error.InvalidHttpHeader,
                error.OutOfMemory => return error.UrlFetchFailed,
            };
        }
    }

    const remaining_redirects: usize = if (request_headers.items.len == 0) 5 else 0;
    return fetchWithKite(allocator, url, request_headers.items, max_body_size, status_code, remaining_redirects);
}

fn readHttpHeaderFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) error{ HttpHeaderFileFailed, OutOfMemory }![]u8 {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return error.HttpHeaderFileFailed;
    defer file.close(io);

    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    return reader.interface.allocRemaining(allocator, .limited(max_http_header_file_size)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.HttpHeaderFileFailed,
    };
}

fn appendHttpHeaderFile(
    allocator: std.mem.Allocator,
    request_headers: *std.ArrayList(std.http.Header),
    contents: []const u8,
) error{ HttpHeaderFileFailed, InvalidHttpHeader, OutOfMemory }!void {
    if (contents.len > max_http_header_file_size) return error.HttpHeaderFileFailed;

    var count: usize = 0;
    var start: usize = 0;
    while (start < contents.len) {
        const newline = std.mem.indexOfScalar(u8, contents[start..], '\n');
        const end = if (newline) |offset| start + offset else contents.len;
        var line = contents[start..end];
        if (newline != null and std.mem.endsWith(u8, line, "\r")) line = line[0 .. line.len - 1];
        if (std.mem.indexOfScalar(u8, line, '\r') != null or std.mem.indexOfScalar(u8, line, 0) != null)
            return error.InvalidHttpHeader;

        var whitespace_only = true;
        for (line) |byte| {
            if (!std.ascii.isWhitespace(byte)) {
                whitespace_only = false;
                break;
            }
        }
        if (!whitespace_only) {
            try appendRequestHeader(allocator, request_headers, line);
            count += 1;
        }

        if (newline) |offset| {
            start += offset + 1;
        } else break;
    }
    if (count == 0) return error.InvalidHttpHeader;
}

fn appendRequestHeader(
    allocator: std.mem.Allocator,
    request_headers: *std.ArrayList(std.http.Header),
    header: []const u8,
) error{ InvalidHttpHeader, OutOfMemory }!void {
    const colon = std.mem.indexOfScalar(u8, header, ':') orelse return error.InvalidHttpHeader;
    const name = std.mem.trim(u8, header[0..colon], " \t");
    const value = std.mem.trim(u8, header[colon + 1 ..], " \t");
    if (!isSafeHeaderName(name) or hasNewline(value)) return error.InvalidHttpHeader;
    try request_headers.append(allocator, .{ .name = name, .value = value });
}


/// Whole-request deadline for a single HTTP source, including redirects.
/// Matches the 30s default asked for in #193; a `--timeout` flag is left
/// for that issue so this change stays a transport swap.
const total_timeout_seconds = 30;

const proxy_env_vars = [_][:0]const u8{
    "http_proxy",  "HTTP_PROXY",
    "https_proxy", "HTTPS_PROXY",
    "all_proxy",   "ALL_PROXY",
    "no_proxy",    "NO_PROXY",
};

fn fetchWithKite(
    allocator: std.mem.Allocator,
    url: []const u8,
    headers: []const std.http.Header,
    max_body_size: usize,
    status_code: *?u16,
    remaining_redirects: usize,
) error{ InvalidUrl, InvalidHttpHeader, UrlFetchFailed }!FetchResult {
    const rt = zio.Runtime.init(allocator, .{}) catch return error.UrlFetchFailed;
    defer rt.deinit();

    var client = kite.Client.init(allocator, rt.io(), .{
        // GitHub's API rejects requests without a User-Agent (HTTP 403).
        .user_agent = "sql-pipe/" ++ @import("build_options").version,
        .default_timeout = .fromSeconds(total_timeout_seconds),
    });
    defer client.deinit();

    // Honor the conventional proxy environment variables (#303). Only the
    // proxy variables are copied into the map kite reads; values are never
    // logged. An invalid proxy value fails the fetch instead of silently
    // connecting directly.
    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    for (proxy_env_vars) |name| {
        if (std.c.getenv(name)) |value| {
            env_map.put(name, std.mem.span(value)) catch return error.UrlFetchFailed;
        }
    }
    client.initDefaultProxies(&env_map) catch return error.UrlFetchFailed;

    // Redirects are only followed without custom headers (see fetchUrl), so
    // credentials from --http-header / header files are never forwarded to a
    // redirect target. kite additionally strips Authorization/Cookie on
    // cross-origin hops, but the stricter existing rule is preserved here.
    var response = client.fetch(.{
        .url = url,
        .headers = headers,
        .max_redirects = @intCast(remaining_redirects),
        .max_body_bytes = .{ .limited = max_body_size },
        .close_connection = true,
    }) catch return error.UrlFetchFailed;

    const status = kite.statusCode(response.status);
    if (status < 200 or status >= 300) {
        status_code.* = status;
        response.deinit();
        return error.UrlFetchFailed;
    }

    const detected_format = detectFormatFromContentType(response.headers.get("content-type")) orelse
        detectFormatFromUrl(url) orelse .csv;

    const body = response.body;
    response.body = &.{};
    response.deinit();
    return .{ .body = body, .format = detected_format };
}

fn isSafeHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| switch (byte) {
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~', '0'...'9', 'A'...'Z', 'a'...'z' => {},
        else => return false,
    };
    return true;
}

fn hasNewline(value: []const u8) bool {
    return std.mem.indexOfScalar(u8, value, '\r') != null or std.mem.indexOfScalar(u8, value, '\n') != null;
}

fn detectFormatFromContentType(content_type: ?[]const u8) ?InputFormat {
    const content = content_type orelse return null;
    const mime = std.mem.trim(u8, content[0 .. std.mem.indexOfScalar(u8, content, ';') orelse content.len], " \t");
    const mappings = [_]struct { []const u8, InputFormat }{
        .{ "text/csv", .csv },                  .{ "application/csv", .csv },      .{ "text/comma-separated-values", .csv },
        .{ "text/tab-separated-values", .tsv }, .{ "text/tsv", .tsv },             .{ "application/json", .json },
        .{ "application/x-ndjson", .ndjson },   .{ "application/jsonl", .ndjson }, .{ "application/xml", .xml },
        .{ "text/xml", .xml },                  .{ "application/rss+xml", .xml },  .{ "application/atom+xml", .xml },
        .{ "application/yaml", .yaml },         .{ "application/x-yaml", .yaml },  .{ "text/yaml", .yaml },
    };
    for (mappings) |mapping| if (std.ascii.eqlIgnoreCase(mime, mapping[0])) return mapping[1];
    return null;
}

fn detectFormatFromUrl(url: []const u8) ?InputFormat {
    const end = std.mem.indexOfAny(u8, url, "?#") orelse url.len;
    return InputFormat.fromExtension(url[0..end]);
}

test "HTTP header files preserve order and accept LF, CRLF, empty values, and no final newline" {
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(std.testing.allocator);
    try appendHttpHeaderFile(std.testing.allocator, &headers, "X-Token: a:b\r\n \t\r\nX-Token:\nLast: final");

    try std.testing.expectEqual(3, headers.items.len);
    try std.testing.expectEqualStrings("X-Token", headers.items[0].name);
    try std.testing.expectEqualStrings("a:b", headers.items[0].value);
    try std.testing.expectEqualStrings("X-Token", headers.items[1].name);
    try std.testing.expectEqualStrings("", headers.items[1].value);
    try std.testing.expectEqualStrings("Last", headers.items[2].name);
    try std.testing.expectEqualStrings("final", headers.items[2].value);
}

test "HTTP header files reject blank-only, malformed, nested, CR, and NUL lines" {
    for ([_][]const u8{
        "\n \t\r\n",
        "not a header\n",
        "@nested.txt\n",
        "X: before\rafter\n",
        "X: before\x00after\n",
        "X: trailing-cr\r",
    }) |contents| {
        var headers: std.ArrayList(std.http.Header) = .empty;
        defer headers.deinit(std.testing.allocator);
        try std.testing.expectError(error.InvalidHttpHeader, appendHttpHeaderFile(std.testing.allocator, &headers, contents));
        headers.clearRetainingCapacity();
    }
}

test "HTTP header files enforce the per-file 64 KiB limit" {
    const exact = try std.testing.allocator.alloc(u8, max_http_header_file_size);
    defer std.testing.allocator.free(exact);
    @memcpy(exact[0..3], "X: ");
    @memset(exact[3..], 'a');

    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(std.testing.allocator);
    try appendHttpHeaderFile(std.testing.allocator, &headers, exact);
    try std.testing.expectEqual(1, headers.items.len);

    const too_long = try std.testing.allocator.alloc(u8, max_http_header_file_size + 1);
    defer std.testing.allocator.free(too_long);
    @memcpy(too_long[0..max_http_header_file_size], exact);
    too_long[max_http_header_file_size] = 'a';
    try std.testing.expectError(
        error.HttpHeaderFileFailed,
        appendHttpHeaderFile(std.testing.allocator, &headers, too_long),
    );
}

