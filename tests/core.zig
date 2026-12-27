const std = @import("std");
const sql = @import("sql_pipe");
const a = std.testing.allocator;
const io = std.testing.io;

test "owned rows preserve SQLite types and embedded NUL" {
    var result = try sql.queryJson(a, io, .{ .json = "[{\"name\":\"Ada\",\"age\":7}]" }, "SELECT name, CAST(age AS INTEGER) AS age, 1.5, NULL, X'0001', char(65,0,66) FROM t", .{});
    defer result.deinit();
    try std.testing.expectEqualStrings("name", result.columns[0]);
    try std.testing.expectEqual(@as(usize, 1), result.rows.len);
    const row = result.rows[0];
    try std.testing.expectEqualStrings("Ada", row[0].text);
    try std.testing.expectEqual(@as(i64, 7), row[1].integer);
    try std.testing.expectEqual(@as(f64, 1.5), row[2].real);
    try std.testing.expect(row[3] == .null);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1 }, row[4].blob);
    try std.testing.expectEqualStrings("A\x00B", row[5].text);
}

test "file and nested JSON" {
    var result = try sql.queryJson(a, io, .{ .file = "tests/fixtures/products.json" }, "SELECT COUNT(*) FROM t", .{});
    defer result.deinit();
    try std.testing.expect(result.rows[0][0].integer > 0);
    var nested = try sql.queryJson(a, io, .{ .json = "{\"data\":[{\"id\":1}]}" }, "SELECT id FROM items", .{ .table = "items", .json_path = "data" });
    defer nested.deinit();
    try std.testing.expectEqualStrings("1", nested.rows[0][0].text);
}

test "invalid input, row limit, SQL failures and recovery" {
    const input: sql.Source = .{ .json = "[{\"id\":1},{\"id\":2}]" };
    try std.testing.expectError(error.InvalidJson, sql.queryJson(a, io, .{ .json = "{" }, "SELECT 1", .{}));
    try std.testing.expectError(error.InvalidJson, sql.queryJson(a, io, .{ .json = "[{\"id\":1},2]" }, "SELECT 1", .{}));
    try std.testing.expectError(error.InvalidJson, sql.queryJson(a, io, input, "SELECT 1", .{ .json_path = "missing" }));
    try std.testing.expectError(error.RowLimitExceeded, sql.queryJson(a, io, input, "SELECT 1", .{ .max_rows = 1 }));
    try std.testing.expectError(error.InputTooLarge, sql.queryJson(a, io, input, "SELECT 1", .{ .max_body_size = 1 }));
    try std.testing.expectError(error.PrepareQueryFailed, sql.queryJson(a, io, input, "SELECT missing FROM t", .{}));
    try std.testing.expectError(error.ReadOnlyQueryRequired, sql.queryJson(a, io, input, "DELETE FROM t", .{}));
    try std.testing.expectError(error.ReadOnlyQueryRequired, sql.queryJson(a, io, input, "ATTACH DATABASE ':memory:' AS other", .{}));
    try std.testing.expectError(error.ReadOnlyQueryRequired, sql.queryJson(a, io, input, "PRAGMA temp_store=FILE", .{}));
    try std.testing.expectError(error.MultipleStatements, sql.queryJson(a, io, input, "SELECT 1; SELECT 2", .{}));
    try std.testing.expectError(error.ResultLimitExceeded, sql.queryJson(a, io, input, "SELECT * FROM t", .{ .max_result_rows = 1 }));
    try std.testing.expectError(error.ResultLimitExceeded, sql.queryJson(a, io, input, "SELECT printf('%01000d',1)", .{ .max_result_bytes = 128 }));
    try std.testing.expectError(error.InvalidArgument, sql.queryJson(a, io, input, "SELECT 1\x00", .{}));
    try std.testing.expectError(error.StepFailed, sql.queryJson(a, io, input, "SELECT CASE WHEN id = '1' THEN 1 ELSE abs(-9223372036854775808) END FROM t", .{}));
    var result = try sql.queryJson(a, io, input, "SELECT COUNT(*) FROM t; -- trailing comment", .{});
    defer result.deinit();
    try std.testing.expectEqual(@as(i64, 2), result.rows[0][0].integer);
}
