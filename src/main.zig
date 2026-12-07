pub fn main(init: std.process.Init) !void {
    var read_buf: [1 << 16]u8 = undefined; // 64 KiB
    var write_buf: [1 << 16]u8 = undefined; // 64 KiB
    var stdin = std.Io.File.stdin().reader(init.io, &read_buf);
    var stdout = std.Io.File.stdout().writer(init.io, &write_buf);

    try serve(init.gpa, init.io, &stdin.interface, &stdout.interface, search);
}

test {
    _ = @import("serve.zig");
    _ = @import("search.zig");
}

const std = @import("std");
const search = @import("./search.zig").search;
const serve = @import("./serve.zig").serve;
