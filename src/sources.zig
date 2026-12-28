const std = @import("std");
const yaml = @import("yaml");
const InputFormat = @import("format.zig").InputFormat;

pub const Source = struct {
    location: []const u8,
    format: ?InputFormat = null,
    headers_file: ?[]const u8 = null,
    json_path: ?[]const u8 = null,
    pagination_link: bool = false,
};

pub const Catalog = std.StringHashMap(Source);
pub const Error = error{ InvalidSourceCatalog, UnknownSource } || std.mem.Allocator.Error;

const Event = struct {
    kind: c_int,
    value: []const u8 = "",
};

fn next(allocator: std.mem.Allocator, parser: *yaml.yaml_parser_t) Error!Event {
    var event: yaml.yaml_event_t = undefined;
    if (yaml.yaml_parser_parse(parser, &event) != 1) return error.InvalidSourceCatalog;
    defer yaml.yaml_event_delete(&event);
    const kind: c_int = @intCast(event.type);
    if (kind == yaml.YAML_MAPPING_START_EVENT and (event.data.mapping_start.anchor != null or event.data.mapping_start.tag != null))
        return error.InvalidSourceCatalog;
    if (kind != yaml.YAML_SCALAR_EVENT) return .{ .kind = kind };
    if (event.data.scalar.anchor != null or event.data.scalar.tag != null) return error.InvalidSourceCatalog;
    const value = @as([*]const u8, @ptrCast(event.data.scalar.value))[0..event.data.scalar.length];
    if (value.len == 0 or std.mem.findScalar(u8, value, 0) != null) return error.InvalidSourceCatalog;
    return .{ .kind = kind, .value = try allocator.dupe(u8, value) };
}

fn expect(allocator: std.mem.Allocator, parser: *yaml.yaml_parser_t, kind: c_int) Error!void {
    if ((try next(allocator, parser)).kind != kind) return error.InvalidSourceCatalog;
}

fn readSource(allocator: std.mem.Allocator, parser: *yaml.yaml_parser_t) Error!Source {
    try expect(allocator, parser, yaml.YAML_MAPPING_START_EVENT);
    var location: ?[]const u8 = null;
    var input_format: ?InputFormat = null;
    var headers_file: ?[]const u8 = null;
    var json_path: ?[]const u8 = null;
    var pagination_link: ?bool = null;
    while (true) {
        const key = try next(allocator, parser);
        if (key.kind == yaml.YAML_MAPPING_END_EVENT) break;
        if (key.kind != yaml.YAML_SCALAR_EVENT) return error.InvalidSourceCatalog;
        const value = try next(allocator, parser);
        if (value.kind != yaml.YAML_SCALAR_EVENT) return error.InvalidSourceCatalog;
        if (std.mem.eql(u8, key.value, "location") and location == null) {
            location = value.value;
        } else if (std.mem.eql(u8, key.value, "format") and input_format == null) {
            input_format = InputFormat.parse(value.value) catch return error.InvalidSourceCatalog;
        } else if (std.mem.eql(u8, key.value, "headers_file") and headers_file == null) {
            headers_file = value.value;
        } else if (std.mem.eql(u8, key.value, "json_path") and json_path == null) {
            json_path = value.value;
        } else if (std.mem.eql(u8, key.value, "pagination") and pagination_link == null) {
            if (!std.mem.eql(u8, value.value, "link")) return error.InvalidSourceCatalog;
            pagination_link = true;
        } else return error.InvalidSourceCatalog;
    }
    const uri = location orelse return error.InvalidSourceCatalog;
    if (headers_file != null and !isRemote(uri)) return error.InvalidSourceCatalog;
    if (json_path != null and input_format != null and input_format != .json) return error.InvalidSourceCatalog;
    if (pagination_link == true and (!isRemote(uri) or input_format != .json)) return error.InvalidSourceCatalog;
    return .{ .location = uri, .format = input_format, .headers_file = headers_file, .json_path = json_path, .pagination_link = pagination_link == true };
}

pub fn tableName(allocator: std.mem.Allocator, name: []const u8) Error![]const u8 {
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return error.InvalidSourceCatalog;
    const result = try allocator.dupe(u8, name);
    for (result) |*ch| {
        if (ch.* == '.') ch.* = '_' else if (!std.ascii.isAlphanumeric(ch.*) and ch.* != '_') return error.InvalidSourceCatalog;
    }
    return result;
}

pub fn parse(allocator: std.mem.Allocator, contents: []const u8) Error!Catalog {
    var parser: yaml.yaml_parser_t = undefined;
    if (yaml.yaml_parser_initialize(&parser) != 1) return error.OutOfMemory;
    defer yaml.yaml_parser_delete(&parser);
    yaml.yaml_parser_set_input_string(&parser, contents.ptr, contents.len);
    try expect(allocator, &parser, yaml.YAML_STREAM_START_EVENT);
    try expect(allocator, &parser, yaml.YAML_DOCUMENT_START_EVENT);
    try expect(allocator, &parser, yaml.YAML_MAPPING_START_EVENT);
    var result = Catalog.init(allocator);
    errdefer result.deinit();
    while (true) {
        const name = try next(allocator, &parser);
        if (name.kind == yaml.YAML_MAPPING_END_EVENT) break;
        if (name.kind != yaml.YAML_SCALAR_EVENT) return error.InvalidSourceCatalog;
        _ = try tableName(allocator, name.value);
        const entry = try result.getOrPut(name.value);
        if (entry.found_existing) return error.InvalidSourceCatalog;
        entry.value_ptr.* = try readSource(allocator, &parser);
    }
    try expect(allocator, &parser, yaml.YAML_DOCUMENT_END_EVENT);
    try expect(allocator, &parser, yaml.YAML_STREAM_END_EVENT);
    return result;
}

pub fn read(allocator: std.mem.Allocator, io: std.Io, path: []const u8) Error!Catalog {
    const contents = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024)) catch return error.InvalidSourceCatalog;
    return parse(allocator, contents);
}

pub fn localPath(allocator: std.mem.Allocator, catalog_path: []const u8, location: []const u8) std.mem.Allocator.Error![]const u8 {
    if (std.fs.path.isAbsolute(location)) return location;
    return std.fs.path.join(allocator, &.{ std.fs.path.dirname(catalog_path) orelse ".", location });
}

pub fn isRemote(location: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(location, "http://") or std.ascii.startsWithIgnoreCase(location, "https://");
}

test "catalog maps names to local and HTTP inputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var catalog = try parse(allocator,
        \\sales:
        \\  location: sales.csv
        \\github.release: {location: 'https://example.com/release', format: json, headers_file: secret.headers, json_path: data.items}
        \\github.runs: {location: 'https://example.com/runs', format: json, json_path: workflow_runs, pagination: link}
    );
    defer catalog.deinit();
    try std.testing.expectEqualStrings("sales.csv", catalog.get("sales").?.location);
    try std.testing.expectEqual(InputFormat.json, catalog.get("github.release").?.format.?);
    try std.testing.expectEqualStrings("secret.headers", catalog.get("github.release").?.headers_file.?);
    try std.testing.expectEqualStrings("data.items", catalog.get("github.release").?.json_path.?);
    try std.testing.expect(catalog.get("github.runs").?.pagination_link);
    try std.testing.expect(!catalog.get("sales").?.pagination_link);
    try std.testing.expectEqualStrings("github_release", try tableName(allocator, "github.release"));
}

test "catalog rejects ambiguous and unsupported definitions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{
        "data: {location: a, location: b}",
        "data: {location: a, cache: 15m}",
        "data: {location: a, headers_file: headers.txt}",
        "data: {format: json}",
        "data: {location: a, format: xyz}",
        "data: {location: a, format: csv, json_path: items}",
        "data: {location: 'https://example.com/x', format: json, pagination: cursor}",
        "data: {location: a.csv, format: json, pagination: link}",
        "data: {location: 'https://example.com/x', pagination: link}",
        "data: {location: 'https://example.com/x', format: csv, pagination: link}",
        "data: {location: 'https://example.com/x', format: json, pagination: link, pagination: link}",
        "data: {location: a, json_path: x, json_path: y}",
        "data: {location: [a, b]}",
        "data: {location: a}\ndata: {location: b}",
        "data: {location: a}\n---\nother: {location: b}",
        "data: &a {location: a}\nother: *a",
    }) |input| try std.testing.expectError(error.InvalidSourceCatalog, parse(allocator, input));
}
