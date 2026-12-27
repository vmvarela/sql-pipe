const std = @import("std");
const sql = @import("sql_pipe");
const a = std.testing.allocator;
const io = std.testing.io;

test "borrowed row values preserve SQLite types and embedded NUL" {
    var cursor = try sql.queryJson(a, io, .{ .json = "[{\"name\":\"Ada\",\"age\":7}]" }, "SELECT name, CAST(age AS INTEGER) AS age, 1.5, NULL, X'0001', char(65,0,66) FROM t", .{});
    defer cursor.deinit();
    try std.testing.expectEqualStrings("name", cursor.columnName(0).?);
    try std.testing.expectEqual(@as(usize, 6), cursor.columnCount());
    const row = (try cursor.next()).?;
    try std.testing.expectEqualStrings("Ada", (try row.cell(0)).text);
    try std.testing.expectEqual(@as(i64, 7), (try row.cell(1)).integer);
    try std.testing.expectEqual(@as(f64, 1.5), (try row.cell(2)).real);
    try std.testing.expect((try row.cell(3)) == .null);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1 }, (try row.cell(4)).blob);
    try std.testing.expectEqualStrings("A\x00B", (try row.cell(5)).text);
    try std.testing.expectError(error.InvalidColumn, row.cell(6));
    try std.testing.expect((try cursor.next()) == null);
    try std.testing.expect((try cursor.next()) == null);
}

test "file and nested JSON, including disk-backed SQLite" {
    for ([_]bool{ false, true }) |disk| {
        var cursor = try sql.queryJson(a, io, .{ .file = "tests/fixtures/products.json" }, "SELECT COUNT(*) FROM t", .{ .disk = disk });
        defer cursor.deinit();
        try std.testing.expect((try (try cursor.next()).?.cell(0)).integer > 0);
        try std.testing.expect((try cursor.next()) == null);
    }
    var nested = try sql.queryJson(a, io, .{ .json = "{\"data\":[{\"id\":1}]}" }, "SELECT id FROM items", .{ .table = "items", .json_path = "data" });
    defer nested.deinit();
    try std.testing.expectEqualStrings("1", (try (try nested.next()).?.cell(0)).text);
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
    try std.testing.expectError(error.InvalidArgument, sql.queryJson(a, io, input, "SELECT 1\x00", .{}));
    var failed = try sql.queryJson(a, io, input, "SELECT CASE WHEN id = '1' THEN 1 ELSE abs(-9223372036854775808) END FROM t", .{});
    defer failed.deinit();
    try std.testing.expectEqual(@as(i64, 1), (try (try failed.next()).?.cell(0)).integer);
    try std.testing.expectError(error.StepFailed, failed.next());
    try std.testing.expectError(error.StepFailed, failed.next());

    var cursor = try sql.queryJson(a, io, input, "SELECT COUNT(*) FROM t; -- trailing comment", .{});
    defer cursor.deinit();
    try std.testing.expectEqual(@as(i64, 2), (try (try cursor.next()).?.cell(0)).integer);
    try std.testing.expect((try cursor.next()) == null);
}

test "large generated result is consumed row by row" {
    var cursor = try sql.queryJson(a, io, .{ .json = "[{\"id\":1}]" }, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<150000) SELECT i FROM n", .{ .disk = true });
    defer cursor.deinit();
    var count: i64 = 0;
    while (try cursor.next()) |row| {
        count += 1;
        try std.testing.expectEqual(count, (try row.cell(0)).integer);
    }
    try std.testing.expectEqual(@as(i64, 150000), count);
}
