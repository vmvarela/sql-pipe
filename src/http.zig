//! HTTP input fetching.

const std = @import("std");
const format = @import("format.zig");
const tls_client = @import("tls_client.zig");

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
    return fetchWithBudget(allocator, io, url, request_headers.items, max_body_size, status_code, remaining_redirects);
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

fn fetchWithBudget(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    headers: []const std.http.Header,
    max_body_size: usize,
    status_code: *?u16,
    remaining_redirects: usize,
) error{ InvalidUrl, InvalidHttpHeader, UrlFetchFailed }!FetchResult {
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    if ((!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) or uri.host == null)
        return error.InvalidUrl;

    // std.http.Client cannot negotiate ECDHE-ECDSA suites (Zig 0.17 std.crypto.tls),
    // so https uses the vendored patched TLS client in tls_client.zig.
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https"))
        return fetchHttps(allocator, io, url, headers, max_body_size, status_code, remaining_redirects);
    return fetchHttp(allocator, io, url, headers, max_body_size, status_code, remaining_redirects);
}

fn fetchHttp(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    headers: []const std.http.Header,
    max_body_size: usize,
    status_code: *?u16,
    remaining_redirects: usize,
) error{ InvalidUrl, InvalidHttpHeader, UrlFetchFailed }!FetchResult {
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var redirect_buffer: [8 * 1024]u8 = undefined;
    // Redirects are handled manually so the hop budget is shared across schemes.
    // Pinned Zig does not emit privileged_headers; never forward redirects with custom headers.
    var request = client.request(.GET, uri, .{
        .redirect_behavior = .unhandled,
        .extra_headers = headers,
        .keep_alive = false,
    }) catch return error.UrlFetchFailed;
    defer request.deinit();

    request.sendBodiless() catch return error.UrlFetchFailed;
    var response = request.receiveHead(&redirect_buffer) catch return error.UrlFetchFailed;
    const status_class = response.head.status.class();
    if (status_class == .redirect and remaining_redirects > 0) {
        const location = response.head.location orelse {
            status_code.* = @backingInt(response.head.status);
            return error.UrlFetchFailed;
        };
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const host_bytes = (uri.host orelse return error.InvalidUrl).toRaw(&host_buf) catch return error.UrlFetchFailed;
        const next = resolveLocation(allocator, uri, host_bytes, location) orelse {
            status_code.* = @backingInt(response.head.status);
            return error.UrlFetchFailed;
        };
        defer allocator.free(next);
        return fetchWithBudget(allocator, io, next, headers, max_body_size, status_code, remaining_redirects - 1);
    }
    if (status_class != .success) {
        status_code.* = @backingInt(response.head.status);
        return error.UrlFetchFailed;
    }

    const detected_format = detectFormatFromContentType(response.head.content_type) orelse
        detectFormatFromUrl(url) orelse .csv;

    var transfer_buffer: [8 * 1024]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    var decompress_buffer: [std.compress.flate.max_window_len]u8 = undefined;
    const body_reader = response.readerDecompressing(&transfer_buffer, &decompress, &decompress_buffer);
    const body = body_reader.allocRemaining(allocator, .limited(max_body_size)) catch return error.UrlFetchFailed;

    return .{ .body = body, .format = detected_format };
}

const Head = struct {
    status: u16,
    body_start: usize,
    content_type: ?[]const u8 = null,
    content_length: ?usize = null,
    location: ?[]const u8 = null,
    content_encoding: []const u8 = "",
    chunked: bool = false,
};

fn parseHead(raw: []const u8) ?Head {
    const sep_end, const body_start = blk: {
        if (std.mem.indexOf(u8, raw, "\r\n\r\n")) |i| break :blk .{ i + 4, i + 4 };
        if (std.mem.indexOf(u8, raw, "\n\n")) |i| break :blk .{ i + 2, i + 2 };
        return null;
    };
    const head = raw[0..sep_end];
    const first_nl = std.mem.indexOfScalar(u8, head, '\n') orelse return null;
    const status_line = std.mem.trimEnd(u8, head[0..first_nl], "\r");
    const sp = std.mem.indexOfScalar(u8, status_line, ' ') orelse return null;
    const status = std.fmt.parseInt(u16, status_line[sp + 1 .. @min(status_line.len, sp + 4)], 10) catch return null;
    var result: Head = .{ .status = status, .body_start = body_start };
    var lines = std.mem.splitScalar(u8, head[first_nl + 1 ..], '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-type")) result.content_type = value;
        if (std.ascii.eqlIgnoreCase(name, "content-length")) result.content_length = std.fmt.parseInt(usize, value, 10) catch null;
        if (std.ascii.eqlIgnoreCase(name, "location")) result.location = value;
        if (std.ascii.eqlIgnoreCase(name, "content-encoding")) result.content_encoding = value;
        if (std.ascii.eqlIgnoreCase(name, "transfer-encoding") and std.mem.indexOf(u8, value, "chunked") != null) result.chunked = true;
    }
    return result;
}

fn decodeChunked(allocator: std.mem.Allocator, bytes: []const u8, max_body_size: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var idx: usize = 0;
    while (true) {
        const line_end = std.mem.indexOfScalar(u8, bytes[idx..], '\n') orelse return error.UrlFetchFailed;
        const line = std.mem.trim(u8, bytes[idx .. idx + line_end], " \t\r");
        const size_str = line[0 .. std.mem.indexOfScalar(u8, line, ';') orelse line.len];
        const size = std.fmt.parseInt(usize, size_str, 16) catch return error.UrlFetchFailed;
        idx += line_end + 1;
        if (size == 0) break;
        if (size > max_body_size or out.items.len + size > max_body_size or idx + size > bytes.len) return error.UrlFetchFailed;
        out.appendSlice(allocator, bytes[idx .. idx + size]) catch return error.UrlFetchFailed;
        idx += size;
        if (bytes.len - idx < 2 or !std.mem.eql(u8, bytes[idx .. idx + 2], "\r\n")) {
            if (idx + 1 >= bytes.len or bytes[idx] != '\n') return error.UrlFetchFailed;
            idx += 1;
        } else idx += 2;
    }
    return out.toOwnedSlice(allocator) catch return error.UrlFetchFailed;
}

fn fetchHttps(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    headers: []const std.http.Header,
    max_body_size: usize,
    status_code: *?u16,
    remaining_redirects: usize,
) error{ InvalidUrl, InvalidHttpHeader, UrlFetchFailed }!FetchResult {
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    const host_component = uri.host orelse return error.InvalidUrl;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host_bytes = host_component.toRaw(&host_buf) catch return error.UrlFetchFailed;
    const port = uri.port orelse 443;

    var hostname = std.Io.net.HostName{ .bytes = host_bytes };
    _ = &hostname;
    const stream = hostname.connect(io, port, .{ .mode = .stream }) catch return error.UrlFetchFailed;
    defer stream.close(io);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    const rw = &aw.writer;
    rw.writeAll("GET ") catch return error.UrlFetchFailed;
    if (uri.path.isEmpty()) {
        rw.writeAll("/") catch return error.UrlFetchFailed;
    } else {
        rw.writeAll(switch (uri.path) {
            .raw => |r| r,
            .percent_encoded => |p| p,
        }) catch return error.UrlFetchFailed;
    }
    if (uri.query) |query| {
        rw.writeAll("?") catch return error.UrlFetchFailed;
        rw.writeAll(switch (query) {
            .raw => |r| r,
            .percent_encoded => |p| p,
        }) catch return error.UrlFetchFailed;
    }
    rw.writeAll(" HTTP/1.1\r\nHost: ") catch return error.UrlFetchFailed;
    rw.writeAll(host_bytes) catch return error.UrlFetchFailed;
    if (uri.port) |p| rw.print(":{d}", .{p}) catch return error.UrlFetchFailed;
    rw.writeAll("\r\nAccept-Encoding: gzip, deflate\r\nConnection: close\r\n") catch return error.UrlFetchFailed;
    for (headers) |header| {
        rw.print("{s}: {s}\r\n", .{ header.name, header.value }) catch return error.UrlFetchFailed;
    }
    rw.writeAll("\r\n") catch return error.UrlFetchFailed;

    var stream_read_buf: [std.crypto.tls.max_ciphertext_record_len + 4096]u8 = undefined;
    var stream_write_buf: [std.crypto.tls.max_ciphertext_record_len + 4096]u8 = undefined;
    var stream_reader = stream.reader(io, &stream_read_buf);
    var stream_writer = stream.writer(io, &stream_write_buf);
    var tls_read_buf: [std.crypto.tls.max_ciphertext_record_len + 4096]u8 = undefined;
    var tls_write_buf: [std.crypto.tls.max_ciphertext_record_len + 4096]u8 = undefined;
    var entropy: [tls_client.Options.entropy_len]u8 = undefined;
    io.random(&entropy);
    const now = std.Io.Timestamp.now(io, .real);
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(allocator);
    var bundle_lock: std.Io.RwLock = .init;
    bundle.rescan(allocator, io, now) catch return error.UrlFetchFailed;
    var tls = tls_client.init(&stream_reader.interface, &stream_writer.interface, .{
        .host = .{ .explicit = host_bytes },
        .ca = .{ .bundle = .{ .gpa = allocator, .io = io, .lock = &bundle_lock, .bundle = &bundle } },
        .read_buffer = &tls_read_buf,
        .write_buffer = &tls_write_buf,
        .entropy = &entropy,
        .realtime_now = now,
        .allow_truncation_attacks = true,
    }) catch return error.UrlFetchFailed;

    const request_slice = aw.toOwnedSlice() catch return error.UrlFetchFailed;
    defer allocator.free(request_slice);
    tls.writer.writeAll(request_slice) catch return error.UrlFetchFailed;
    tls.writer.flush() catch return error.UrlFetchFailed;
    stream_writer.interface.flush() catch return error.UrlFetchFailed;
    const raw = tls.reader.allocRemaining(allocator, .limited(max_body_size + (16 << 20))) catch return error.UrlFetchFailed;
    defer allocator.free(raw);
    tls.end() catch {};

    const head = parseHead(raw) orelse return error.UrlFetchFailed;
    const status_class = @as(std.http.Status, @fromBackingInt(@intCast(head.status))).class();
    if (status_class == .redirect and remaining_redirects > 0) {
        const location = head.location orelse {
            status_code.* = head.status;
            return error.UrlFetchFailed;
        };
        const next = resolveLocation(allocator, uri, host_bytes, location) orelse {
            status_code.* = head.status;
            return error.UrlFetchFailed;
        };
        defer allocator.free(next);
        return fetchWithBudget(allocator, io, next, headers, max_body_size, status_code, remaining_redirects - 1);
    }
    if (status_class != .success) {
        status_code.* = head.status;
        return error.UrlFetchFailed;
    }

    const detected_format = detectFormatFromContentType(head.content_type) orelse
        detectFormatFromUrl(url) orelse .csv;
    const raw_body = raw[head.body_start..];
    const encoded = if (head.chunked)
        try decodeChunked(allocator, raw_body, max_body_size)
    else blk: {
        const body_bytes = if (head.content_length) |cl| blk2: {
            if (raw_body.len < cl) return error.UrlFetchFailed;
            break :blk2 raw_body[0..cl];
        } else raw_body;
        if (body_bytes.len > max_body_size) return error.UrlFetchFailed;
        break :blk allocator.dupe(u8, body_bytes) catch return error.UrlFetchFailed;
    };
    const body = blk: {
        if (head.content_encoding.len == 0 or std.ascii.eqlIgnoreCase(head.content_encoding, "identity")) break :blk encoded;
        const encoding: std.http.ContentEncoding = if (std.ascii.eqlIgnoreCase(head.content_encoding, "gzip"))
            .gzip
        else if (std.ascii.eqlIgnoreCase(head.content_encoding, "deflate"))
            .deflate
        else
            return error.UrlFetchFailed;
        var fixed = std.Io.Reader.fixed(encoded);
        var decompress: std.http.Decompress = undefined;
        var decompress_buffer: [std.compress.flate.max_window_len]u8 = undefined;
        const decompressed_reader = std.http.Decompress.init(&decompress, &fixed, &decompress_buffer, encoding);
        const out = decompressed_reader.allocRemaining(allocator, .limited(max_body_size)) catch return error.UrlFetchFailed;
        allocator.free(encoded);
        break :blk out;
    };
    // Plain (identity) non-chunked body was duped above; chunked body is owned too.
    return .{ .body = body, .format = detected_format };
}

fn uriPathBytes(uri: std.Uri) []const u8 {
    return switch (uri.path) {
        .raw => |r| r,
        .percent_encoded => |p| p,
    };
}

fn writeOrigin(w: *std.Io.Writer, uri: std.Uri, host_bytes: []const u8) !void {
    try w.print("{s}://{s}", .{ uri.scheme, host_bytes });
    if (uri.port) |port| try w.print(":{d}", .{port});
}

fn removeDotSegments(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    const trailing_slash = path.len > 0 and (path[path.len - 1] == '/' or
        std.mem.endsWith(u8, path, "/.") or std.mem.endsWith(u8, path, "/.."));
    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(allocator);
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) {
            if (segments.items.len > 0) _ = segments.pop();
            continue;
        }
        segments.append(allocator, segment) catch return null;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (segments.items) |segment| {
        out.append(allocator, '/') catch return null;
        out.appendSlice(allocator, segment) catch return null;
    }
    if (out.items.len == 0 or trailing_slash) out.append(allocator, '/') catch return null;
    return out.toOwnedSlice(allocator) catch return null;
}

fn resolveLocation(allocator: std.mem.Allocator, uri: std.Uri, host_bytes: []const u8, location: []const u8) ?[]u8 {
    if (location.len == 0 or location[0] == '#') return null;
    if (std.ascii.startsWithIgnoreCase(location, "http://") or std.ascii.startsWithIgnoreCase(location, "https://"))
        return allocator.dupe(u8, location) catch return null;

    var aw: std.Io.Writer.Allocating = .init(allocator);
    const w = &aw.writer;

    if (location.len >= 2 and location[0] == '/' and location[1] == '/') {
        w.print("{s}:{s}", .{ uri.scheme, location }) catch return null;
        return aw.toOwnedSlice() catch return null;
    }
    writeOrigin(w, uri, host_bytes) catch return null;

    if (location[0] == '/') {
        const query_idx = std.mem.indexOfScalar(u8, location, '?');
        const path_part = if (query_idx) |i| location[0..i] else location;
        const suffix = if (query_idx) |i| location[i..] else "";
        const normalized = removeDotSegments(allocator, path_part) orelse return null;
        defer allocator.free(normalized);
        w.writeAll(normalized) catch return null;
        w.writeAll(suffix) catch return null;
        return aw.toOwnedSlice() catch return null;
    }
    if (location[0] == '?') {
        const current_path = uriPathBytes(uri);
        w.writeAll(if (current_path.len == 0) "/" else current_path) catch return null;
        w.writeAll(location) catch return null;
        return aw.toOwnedSlice() catch return null;
    }

    const query_idx = std.mem.indexOfScalar(u8, location, '?');
    const rel_path = if (query_idx) |i| location[0..i] else location;
    const suffix = if (query_idx) |i| location[i..] else "";
    const current_path = uriPathBytes(uri);
    const base_path = if (current_path.len == 0) "/" else current_path;
    const last_slash = std.mem.lastIndexOfScalar(u8, base_path, '/') orelse 0;
    var merged: std.ArrayList(u8) = .empty;
    defer merged.deinit(allocator);
    merged.appendSlice(allocator, base_path[0 .. last_slash + 1]) catch return null;
    merged.appendSlice(allocator, rel_path) catch return null;
    const normalized = removeDotSegments(allocator, merged.items) orelse return null;
    defer allocator.free(normalized);
    w.writeAll(normalized) catch return null;
    w.writeAll(suffix) catch return null;
    return aw.toOwnedSlice() catch return null;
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

fn expectResolved(current: []const u8, location: []const u8, expected: []const u8) !void {
    const uri = try std.Uri.parse(current);
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host_bytes = try uri.host.?.toRaw(&host_buf);
    const resolved = resolveLocation(std.testing.allocator, uri, host_bytes, location);
    defer if (resolved) |value| std.testing.allocator.free(value);
    try std.testing.expect(resolved != null);
    try std.testing.expectEqualStrings(expected, resolved.?);
}

test "parseHead parses CRLF headers and body offset" {
    const raw = "HTTP/1.1 200 OK\r\nContent-Type: text/csv; charset=utf-8\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\nLocation: /next\r\n\r\nhello";
    const head = parseHead(raw) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), head.status);
    try std.testing.expectEqualStrings("text/csv; charset=utf-8", head.content_type.?);
    try std.testing.expectEqual(@as(usize, 5), head.content_length.?);
    try std.testing.expect(head.chunked);
    try std.testing.expectEqualStrings("/next", head.location.?);
    try std.testing.expectEqualStrings("hello", raw[head.body_start..]);
}

test "parseHead parses LF-only head" {
    const raw = "HTTP/1.1 404 Not Found\nContent-Type: application/json\n\n{}";
    const head = parseHead(raw) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 404), head.status);
    try std.testing.expectEqualStrings("application/json", head.content_type.?);
    try std.testing.expectEqualStrings("{}", raw[head.body_start..]);
}

test "parseHead rejects missing separator" {
    try std.testing.expect(parseHead("HTTP/1.1 200 OK\r\nContent-Length: 0") == null);
}

test "decodeChunked decodes multiple chunks" {
    const body = try decodeChunked(std.testing.allocator, "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n", 100);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings("hello world", body);
}

test "decodeChunked ignores chunk extensions" {
    const body = try decodeChunked(std.testing.allocator, "a;ext=1\r\n0123456789\r\n0\r\n\r\n", 100);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings("0123456789", body);
}

test "decodeChunked rejects invalid size" {
    try std.testing.expectError(error.UrlFetchFailed, decodeChunked(std.testing.allocator, "zz\r\nabc\r\n0\r\n\r\n", 100));
}

test "decodeChunked rejects truncated body" {
    try std.testing.expectError(error.UrlFetchFailed, decodeChunked(std.testing.allocator, "5\r\nhel", 100));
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

test "resolveLocation handles absolute URLs" {
    try expectResolved("https://example.com/a/b", "https://other.example/x", "https://other.example/x");
    try expectResolved("https://example.com/a/b", "http://other.example/x", "http://other.example/x");
}

test "resolveLocation handles root-relative paths with and without port" {
    try expectResolved("https://example.com:8443/a/b", "/c?x=1", "https://example.com:8443/c?x=1");
    try expectResolved("https://example.com/a/b", "/c", "https://example.com/c");
}

test "resolveLocation handles scheme-relative paths" {
    try expectResolved("https://example.com/a/b", "//cdn.example/x", "https://cdn.example/x");
}

test "resolveLocation handles relative paths and dot segments" {
    try expectResolved("https://example.com/a/b", "foo", "https://example.com/a/foo");
    try expectResolved("https://example.com/a/b", "./x", "https://example.com/a/x");
    try expectResolved("https://example.com/a/b/c", "../x", "https://example.com/a/x");
    try expectResolved("https://example.com/a", "../x", "https://example.com/x");
}

test "resolveLocation handles query-only locations" {
    try expectResolved("https://example.com/a/b?old=1", "?q=2", "https://example.com/a/b?q=2");
}

test "resolveLocation rejects empty and fragment-only locations" {
    const uri = try std.Uri.parse("https://example.com/a/b");
    try std.testing.expect(resolveLocation(std.testing.allocator, uri, "example.com", "") == null);
    try std.testing.expect(resolveLocation(std.testing.allocator, uri, "example.com", "#frag") == null);
}
