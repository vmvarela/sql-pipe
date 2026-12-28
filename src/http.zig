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
    /// Raw `rel="next"` target from the Link header, when present (owned).
    next_link: ?[]u8 = null,
    /// Final URL after redirects (owned).
    final_url: []const u8 = &.{},
};

pub const FetchError = error{ HttpHeaderFileFailed, InvalidUrl, InvalidHttpHeader, InvalidLink, UrlFetchFailed, UrlFetchTimeout, UrlFetchProxyFailed, UrlFetchTlsFailed, UrlFetchRedirectBlocked };

pub fn fetchUrl(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    headers: []const []const u8,
    max_body_size: usize,
    status_code: *?u16,
) FetchError!FetchResult {
    return fetchUrlTimed(allocator, io, url, headers, max_body_size, @as(u64, total_timeout_seconds) * std.time.ns_per_s, false, status_code);
}

/// Fetch with an explicit whole-request timeout (nanoseconds). Paginated
/// sources pass the time remaining in their shared deadline, so redirects
/// and body reads on every page count against one 30s budget.
pub fn fetchUrlTimed(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    headers: []const []const u8,
    max_body_size: usize,
    timeout_ns: u64,
    want_next_link: bool,
    status_code: *?u16,
) FetchError!FetchResult {
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    if ((!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) or uri.host == null)
        return error.InvalidUrl;

    var header_arena = std.heap.ArenaAllocator.init(allocator);
    defer header_arena.deinit();
    var request_headers = buildRequestHeaders(allocator, io, headers, header_arena.allocator()) catch |err| return err;
    defer request_headers.deinit(allocator);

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

    // Paginated fetches never follow redirects: a redirect could switch
    // origin mid-chain, spend uncounted body bytes, or evade loop detection.
    const remaining_redirects: usize = if (!want_next_link and request_headers.items.len == 0) 5 else 0;
    return fetchWithKite(allocator, url, request_headers.items, max_body_size, status_code, remaining_redirects, timeout_ns, want_next_link);
}

fn buildRequestHeaders(allocator: std.mem.Allocator, io: std.Io, headers: []const []const u8, arena_allocator: std.mem.Allocator) FetchError!std.ArrayList(std.http.Header) {
    var request_headers: std.ArrayList(std.http.Header) = .empty;
    errdefer request_headers.deinit(allocator);
    for (headers) |header| {
        if (std.mem.startsWith(u8, header, "@")) {
            const path = header[1..];
            if (path.len == 0 or std.mem.eql(u8, path, "-")) return error.InvalidHttpHeader;
            const contents = readHttpHeaderFile(arena_allocator, io, path) catch |err| switch (err) {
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
    return request_headers;
}

/// Expand `@file` header references once into owned `"Name: Value"` strings.
/// Paginated sources use this so a one-shot header file (e.g. an inherited
/// `/dev/fd/3` pipe) is not re-read — and exhausted — on every page.
pub fn expandHeaderFiles(allocator: std.mem.Allocator, io: std.Io, headers: []const []const u8) FetchError![][]u8 {
    var header_arena = std.heap.ArenaAllocator.init(allocator);
    defer header_arena.deinit();
    var built = buildRequestHeaders(allocator, io, headers, header_arena.allocator()) catch |err| return err;
    defer built.deinit(allocator);
    const out = allocator.alloc([]u8, built.items.len) catch return error.UrlFetchFailed;
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |owned| allocator.free(owned);
        allocator.free(out);
    }
    for (built.items) |header| {
        out[filled] = std.fmt.allocPrint(allocator, "{s}: {s}", .{ header.name, header.value }) catch return error.UrlFetchFailed;
        filled += 1;
    }
    return out;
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
    timeout_ns: u64,
    want_next_link: bool,
) error{ InvalidUrl, InvalidHttpHeader, InvalidLink, UrlFetchFailed, UrlFetchTimeout, UrlFetchProxyFailed, UrlFetchTlsFailed, UrlFetchRedirectBlocked }!FetchResult {
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    const rt = zio.Runtime.init(allocator, .{}) catch return error.UrlFetchFailed;
    defer rt.deinit();

    var client = kite.Client.init(allocator, rt.io(), .{
        // GitHub's API rejects requests without a User-Agent (HTTP 403).
        .user_agent = "sql-pipe/" ++ @import("build_options").version,
        .default_timeout = .fromNanoseconds(timeout_ns),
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
    // A 206 Partial Content body is by definition not the whole page;
    // accepting it would silently import truncated rows.
    if (want_next_link and status == 206) {
        response.deinit();
        status_code.* = status;
        return error.UrlFetchFailed;
    }

    // Format detection uses the final URL after redirects when the
    // Content-Type does not decide it.
    const detected_format = detectFormatFromContentType(response.headers.get("content-type")) orelse
        detectFormatFromUrl(response.final_url) orelse
        detectFormatFromUrl(url) orelse .csv;

    const final_url = allocator.dupe(u8, response.final_url) catch {
        response.deinit();
        return error.UrlFetchFailed;
    };
    errdefer allocator.free(final_url);
    var next_link: ?[]u8 = null;
    var link_iter = response.headers.valueIterator("link");
    while (link_iter.next()) |link_value| {
        if (!want_next_link) break;
        const parsed_next = parseLinkNext(link_value) catch {
            if (next_link) |owned| allocator.free(owned);
            response.deinit();
            return error.InvalidLink;
        };
        if (parsed_next) |target| {
            if (next_link != null) {
                // Two rel="next" targets across header values: ambiguous,
                // and silently picking one could skip pages.
                allocator.free(next_link.?);
                response.deinit();
                return error.InvalidLink;
            }
            next_link = allocator.dupe(u8, target) catch {
                response.deinit();
                return error.UrlFetchFailed;
            };
        }
    }

    const body = response.body;
    response.body = &.{};
    response.deinit();
    return .{ .body = body, .format = detected_format, .next_link = next_link, .final_url = final_url };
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

/// Extract the `rel="next"` target from one Link header value, or null when
/// no segment carries that relation. Malformed angle brackets or parameters
/// are an error: a broken next link must fail loudly, never silently stop
/// pagination partway through a source.
pub fn parseLinkNext(header_value: []const u8) error{InvalidLink}!?[]const u8 {
    // Split into link-value segments on commas that are neither inside
    // <...> nor inside a quoted string, so a title like "a, b" in a
    // parameter before rel="next" cannot silently swallow the next page.
    var seg_start: usize = 0;
    var found: ?[]const u8 = null;
    var in_angle = false;
    var in_quote = false;
    var escaped = false;
    var i: usize = 0;
    while (i <= header_value.len) : (i += 1) {
        if (i == header_value.len) {
            if (in_quote or in_angle) return error.InvalidLink;
            if (try linkSegmentNext(header_value[seg_start..])) |target| {
                if (found != null) return error.InvalidLink;
                found = target;
            }
            break;
        }
        const ch = header_value[i];
        if (in_quote) {
            if (escaped) escaped = false else if (ch == '\\') escaped = true else if (ch == '"') in_quote = false;
            continue;
        }
        switch (ch) {
            '"' => {
                if (!in_angle) in_quote = true;
            },
            '<' => in_angle = true,
            '>' => in_angle = false,
            ',' => if (!in_angle) {
                if (try linkSegmentNext(header_value[seg_start..i])) |target| {
                    if (found != null) return error.InvalidLink;
                    found = target;
                }
                seg_start = i + 1;
            },
            else => {},
        }
    }
    return found;
}

fn linkSegmentNext(segment: []const u8) error{InvalidLink}!?[]const u8 {
    const seg = std.mem.trim(u8, segment, " \t");
    if (seg.len == 0) return null;
    if (seg[0] != '<') return error.InvalidLink;
    const gt = std.mem.indexOfScalar(u8, seg, '>') orelse return error.InvalidLink;
    const target = std.mem.trim(u8, seg[1..gt], " \t");
    if (target.len == 0) return error.InvalidLink;
    const rest = std.mem.trim(u8, seg[gt + 1 ..], " \t");
    if (rest.len == 0) return null;
    if (rest[0] != ';') return error.InvalidLink;

    // Parameters split on ';' outside quoted strings. Validate every
    // parameter even after a match: a malformed tail must not pass silently.
    var found: ?[]const u8 = null;
    var rel_seen = false;
    var anchor_seen = false;
    var param_start: usize = 1;
    var in_quote = false;
    var escaped = false;
    var j: usize = 1;
    while (j <= rest.len) : (j += 1) {
        if (j == rest.len) {
            if (in_quote) return error.InvalidLink;
            try classifyParam(rest[param_start..], &rel_seen, &anchor_seen, &found, target);
            break;
        }
        const ch = rest[j];
        if (in_quote) {
            if (escaped) escaped = false else if (ch == '\\') escaped = true else if (ch == '"') in_quote = false;
            continue;
        }
        if (ch == '"') in_quote = true;
        if (ch == ';') {
            try classifyParam(rest[param_start..j], &rel_seen, &anchor_seen, &found, target);
            param_start = j + 1;
        }
    }
    // `anchor` re-targets the relation to another context; following such a
    // link as a plain next page would import a different collection.
    if (found != null and anchor_seen) return error.InvalidLink;
    return found;
}

/// Validate one `name=value` parameter and record its effect: a duplicated
/// `rel`, an empty `rel` value, or a non-token relation all fail loudly.
fn classifyParam(raw_param: []const u8, rel_seen: *bool, anchor_seen: *bool, found: *?[]const u8, target: []const u8) error{InvalidLink}!void {
    const param = std.mem.trim(u8, raw_param, " \t");
    if (param.len == 0) return error.InvalidLink;
    const eq = std.mem.indexOfScalar(u8, param, '=') orelse return error.InvalidLink;
    const name = std.mem.trim(u8, param[0..eq], " \t");
    if (!isSafeHeaderName(name)) return error.InvalidLink;
    const value = try paramValue(std.mem.trim(u8, param[eq + 1 ..], " \t"));

    if (std.ascii.eqlIgnoreCase(name, "anchor")) {
        anchor_seen.* = true;
    } else if (std.ascii.eqlIgnoreCase(name, "rel")) {
        if (rel_seen.*) return error.InvalidLink;
        rel_seen.* = true;
        var tokens = std.mem.tokenizeAny(u8, value, " \t");
        var any = false;
        while (tokens.next()) |token| {
            any = true;
            if (!isSafeHeaderName(token)) return error.InvalidLink;
            if (std.ascii.eqlIgnoreCase(token, "next")) found.* = target;
        }
        if (!any) return error.InvalidLink;
    }
}

/// Unquoted values must be a single token; quoted values keep their inner
/// text (validated for escapes and stray quotes). Empty quoted is allowed
/// for ordinary parameters; `rel` rejects it in the caller.
fn paramValue(value: []const u8) error{InvalidLink}![]const u8 {
    if (value.len == 0 or value[0] != '"') {
        if (!isSafeHeaderName(value)) return error.InvalidLink;
        return value;
    }
    if (value.len < 2 or value[value.len - 1] != '"') return error.InvalidLink;
    const inner = value[1 .. value.len - 1];
    var esc = false;
    for (inner) |ch| {
        if (esc) {
            esc = false;
        } else if (ch == '\\') {
            esc = true;
        } else if (ch == '"') {
            return error.InvalidLink;
        }
    }
    if (esc) return error.InvalidLink;
    return inner;
}

/// `scheme://authority` slice of a URL, or null when it has no authority.
fn originOf(url: []const u8) ?[]const u8 {
    const sep = std.mem.indexOf(u8, url, "://") orelse return null;
    const end = std.mem.indexOfAnyPos(u8, url, sep + 3, "/?#") orelse url.len;
    if (end == sep + 3) return null;
    return url[0..end];
}

pub fn sameOrigin(a: []const u8, b: []const u8) bool {
    const oa = originOf(a) orelse return false;
    const ob = originOf(b) orelse return false;
    return std.ascii.eqlIgnoreCase(oa, ob);
}

/// Resolve a Link target against the URL of the response that carried it.
/// Supports absolute http(s) URLs, scheme-relative, absolute-path and
/// relative targets. Fragments are dropped; userinfo and non-http(s)
/// schemes are rejected. Callers must still apply sameOrigin.
pub fn resolveNextLink(allocator: std.mem.Allocator, current_url: []const u8, next: []const u8) error{ InvalidLink, OutOfMemory }![]u8 {
    const target = next[0 .. std.mem.indexOfScalar(u8, next, '#') orelse next.len];
    if (target.len == 0) return error.InvalidLink;

    const resolved: []u8 = blk: {
        if (std.mem.startsWith(u8, target, "//")) {
            const sep = std.mem.indexOf(u8, current_url, "://") orelse return error.InvalidLink;
            const scheme = current_url[0..sep];
            if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https")) return error.InvalidLink;
            const auth_end = std.mem.indexOfAnyPos(u8, target, 2, "/?") orelse target.len;
            if (std.mem.indexOfScalar(u8, target[2..auth_end], '@') != null) return error.InvalidLink;
            const joined = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ scheme, target });
            defer allocator.free(joined);
            break :blk try joinUrl(allocator, joined);
        } else if (absoluteScheme(target)) |scheme_end| {
            const scheme = target[0..scheme_end];
            if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https")) return error.InvalidLink;
            break :blk try joinUrl(allocator, target);
        } else {
            const cur = splitUrl(current_url) orelse return error.InvalidLink;
            const origin = current_url[0..cur.prefix_end];
            const qpos = std.mem.indexOfScalar(u8, target, '?');
            const t_path = if (qpos) |q| target[0..q] else target;
            const t_query: []const u8 = if (qpos) |q| target[q..] else if (t_path.len == 0) cur.query else "";
            const merged = blk2: {
                if (std.mem.startsWith(u8, t_path, "/")) break :blk2 try allocator.dupe(u8, t_path);
                if (t_path.len == 0) break :blk2 try allocator.dupe(u8, cur.path);
                const dir_end = if (std.mem.lastIndexOfScalar(u8, cur.path, '/')) |slash| slash + 1 else 1;
                break :blk2 try std.fmt.allocPrint(allocator, "{s}{s}", .{ cur.path[0..dir_end], t_path });
            };
            defer allocator.free(merged);
            const cleaned = try removeDotSegments(allocator, merged);
            defer allocator.free(cleaned);
            break :blk try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ origin, cleaned, t_query });
        }
    };
    errdefer allocator.free(resolved);

    const uri = std.Uri.parse(resolved) catch return error.InvalidLink;
    if ((!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) or uri.host == null or uri.user != null)
        return error.InvalidLink;
    return resolved;
}

const UrlParts = struct { prefix_end: usize, path: []const u8, query: []const u8 };

/// Split `scheme://authority/path?query` — the path is empty when the URL
/// goes straight from authority to `?` (e.g. `https://host?cursor=abc`).
fn splitUrl(url: []const u8) ?UrlParts {
    const sep = std.mem.indexOf(u8, url, "://") orelse return null;
    const rest_start = sep + 3;
    const after_auth = std.mem.indexOfAnyPos(u8, url, rest_start, "/?#") orelse url.len;
    if (after_auth == rest_start) return null;
    const frag_end = std.mem.indexOfScalarPos(u8, url, after_auth, '#') orelse url.len;
    const qpos = std.mem.indexOfScalarPos(u8, url, after_auth, '?');
    const path_end = if (qpos) |q| @min(q, frag_end) else frag_end;
    return .{
        .prefix_end = after_auth,
        .path = if (after_auth < url.len and url[after_auth] == '/') url[after_auth..path_end] else "",
        .query = if (qpos) |q| url[q..frag_end] else "",
    };
}

/// Reassemble an absolute URL with dot segments removed from its path.
fn joinUrl(allocator: std.mem.Allocator, url: []const u8) error{ InvalidLink, OutOfMemory }![]u8 {
    const parts = splitUrl(url) orelse return error.InvalidLink;
    const cleaned = try removeDotSegments(allocator, parts.path);
    defer allocator.free(cleaned);
    return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ url[0..parts.prefix_end], cleaned, parts.query });
}

/// Byte index of ':' when `target` begins with a URI scheme, else null.
fn absoluteScheme(target: []const u8) ?usize {
    if (target.len == 0 or !std.ascii.isAlphabetic(target[0])) return null;
    for (target, 0..) |ch, i| {
        if (ch == ':') return i;
        if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') return null;
    }
    return null;
}

/// RFC 3986 dot-segment removal. Empty segments are preserved (`//` in a
/// path is significant to some servers); an empty path stays empty.
fn removeDotSegments(allocator: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]u8 {
    if (path.len == 0) return allocator.dupe(u8, "");
    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(allocator);
    var it = std.mem.splitScalar(u8, path, '/');
    var first = true;
    while (it.next()) |seg| {
        defer first = false;
        if (first and seg.len == 0) continue; // leading '/' of an absolute path
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (segments.items.len > 0) _ = segments.pop();
            continue;
        }
        try segments.append(allocator, seg);
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    if (path[0] == '/') try out.append(allocator, '/');
    for (segments.items, 0..) |seg, idx| {
        if (idx > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, seg);
    }
    // "/a/." and "/a/.." collapse to a directory: "/a/.." -> "/a/", and an
    // empty segment before the dot counts too: "/a//.." -> "/a//".
    if ((std.mem.endsWith(u8, path, "/.") or std.mem.endsWith(u8, path, "/..")) and segments.items.len > 0)
        try out.append(allocator, '/');
    return out.toOwnedSlice(allocator);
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

test "Link header next extraction" {
    try std.testing.expectEqualStrings("https://api.example.com/runs?page=2", (try parseLinkNext("<https://api.example.com/runs?page=2>; rel=\"next\", <https://api.example.com/runs?page=9>; rel=\"last\"")).?);
    try std.testing.expectEqualStrings("/runs?page=2", (try parseLinkNext("</runs?page=2>; rel=next")).?);
    try std.testing.expectEqualStrings("/p2", (try parseLinkNext("</p1>; rel=\"prev\", </p2>; rel=\"prev next\"")).?);
    try std.testing.expectEqual(null, try parseLinkNext("<https://example.com/x>; rel=\"last\""));
    try std.testing.expectEqual(null, try parseLinkNext(""));
    try std.testing.expectError(error.InvalidLink, parseLinkNext("not-a-link"));
    try std.testing.expectError(error.InvalidLink, parseLinkNext("<https://example.com/x"));
    try std.testing.expectError(error.InvalidLink, parseLinkNext("<>; rel=\"next\""));
    try std.testing.expectError(error.InvalidLink, parseLinkNext("<https://example.com/x>; rel"));
    try std.testing.expectEqualStrings("/p2", (try parseLinkNext("</p2>; title=\"a, b\"; rel=\"next\"")).?);
    try std.testing.expectError(error.InvalidLink, parseLinkNext("</p2>; rel=\"next"));
    try std.testing.expectError(error.InvalidLink, parseLinkNext("<https://example.com/x> junk; rel=\"next\""));
    // The whole header is validated: malformed tails after a match fail.
    try std.testing.expectError(error.InvalidLink, parseLinkNext("</p2>; rel=next\"\""));
    try std.testing.expectError(error.InvalidLink, parseLinkNext("</p2>; rel=\"next\", invalid"));
    try std.testing.expectError(error.InvalidLink, parseLinkNext("</p2>; rel=\"next\"; invalid"));
    try std.testing.expectError(error.InvalidLink, parseLinkNext("</p2>; rel=\"next\", </p3>; rel=\"next\""));
    try std.testing.expectEqual(null, try parseLinkNext("</p2>; title=\"\"; rel=\"last\""));
    // A next link scoped by `anchor` belongs to another context: refuse it.
    try std.testing.expectError(error.InvalidLink, parseLinkNext("</other>; anchor=\"/independent\"; rel=\"next\""));
    try std.testing.expectEqual(null, try parseLinkNext("</other>; anchor=\"/independent\"; rel=\"prev\""));
    // `rel` grammar: empty, non-token, or duplicated relations fail loudly.
    try std.testing.expectError(error.InvalidLink, parseLinkNext("</p2>; rel=\"\""));
    try std.testing.expectError(error.InvalidLink, parseLinkNext("</p2>; rel=\"next,\""));
    try std.testing.expectError(error.InvalidLink, parseLinkNext("</p2>; rel=\"prev\"; rel=\"next\""));
    try std.testing.expectError(error.InvalidLink, parseLinkNext("</p2>; rel=next;"));
}

test "Link next resolution and same-origin check" {
    const a = std.testing.allocator;
    const current = "https://api.example.com/repos/x/runs?per_page=100";
    {
        const resolved = try resolveNextLink(a, current, "/repos/x/runs?page=2");
        defer a.free(resolved);
        try std.testing.expectEqualStrings("https://api.example.com/repos/x/runs?page=2", resolved);
        try std.testing.expect(sameOrigin(current, resolved));
    }
    {
        const resolved = try resolveNextLink(a, current, "runs?page=2");
        defer a.free(resolved);
        try std.testing.expectEqualStrings("https://api.example.com/repos/x/runs?page=2", resolved);
    }
    {
        const resolved = try resolveNextLink(a, current, "//api.example.com/repos/x/runs?page=2#frag");
        defer a.free(resolved);
        try std.testing.expectEqualStrings("https://api.example.com/repos/x/runs?page=2", resolved);
    }
    {
        const resolved = try resolveNextLink(a, current, "?page=2");
        defer a.free(resolved);
        try std.testing.expectEqualStrings("https://api.example.com/repos/x/runs?page=2", resolved);
    }
    {
        const resolved = try resolveNextLink(a, current, "http://api.example.com/runs?page=2");
        defer a.free(resolved);
        try std.testing.expect(!sameOrigin(current, resolved));
    }
    {
        const resolved = try resolveNextLink(a, current, "https://other.example.com/runs?page=2");
        defer a.free(resolved);
        try std.testing.expect(!sameOrigin(current, resolved));
    }
    try std.testing.expectError(error.InvalidLink, resolveNextLink(a, current, "ftp://api.example.com/x"));
    try std.testing.expectError(error.InvalidLink, resolveNextLink(a, current, "https://user:pass@api.example.com/x"));
    try std.testing.expectError(error.InvalidLink, resolveNextLink(a, current, "#only-fragment"));
    {
        // Absolute target with no path: no synthetic '/' or trailing '/'.
        const resolved = try resolveNextLink(a, current, "https://api.example.com?cursor=abc");
        defer a.free(resolved);
        try std.testing.expectEqualStrings("https://api.example.com?cursor=abc", resolved);
    }
    {
        // A trailing "/." or "/.." keeps a preceding empty segment.
        const dotted = try resolveNextLink(a, current, "/tenant//.");
        defer a.free(dotted);
        try std.testing.expectEqualStrings("https://api.example.com/tenant//", dotted);
        const parent = try resolveNextLink(a, current, "/tenant//child/..");
        defer a.free(parent);
        try std.testing.expectEqualStrings("https://api.example.com/tenant//", parent);
    }
    {
        // Empty interior path segments are preserved, not collapsed.
        const resolved = try resolveNextLink(a, current, "/tenants//orders?page=2");
        defer a.free(resolved);
        try std.testing.expectEqualStrings("https://api.example.com/tenants//orders?page=2", resolved);
    }
    {
        const resolved = try resolveNextLink(a, "https://api.example.com/v1/page", "../p2");
        defer a.free(resolved);
        try std.testing.expectEqualStrings("https://api.example.com/p2", resolved);
    }
    {
        const resolved = try resolveNextLink(a, "https://api.example.com/a/b/page", "./c/../d");
        defer a.free(resolved);
        try std.testing.expectEqualStrings("https://api.example.com/a/b/d", resolved);
    }
    {
        const resolved = try resolveNextLink(a, current, "?filter=https://example.org/x");
        defer a.free(resolved);
        try std.testing.expectEqualStrings("https://api.example.com/repos/x/runs?filter=https://example.org/x", resolved);
    }
    try std.testing.expect(sameOrigin("https://API.example.com:443/a", "https://api.example.com:443/b"));
    try std.testing.expect(!sameOrigin("https://api.example.com/a", "https://api.example.com:8443/b"));
}

test "proxy scheme restriction" {
    try std.testing.expect(proxySchemeAllowed("http://proxy:8080"));
    try std.testing.expect(proxySchemeAllowed("https://proxy:8443"));
    try std.testing.expect(proxySchemeAllowed("proxy:8080"));
    try std.testing.expect(!proxySchemeAllowed("socks5h://proxy:1080"));
    try std.testing.expect(!proxySchemeAllowed("socks5://proxy:1080"));
}
