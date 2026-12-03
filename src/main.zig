const std = @import("std");

const default_version = "2025-11-25";
const server_info = ServerInfo{ .name = "searxng", .version = "0.1" };

/// RPC methods.
const RpcMethod = enum {
    initialize,
    ping,
    @"tools/list",
    @"tools/call",
    @"notifications/initialized",
    @"notifications/cancelled",
};

const SchemaType = enum {
    integer,
    object,
    string,
};

/// Successful response to the `initialize` RPC method.
const InitializeResult = struct {
    protocolVersion: ?[]const u8 = null,
    capabilities: ?Capabilities = null,
    serverInfo: ?ServerInfo = null,
};

/// Successful response to the `tools/list` RPC method.
const ToolsListResult = struct { tools: []const Tool };

const Capabilities = struct { tools: Tools };

const InputSchema = struct {
    type: SchemaType = .object,
    properties: SchemaProperties,
    required: []const []const u8,
};

const SchemaCount = struct {
    type: SchemaType = .integer,
    minimum: ?i64,
    maximum: ?i64,
    description: []const u8,
};

const SchemaProperties = struct {
    query: SchemaQuery,
    count: SchemaCount,
};

const SchemaQuery = struct {
    type: SchemaType = .string,
    description: []const u8,
};

const Tool = struct {
    name: []const u8,
    description: []const u8,
    inputSchema: InputSchema,
};

const Tools = struct { listChanged: bool };

const ServerInfo = struct {
    name: []const u8,
    version: []const u8,
};

/// Error response.
const Error = struct {
    code: i64,
    message: []const u8,
};

pub fn main(init: std.process.Init) !void {
    var read_buf: [1 << 16]u8 = undefined; // 64 KiB
    var write_buf: [1 << 16]u8 = undefined; // 64 KiB
    var stdin = std.Io.File.stdin().reader(init.io, &read_buf);
    var stdout = std.Io.File.stdout().writer(init.io, &write_buf);

    try serve(init.gpa, &stdin.interface, &stdout.interface);
}

fn serve(a: std.mem.Allocator, in: *std.Io.Reader, out: *std.Io.Writer) !void {
    while (true) {
        const maybe_line = in.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                std.log.warn("failed to read line too long", .{});
                try errorAnswer(out, null, Error{ .code = -32700, .message = "Parse error" });
                _ = in.discardDelimiterInclusive('\n') catch |discard_err| switch (discard_err) {
                    error.EndOfStream => return,
                    else => return discard_err,
                };
                continue;
            },
            else => return err,
        };

        const line = maybe_line orelse break; // done reading.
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
        switch (id) {
            .string, .integer => {},
            .null => notification = true,
            else => {
                std.log.warn("id has invalid type", .{});
                try errorAnswer(out, null, Error{ .code = -32600, .message = "Invalid request: invalid id" });
                continue;
            },
        }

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

        if (notification) {
            std.log.debug("notification: {s}", .{method});
            continue;
        }

        handleMethod(out, method, id, obj.get("params")) catch |err| switch (err) {
            error.UnknownMethod => {
                std.log.warn("method not found: {s}", .{method});
                try errorAnswer(out, id, Error{ .code = -32601, .message = "Method not found" });
                continue;
            },
            else => return err,
        };
    }
}

fn handleMethod(out: *std.Io.Writer, method: []const u8, id: std.json.Value, params_val: ?std.json.Value) !void {
    switch (std.meta.stringToEnum(RpcMethod, method) orelse return error.UnknownMethod) {
        .initialize => {
            try resultAnswer(InitializeResult, .{
                .protocolVersion = sw: switch (params_val orelse .null) {
                    .object => |o| if (o.get("protocolVersion")) |pv| {
                        switch (pv) {
                            .string => |s| break :sw s,
                            else => break :sw default_version,
                        }
                    } else default_version,
                    else => default_version,
                },
                .capabilities = .{ .tools = .{ .listChanged = false } },
                .serverInfo = server_info,
            }, id, out);
        },
        .ping => try resultAnswer(struct {}, .{}, id, out),
        .@"tools/list" => try resultAnswer(ToolsListResult, .{
            .tools = &[_]Tool{
                .{
                    .name = "search",
                    .description = "Search the web through the user's SearXNG server. Use it for recent events, software versions and documentation.",
                    .inputSchema = .{
                        .type = .object,
                        .properties = .{
                            .query = .{ .description = "Search terms for a web search engine. Use a few keywords, not a full sentence. Add a version number or a year when the answer depends on it." },
                            .count = .{ .minimum = 1, .maximum = 10, .description = "Number of results. Default 5." },
                        },
                        .required = &[_][]const u8{"query"},
                    },
                },
            },
        }, id, out),
        .@"tools/call" => return error.UnknownMethod,
        else => return error.UnknownMethod,
    }
}

fn resultAnswer(T: type, result: T, id: std.json.Value, out: *std.Io.Writer) !void {
    var j: std.json.Stringify = .{ .writer = out, .options = .{ .emit_null_optional_fields = false } };
    try j.write(struct {
        jsonrpc: []const u8,
        id: ?std.json.Value,
        result: T,
    }{
        .jsonrpc = "2.0",
        .id = id,
        .result = result,
    });
    try out.writeByte('\n');
    try out.flush();
}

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
}

test "serve" {
    var r: std.Io.Reader = .fixed(
        \\{banana
        \\42
        \\{}
        \\{"method": 42, "id": 1}
        \\{"method": "ciao", "id": 2}
        \\{"jsonrpc":"2.0","id":3,"method":"ping"}
        \\{"jsonrpc":"2.0","id":4,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
        \\{"jsonrpc":"2.0","id":5,"method":"initialize","params":{"protocolVersion": 42}}
        \\{"jsonrpc":"2.0","id":6,"method":"initialize"}
        \\{"jsonrpc":"2.0","id":7,"method":"tools/list"}
        \\{"jsonrpc":"2.0","id":8,"method":"tools/list", "params":{"cursor": "x"}}
        \\{"jsonrpc":"2.0","id":9,"method":"tools/call"}
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        \\{"jsonrpc":"2.0","method":"notifications/xyz"}
        \\{"jsonrpc":"2.0","id":"abc","method":"ping"}
        \\{"jsonrpc":"2.0","id":true,"method":"ping"}
    );
    var buf: [1 << 12]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try serve(std.testing.allocator, &r, &w);

    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid request: not a JSON object"}}
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid request: missing method"}}
        \\{"jsonrpc":"2.0","id":1,"error":{"code":-32600,"message":"Invalid request: method is not a string"}}
        \\{"jsonrpc":"2.0","id":2,"error":{"code":-32601,"message":"Method not found"}}
        \\{"jsonrpc":"2.0","id":3,"result":{}}
        \\{"jsonrpc":"2.0","id":4,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{"listChanged":false}},"serverInfo":{"name":"searxng","version":"0.1"}}}
        \\{"jsonrpc":"2.0","id":5,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{"listChanged":false}},"serverInfo":{"name":"searxng","version":"0.1"}}}
        \\{"jsonrpc":"2.0","id":6,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{"listChanged":false}},"serverInfo":{"name":"searxng","version":"0.1"}}}
        \\{"jsonrpc":"2.0","id":7,"result":{"tools":[{"name":"search","description":"Search the web through the user's SearXNG server. Use it for recent events, software versions and documentation.","inputSchema":{"type":"object","properties":{"query":{"type":"string","description":"Search terms for a web search engine. Use a few keywords, not a full sentence. Add a version number or a year when the answer depends on it."},"count":{"type":"integer","minimum":1,"maximum":10,"description":"Number of results. Default 5."}},"required":["query"]}}]}}
        \\{"jsonrpc":"2.0","id":8,"result":{"tools":[{"name":"search","description":"Search the web through the user's SearXNG server. Use it for recent events, software versions and documentation.","inputSchema":{"type":"object","properties":{"query":{"type":"string","description":"Search terms for a web search engine. Use a few keywords, not a full sentence. Add a version number or a year when the answer depends on it."},"count":{"type":"integer","minimum":1,"maximum":10,"description":"Number of results. Default 5."}},"required":["query"]}}]}}
        \\{"jsonrpc":"2.0","id":9,"error":{"code":-32601,"message":"Method not found"}}
        \\{"jsonrpc":"2.0","id":"abc","result":{}}
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid request: invalid id"}}
        \\
    , w.buffered());
}
