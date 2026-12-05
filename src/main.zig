const std = @import("std");

const default_protocol_version = "2025-11-25";
const default_count = 5;
const server_info = ServerInfo{ .name = "searxng", .version = "0.1" };

const searchFunc = *const fn (a: std.mem.Allocator, io: std.Io, query: []const u8, count: u8) anyerror![]const u8;

/// RPC methods.
const RpcMethod = enum {
    initialize,
    ping,
    @"tools/list",
    @"tools/call",
    @"notifications/initialized",
    @"notifications/cancelled",
};

/// Available input schema types.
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

/// The capabilities exposed to the `initialize` RPC call.
const Capabilities = struct { tools: Tools };

const Tools = struct { listChanged: bool };

const ServerInfo = struct {
    name: []const u8,
    version: []const u8,
};

/// Successful response to the `tools/list` RPC method.
const ToolsListResult = struct { tools: []const Tool };

/// Tool definition returned by the `tools/list` response.
const Tool = struct {
    name: []const u8,
    description: []const u8,
    inputSchema: InputSchema,
};

/// The schema a tool expects as input.
const InputSchema = struct {
    type: SchemaType = .object,
    properties: SchemaProperties,
    required: []const []const u8,
};

/// The properties of the tool input schema.
const SchemaProperties = struct {
    query: SchemaQuery,
    count: SchemaCount,
};

/// Query property schema.
const SchemaQuery = struct {
    type: SchemaType = .string,
    description: []const u8,
};

/// Count property schema.
const SchemaCount = struct {
    type: SchemaType = .integer,
    minimum: ?u8,
    maximum: ?u8,
    description: []const u8,
};

/// Successful response to the `tools/call` RPC method.
const ToolsCallResult = struct {
    content: ?[]const ContentBlock = null,
    isError: bool,
};

/// A block of content included in the `tools/call` response `content` field.
/// This server only ever answers with `text` type.
const ContentBlock = struct {
    type: []const u8 = "text",
    text: []const u8,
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

    try serve(init.gpa, init.io, &stdin.interface, &stdout.interface, search);
}

fn serve(a: std.mem.Allocator, io: std.Io, in: *std.Io.Reader, out: *std.Io.Writer, sFn: searchFunc) !void {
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

        var req = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch |err| {
            std.log.warn("failed to parse json string: {}", .{err});
            try errorAnswer(out, null, Error{ .code = -32700, .message = "Parse error" });
            continue;
        };
        defer req.deinit();

        const obj = switch (req.value) {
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

        handle(a, io, out, method, id, obj.get("params"), sFn) catch |err| switch (err) {
            error.InvalidParams => {
                std.log.warn("invalid params: {}", .{err});
                try errorAnswer(out, id, Error{ .code = -32602, .message = "Invalid params" });
                continue;
            },
            error.UnknownMethod => {
                std.log.warn("method not found: {s}", .{method});
                try errorAnswer(out, id, Error{ .code = -32601, .message = "Method not found" });
                continue;
            },
            error.UnknownTool => {
                const tool = obj.get("params").?.object.get("name").?.string;
                std.log.warn("tool not found: {s}", .{tool});
                const msg = try a.print("Unknown tool: {s}", .{tool});
                defer a.free(msg);
                try errorAnswer(out, id, Error{ .code = -32602, .message = msg });
                continue;
            },
            else => return err,
        };
    }
}

fn handle(
    a: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    method: []const u8,
    id: std.json.Value,
    params_val: ?std.json.Value,
    searchFn: searchFunc,
) !void {
    switch (std.meta.stringToEnum(RpcMethod, method) orelse return error.UnknownMethod) {
        .initialize => {
            try resultAnswer(InitializeResult, .{
                .protocolVersion = sw: switch (params_val orelse .null) {
                    .object => |o| if (o.get("protocolVersion")) |pv| {
                        switch (pv) {
                            .string => |s| break :sw s,
                            else => break :sw default_protocol_version,
                        }
                    } else default_protocol_version,
                    else => default_protocol_version,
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
        .@"tools/call" => {
            const params = switch (params_val orelse .null) {
                .object => |o| o,
                else => return error.InvalidParams,
            };

            switch (params.get("name") orelse return error.InvalidParams) {
                .string => |s| {
                    if (!std.mem.eql(u8, "search", s)) return error.UnknownTool;
                },
                else => return error.InvalidParams,
            }

            // TODO: send `content` also when .isError = true
            const args = switch (params.get("arguments") orelse {
                try resultAnswer(ToolsCallResult, .{ .isError = true }, id, out);
                return;
            }) {
                .object => |o| o,
                else => {
                    try resultAnswer(ToolsCallResult, .{ .isError = true }, id, out);
                    return;
                },
            };
            const query = sw: switch (args.get("query") orelse {
                try resultAnswer(ToolsCallResult, .{ .isError = true }, id, out);
                return;
            }) {
                .string => |s| {
                    if (s.len == 0) {
                        try resultAnswer(ToolsCallResult, .{ .isError = true }, id, out);
                        return;
                    }
                    break :sw s;
                },
                else => {
                    try resultAnswer(ToolsCallResult, .{ .isError = true }, id, out);
                    return;
                },
            };
            const count: u8 = sw: switch (args.get("count") orelse .null) {
                .integer => |i| {
                    if (i < 1 or i > 10) {
                        try resultAnswer(ToolsCallResult, .{ .isError = true }, id, out);
                        return;
                    }
                    break :sw @intCast(i);
                },
                .null => default_count,
                else => {
                    try resultAnswer(ToolsCallResult, .{ .isError = true }, id, out);
                    return;
                },
            };

            const result = searchFn(a, io, query, count) catch |err| switch (err) {
                error.NoResults => {
                    const msg = try a.print("No results for: {s}", .{query});
                    defer a.free(msg);
                    try resultAnswer(ToolsCallResult, .{
                        .content = &[_]ContentBlock{.{ .text = msg }},
                        .isError = false,
                    }, id, out);
                    return;
                },
                else => {
                    const msg = try a.print("SearXNG request failed: {s}", .{@errorName(err)});
                    defer a.free(msg);
                    try resultAnswer(ToolsCallResult, .{
                        .content = &[_]ContentBlock{.{ .text = msg }},
                        .isError = true,
                    }, id, out);
                    return;
                },
            };
            defer a.free(result);

            try resultAnswer(ToolsCallResult, .{
                .content = &[_]ContentBlock{.{ .text = result }},
                .isError = false,
            }, id, out);
        },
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

fn validCharFn(c: u8) bool {
    return switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => true,
        else => false,
    };
}

fn search(a: std.mem.Allocator, io: std.Io, query: []const u8, count: u8) ![]const u8 {
    var http = std.http.Client{
        .allocator = a,
        .io = io,
    };
    defer http.deinit();

    var w: std.Io.Writer.Allocating = .init(a);
    defer w.deinit();

    var buf: std.Io.Writer.Allocating = .init(a);
    defer buf.deinit();
    try std.Uri.Component.percentEncode(&buf.writer, query, validCharFn);

    var u = try std.Uri.parse("http://192.168.1.7:8888/search");
    const q = try a.print("q={s}&format=json", .{buf.written()});
    defer a.free(q);

    u.query = .{ .percent_encoded = q };

    const res = try http.fetch(.{
        .location = .{ .uri = u },
        .method = std.http.Method.GET,
        .response_writer = &w.writer,
    });

    const res_str = try w.toOwnedSlice();
    defer a.free(res_str);

    if (res.status.class() != .success) {
        std.log.warn("request failed with status code {d}", .{res.status});
        return error.BadStatus;
    }

    var body = std.json.parseFromSlice(std.json.Value, a, res_str, .{}) catch |err| {
        std.log.warn("failed parsing search results to json: {}", .{err});
        return error.ParseHttpBody;
    };
    defer body.deinit();

    switch (body.value) {
        .object => |obj| {
            if (obj.get("results")) |results_val| {
                switch (results_val) {
                    .array => |arr| {
                        const cap = @min(count, arr.items.len);
                        var list: std.ArrayList(u8) = .empty;
                        defer list.deinit(a);

                        if (arr.items.len == 0) {
                            return error.NoResults;
                        }

                        for (arr.items[0..cap], 1..cap + 1) |item, i| {
                            const result = switch (item) {
                                .object => |o| o,
                                else => continue,
                            };
                            const title = switch (result.get("title") orelse .null) {
                                .string => |s| s,
                                else => "",
                            };
                            const url = switch (result.get("url") orelse .null) {
                                .string => |s| s,
                                else => "",
                            };
                            const content = switch (result.get("content") orelse .null) {
                                .string => |s| s,
                                else => "",
                            };

                            try list.print(
                                a,
                                "{d}. {s}\n{s}\n{s}\n\n",
                                .{ i, title, url, content },
                            );
                        }

                        return list.toOwnedSlice(a);
                    },
                    else => return error.InvalidResults,
                }
            } else return error.MissingResults;
        },
        else => return error.InvalidResponse,
    }
}

fn mockSearch(a: std.mem.Allocator, _: std.Io, query: []const u8, count: u8) ![]const u8 {
    return a.print("{s}: {d}", .{ query, count });
}

fn failingSearch(_: std.mem.Allocator, _: std.Io, _: []const u8, _: u8) ![]const u8 {
    return error.Bad;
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
        \\{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"search","arguments":{"query":"searxng release notes","count":3}}}
        \\{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"search","arguments":{}}}
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        \\{"jsonrpc":"2.0","method":"notifications/xyz"}
        \\{"jsonrpc":"2.0","id":"abc","method":"ping"}
        \\{"jsonrpc":"2.0","id":true,"method":"ping"}
    );
    var buf: [1 << 12]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try serve(std.testing.allocator, std.testing.io, &r, &w, mockSearch);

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
        \\{"jsonrpc":"2.0","id":9,"result":{"content":[{"type":"text","text":"searxng release notes: 3"}],"isError":false}}
        \\{"jsonrpc":"2.0","id":10,"result":{"isError":true}}
        \\{"jsonrpc":"2.0","id":"abc","result":{}}
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid request: invalid id"}}
        \\
    , w.buffered());
}

test "serve, search failure" {
    var r: std.Io.Reader = .fixed(
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search","arguments":{"query":"searxng release notes","count":3}}}
    );
    var buf: [1 << 12]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try serve(std.testing.allocator, std.testing.io, &r, &w, failingSearch);

    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"SearXNG request failed: Bad"}],"isError":true}}
        \\
    , w.buffered());
}
