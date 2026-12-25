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
) error{ HttpHeaderFileFailed, InvalidUrl, InvalidHttpHeader, UrlFetchFailed, UrlFetchTimeout, UrlFetchProxyFailed, UrlFetchTlsFailed, UrlFetchRedirectBlocked }!FetchResult {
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

    // A caller-supplied Accept-Encoding suppresses kite's transparent
    // decompression and would hand the parser a compressed body, so drop it
    // and let kite negotiate gzip/deflate itself.
    var kept: usize = 0;
    for (request_headers.items) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "Accept-Encoding")) continue;
        request_headers.items[kept] = header;
        kept += 1;
    }
    request_headers.shrinkRetainingCapacity(kept);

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
    // Framing headers are managed by the HTTP client; forwarding caller
    // values would risk request smuggling.
    if (std.ascii.eqlIgnoreCase(name, "Content-Length") or
        std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) return error.InvalidHttpHeader;
    try request_headers.append(allocator, .{ .name = name, .value = value });
}

/// Whole-request deadline for a single HTTP source, including redirects.
/// Matches the 30s default asked for in #193; a `--timeout` flag is left
/// for that issue so this change stays a transport swap.
const total_timeout_seconds = 30;

fn envValue(name: [:0]const u8) ?[]const u8 {
    const value = std.c.getenv(name) orelse return null;
    return std.mem.span(value);
}

/// Proxy configured for one URL scheme, following curl precedence
/// (lowercase scheme variable, uppercase, then all_proxy/ALL_PROXY).
/// Only the variable matching the URL scheme is read, so a malformed
/// https_proxy cannot break plain http fetches and vice versa.
/// An empty value disables the proxy, as in curl.
fn proxyForScheme(scheme: []const u8) ?[]const u8 {
    const names: [4][:0]const u8 = if (std.ascii.eqlIgnoreCase(scheme, "https"))
        .{ "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" }
    else
        .{ "http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY" };
    for (names) |name| {
        if (envValue(name)) |value| {
            if (value.len == 0) return null;
            return value;
        }
    }
    return null;
}

/// Only http/https proxies are in scope (#303); kite would also accept
/// SOCKS5 via the environment, which changes where DNS resolves, so
/// other schemes are rejected instead of silently enabled.
fn proxySchemeAllowed(value: []const u8) bool {
    const sep = std.mem.indexOf(u8, value, "://") orelse return true; // bare host:port
    const scheme = value[0..sep];
    return std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https");
}

fn hostOf(url: []const u8, buf: *[256]u8) ?[]const u8 {
    const uri = std.Uri.parse(url) catch return null;
    const component = uri.host orelse return null;
    const raw = component.toRaw(buf) catch return null;
    if (raw.len >= 2 and raw[0] == '[' and raw[raw.len - 1] == ']') return raw[1 .. raw.len - 1];
    return raw;
}

/// Loopback, private, link-local (incl. cloud metadata 169.254.169.254),
/// CGNAT and unspecified addresses, plus localhost names.
fn isPrivateHost(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost") or
        std.ascii.endsWithIgnoreCase(host, ".localhost")) return true;
    if (std.Io.net.IpAddress.parseIp4(host, 0)) |addr| {
        const o = addr.ip4.bytes;
        return o[0] == 0 or o[0] == 10 or o[0] == 127 or
            (o[0] == 172 and o[1] >= 16 and o[1] <= 31) or
            (o[0] == 192 and o[1] == 168) or
            (o[0] == 169 and o[1] == 254) or
            (o[0] == 100 and o[1] >= 64 and o[1] <= 127) or
            (o[0] == 192 and o[1] == 0 and o[2] == 0);
    } else |_| {}
    if (std.Io.net.IpAddress.parseIp6(host, 0)) |addr| {
        const b = addr.ip6.bytes;
        var head_all_zero = true;
        for (b[0..15]) |byte| head_all_zero = head_all_zero and byte == 0;
        const loopback = head_all_zero and b[15] == 1;
        const unspecified = head_all_zero and b[15] == 0;
        const link_local = b[0] == 0xfe and (b[1] & 0xc0) == 0x80;
        const unique_local = (b[0] & 0xfe) == 0xfc;
        // IPv4-mapped ::ffff:a.b.c.d inherits the IPv4 classification.
        var mapped = b[10] == 0xff and b[11] == 0xff;
        for (b[0..10]) |byte| mapped = mapped and byte == 0;
        if (mapped) {
            var v4_buf: [16]u8 = undefined;
            const v4 = std.fmt.bufPrint(&v4_buf, "{d}.{d}.{d}.{d}", .{ b[12], b[13], b[14], b[15] }) catch return true;
            return isPrivateHost(v4);
        }
        return loopback or unspecified or link_local or unique_local;
    } else |_| {}
    return false;
}

/// Redirect policy: never downgrade https to http, and never let a public
/// origin redirect into loopback/private/metadata space. A URL the user
/// wrote explicitly is not filtered, and redirects within private space
/// (local development) keep working.
fn checkRedirect(_: ?*anyopaque, info: kite.Client.RedirectInfo) anyerror!kite.Client.RedirectDecision {
    const from = std.Uri.parse(info.from_url) catch return error.RedirectBlocked;
    const to = std.Uri.parse(info.to_url) catch return error.RedirectBlocked;
    if (std.ascii.eqlIgnoreCase(from.scheme, "https") and
        std.ascii.eqlIgnoreCase(to.scheme, "http")) return error.RedirectBlocked;
    var from_buf: [256]u8 = undefined;
    var to_buf: [256]u8 = undefined;
    const from_host = hostOf(info.from_url, &from_buf) orelse return error.RedirectBlocked;
    const to_host = hostOf(info.to_url, &to_buf) orelse return error.RedirectBlocked;
    if (isPrivateHost(to_host) and !isPrivateHost(from_host)) return error.RedirectBlocked;
    return .follow;
}

fn fetchWithKite(
    allocator: std.mem.Allocator,
    url: []const u8,
    headers: []const std.http.Header,
    max_body_size: usize,
    status_code: *?u16,
    remaining_redirects: usize,
) error{ InvalidUrl, InvalidHttpHeader, UrlFetchFailed, UrlFetchTimeout, UrlFetchProxyFailed, UrlFetchTlsFailed, UrlFetchRedirectBlocked }!FetchResult {
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    const rt = zio.Runtime.init(allocator, .{}) catch return error.UrlFetchFailed;
    defer rt.deinit();

    var client = kite.Client.init(allocator, rt.io(), .{
        // GitHub's API rejects requests without a User-Agent (HTTP 403).
        .user_agent = "sql-pipe/" ++ @import("build_options").version,
        .default_timeout = .fromSeconds(total_timeout_seconds),
        .check_redirect = .{ .check = checkRedirect },
    });
    defer client.deinit();

    // Honor the conventional proxy environment variables (#303) for this
    // URL's scheme only. Values are never logged; an invalid value for the
    // scheme in use fails the fetch instead of silently connecting direct.
    if (proxyForScheme(uri.scheme)) |proxy| {
        if (!proxySchemeAllowed(proxy)) return error.UrlFetchProxyFailed;
        const set_result = if (std.ascii.eqlIgnoreCase(uri.scheme, "https"))
            client.setHttpsProxy(proxy)
        else
            client.setHttpProxy(proxy);
        set_result catch return error.UrlFetchProxyFailed;
    }
    if (envValue("no_proxy") orelse envValue("NO_PROXY")) |no_proxy| {
        if (no_proxy.len != 0) client.setNoProxy(no_proxy) catch return error.UrlFetchProxyFailed;
    }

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
    }) catch |err| return switch (err) {
        error.Timeout, error.Canceled => error.UrlFetchTimeout,
        error.ProxyAuthRequired, error.ProxyConnectFailed, error.InvalidProxyCredentials, error.UnsupportedProxyScheme => error.UrlFetchProxyFailed,
        error.CertificateHostMismatch, error.CertificateIssuerNotFound, error.TlsConnectionTruncated => error.UrlFetchTlsFailed,
        error.RedirectBlocked, error.UnixSocketRedirectBlocked, error.AddressBlocked => error.UrlFetchRedirectBlocked,
        error.ManagedHeaderConflict, error.DuplicateHostHeader => error.InvalidHttpHeader,
        else => blk: {
            // TLS handshake/record failures surface as generic I/O errors
            // from the tls stack; on an https URL with no better signal,
            // still report the generic failure rather than guessing.
            break :blk error.UrlFetchFailed;
        },
    };

    const status = kite.statusCode(response.status);
    if (status < 200 or status >= 300) {
        response.deinit();
        if (status == 407) return error.UrlFetchProxyFailed;
        status_code.* = status;
        return error.UrlFetchFailed;
    }

    // Format detection uses the final URL after redirects when the
    // Content-Type does not decide it.
    const detected_format = detectFormatFromContentType(response.headers.get("content-type")) orelse
        detectFormatFromUrl(response.final_url) orelse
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

test "redirect policy blocks https downgrade and public-to-private hops" {
    const info = struct {
        fn make(from: []const u8, to: []const u8) kite.Client.RedirectInfo {
            return .{ .status = .found, .from_url = from, .to_url = to, .to_origin = undefined, .hops = 1 };
        }
    }.make;
    try std.testing.expectError(error.RedirectBlocked, checkRedirect(null, info("https://example.com/a", "http://example.com/b")));
    try std.testing.expectEqual(.follow, try checkRedirect(null, info("http://example.com/a", "https://example.com/b")));
    try std.testing.expectEqual(.follow, try checkRedirect(null, info("https://example.com/a", "https://cdn.example.com/b")));
    try std.testing.expectError(error.RedirectBlocked, checkRedirect(null, info("https://example.com/a", "http://169.254.169.254/latest/meta-data/")));
    try std.testing.expectError(error.RedirectBlocked, checkRedirect(null, info("http://example.com/a", "http://127.0.0.1:8080/admin")));
    try std.testing.expectError(error.RedirectBlocked, checkRedirect(null, info("http://example.com/a", "http://[::1]/admin")));
    try std.testing.expectEqual(.follow, try checkRedirect(null, info("http://127.0.0.1:8080/a", "http://127.0.0.1:8080/b")));
    try std.testing.expectEqual(.follow, try checkRedirect(null, info("http://localhost:8080/a", "http://127.0.0.1:8080/b")));
}

test "private host classification" {
    for ([_][]const u8{ "127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.255.1", "192.168.1.1", "169.254.169.254", "100.64.0.1", "0.0.0.0", "localhost", "foo.localhost", "::1", "fe80::1", "fd00::1", "::ffff:127.0.0.1" }) |host|
        try std.testing.expect(isPrivateHost(host));
    for ([_][]const u8{ "8.8.8.8", "172.32.0.1", "100.128.0.1", "example.com", "2606:4700:4700::1111" }) |host|
        try std.testing.expect(!isPrivateHost(host));
}

test "proxy scheme restriction" {
    try std.testing.expect(proxySchemeAllowed("http://proxy:8080"));
    try std.testing.expect(proxySchemeAllowed("https://proxy:8443"));
    try std.testing.expect(proxySchemeAllowed("proxy:8080"));
    try std.testing.expect(!proxySchemeAllowed("socks5h://proxy:1080"));
    try std.testing.expect(!proxySchemeAllowed("socks5://proxy:1080"));
}
