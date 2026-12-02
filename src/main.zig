const std = @import("std");

const version = "2026-12-02";

/// RPC methods.
const RpcMethod = enum {
    initialize,
    ping,
    @"tool/list",
    @"tools/call",
    @"notifications/initialized",
    @"notifications/cancelled",
};

// {"jsonrpc":"2.0","id":0,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"searxng","version":"0.1"}}}

/// Successful response.
const Result = struct {
    protocolVersion: []const u8,
    capabilities: Capabilities,
    serverInfo: ServerInfo,
};

const Capabilities = struct {
    tools: Tools,
};

const Tools = struct {
    listChanged: bool,
};

const ServerInfo = struct {
    name: []const u8,
    version: []const u8,
};

/// Error response.
const Error = struct {
    code: i64,
    message: []const u8,
};

// pub fn main(init: std.process.Init) !void {
// }

fn errorAnswer(out: *std.Io.Writer, id: ?std.json.Value, err: Error) !void {
    var j: std.json.Stringify = .{ .writer = out };
    try j.write(struct {
        jsonrpc: []const u8,
        id: ?std.json.Value,
        @"error": Error,
    }{
        .jsonrpc = "2.0",
        .id = id,
        .@"error" = err,
    });
    try out.writeByte('\n');
    try out.flush();
    return;
}

fn serve(a: std.mem.Allocator, in: *std.Io.Reader, out: *std.Io.Writer) !void {
    while (try in.takeDelimiter('\n')) |line| {
        if (line.len == 0) continue;

        var p = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch |err| {
            std.log.warn("failed to parse json string: {}", .{err});
            try errorAnswer(out, null, Error{ .code = -32700, .message = "Parse error" });
            continue;
        };
        defer p.deinit();

        const obj = switch (p.value) {
            .object => |o| o,
            else => {
                std.log.warn("message is not an object", .{});
                try errorAnswer(out, null, Error{ .code = -32600, .message = "Invalid request: not a JSON object" });
                continue;
            },
        };

        // Don't reply to notifications (id missing or .null).
        var notification = false;
        const id = obj.get("id") orelse .null;
        if (id == .null) notification = true;

        const method_val = obj.get("method") orelse {
            std.log.warn("missing field `method`", .{});
            try errorAnswer(out, id, Error{ .code = -32600, .message = "Invalid request: missing method" });
            continue;
        };
        const method = switch (method_val) {
            .string => |m| m,
            else => {
                std.log.warn("method field is not a string", .{});
                try errorAnswer(out, id, Error{ .code = -32600, .message = "Invalid request: method is not a string" });
                continue;
            },
        };

        if (notification) continue;

        // TODO: handle
        try out.print("{s}: {f}", .{ method, std.json.fmt(id, .{}) });
        try out.writeByte('\n');
        try out.flush();
    }
}

test "serve" {
    var r: std.Io.Reader = .fixed(
        \\{banana
        \\42
        \\{}
        \\{"method": 42, "id": 1}
        \\{"method": "ciao", "id": 1}
        \\{"method": "pippo", "id": 2}
        \\{"method": "pluto", "id": "abc"}
    );
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try serve(std.testing.allocator, &r, &w);

    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid request: not a JSON object"}}
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid request: missing method"}}
        \\{"jsonrpc":"2.0","id":1,"error":{"code":-32600,"message":"Invalid request: method is not a string"}}
        \\ciao: 1
        \\pippo: 2
        \\pluto: "abc"
        \\
    , w.buffered());
}
