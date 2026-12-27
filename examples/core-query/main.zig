const std = @import("std");
const sql = @import("sql_pipe");

pub fn main(init: std.process.Init.Minimal) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const args = try init.args.toSlice(allocator);
    if (args.len != 2) return error.ExpectedUrl;

    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var cursor = try sql.queryJson(allocator, io, .{ .url = args[1] }, "SELECT name FROM t WHERE CAST(age AS INT) > 5", .{});
    defer cursor.deinit();

    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    while (try cursor.next()) |row| try stdout.interface.print("{s}\n", .{(try row.cell(0)).text});
    try stdout.interface.flush();
}
