//! HTTP input fetching.

const std = @import("std");
const format = @import("format.zig");
const tls_client = @import("tls_client.zig");

const InputFormat = format.InputFormat;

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
) error{ InvalidUrl, InvalidHttpHeader, UrlFetchFailed }!FetchResult {
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    if ((!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) or uri.host == null)
        return error.InvalidUrl;

    var request_headers: std.ArrayList(std.http.Header) = .empty;
    defer request_headers.deinit(allocator);
    for (headers) |header| {
        const colon = std.mem.indexOfScalar(u8, header, ':') orelse return error.InvalidHttpHeader;
        const name = std.mem.trim(u8, header[0..colon], " \t");
        const value = std.mem.trim(u8, header[colon + 1 ..], " \t");
        if (!isSafeHeaderName(name) or hasNewline(value)) return error.InvalidHttpHeader;
        request_headers.append(allocator, .{ .name = name, .value = value }) catch return error.UrlFetchFailed;
    }

    // std.http.Client cannot negotiate ECDHE-ECDSA suites (Zig 0.17 std.crypto.tls),
    // so https uses the vendored patched TLS client in tls_client.zig.
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https"))
        return fetchHttps(allocator, io, url, request_headers.items, max_body_size, status_code);

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var redirect_buffer: [8 * 1024]u8 = undefined;
    // Pinned Zig does not emit privileged_headers; surface redirects unhandled so custom headers cannot cross origins.
    var request = client.request(.GET, uri, .{
        .redirect_behavior = if (request_headers.items.len == 0) .init(5) else .unhandled,
        .extra_headers = request_headers.items,
        .keep_alive = false,
    }) catch return error.UrlFetchFailed;
    defer request.deinit();

    request.sendBodiless() catch return error.UrlFetchFailed;
    var response = request.receiveHead(&redirect_buffer) catch return error.UrlFetchFailed;
    if (response.head.status.class() != .success) {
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
) error{ InvalidUrl, InvalidHttpHeader, UrlFetchFailed }!FetchResult {
    var current = allocator.dupe(u8, url) catch return error.UrlFetchFailed;
    defer allocator.free(current);

    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(allocator);
    var bundle_lock: std.Io.RwLock = .init;

    const max_redirects: usize = if (headers.len == 0) 5 else 0;
    var hop: usize = 0;
    while (true) : (hop += 1) {
        const uri = std.Uri.parse(current) catch return error.InvalidUrl;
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
        if (status_class == .redirect and hop < max_redirects) {
            const location = head.location orelse {
                status_code.* = head.status;
                return error.UrlFetchFailed;
            };
            const next = resolveLocation(allocator, current, uri, host_bytes, location) orelse return error.UrlFetchFailed;
            allocator.free(current);
            current = next;
            continue;
        }
        if (status_class != .success) {
            status_code.* = head.status;
            return error.UrlFetchFailed;
        }

        const detected_format = detectFormatFromContentType(head.content_type) orelse
            detectFormatFromUrl(current) orelse .csv;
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
}

fn resolveLocation(allocator: std.mem.Allocator, current: []const u8, uri: std.Uri, host_bytes: []const u8, location: []const u8) ?[]u8 {
    _ = current;
    if (std.ascii.eqlIgnoreCase(location[0..@min(location.len, 7)], "http://") or
        (location.len >= 8 and std.ascii.eqlIgnoreCase(location[0..8], "https://")))
        return allocator.dupe(u8, location) catch return null;
    if (location.len > 0 and location[0] == '/') {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        const w = &aw.writer;
        w.print("{s}://{s}", .{ uri.scheme, host_bytes }) catch return null;
        if (uri.port) |p| w.print(":{d}", .{p}) catch return null;
        w.writeAll(location) catch return null;
        return aw.toOwnedSlice() catch return null;
    }
    return null;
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
