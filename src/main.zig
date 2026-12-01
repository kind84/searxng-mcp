const std = @import("std");

// pub fn main(init: std.process.Init) !void {
// }

fn echoLoop(a: std.mem.Allocator, in: *std.Io.Reader, out: *std.Io.Writer) !void {
    while (try in.takeDelimiter('\n')) |line| {
        if (line.len == 0) continue;
        var p = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch |err| {
            std.log.warn("failed to parse json string: {}", .{err});
            continue;
        };
        defer p.deinit();
        const obj = switch (p.value) {
            .object => |o| o,
            else => {
                std.log.warn("message is not an object", .{});
                continue;
            },
        };
        const method_val = obj.get("method") orelse {
            std.log.warn("missing field `method`", .{});
            continue;
        };
        const method = switch (method_val) {
            .string => |m| m,
            else => {
                std.log.warn("method field is not a string", .{});
                continue;
            },
        };
        const id = obj.get("id") orelse continue;
        if (id == .null) continue;
        try out.print("{s}: {f}", .{ method, std.json.fmt(id, .{}) });
        try out.writeByte('\n');
        try out.flush();
    }
}

test "echoLoop" {
    var r: std.Io.Reader = .fixed(
        \\42
        \\{banana
        \\{"method": "ciao", "id": 1}
        \\{"method": "pippo", "id": 2}
        \\{"method": "pluto", "id": "abc"}
    );
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try echoLoop(std.testing.allocator, &r, &w);

    try std.testing.expectEqualStrings("ciao: 1\npippo: 2\npluto: \"abc\"\n", w.buffered());
}
