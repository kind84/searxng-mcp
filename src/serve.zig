const log = std.log.scoped(.serve);

const default_protocol_version = "2025-11-25";
const default_count = 5;
const server_info = types.ServerInfo{ .name = "searxng", .version = "0.1" };

const searchFunc = *const fn (
    a: std.mem.Allocator,
    io: std.Io,
    search_uri: std.Uri,
    params: QueryParams,
    count: u8,
    diagnostics: *types.Diagnostics,
) anyerror![]const u8;

pub fn serve(
    a: std.mem.Allocator,
    io: std.Io,
    in: *std.Io.Reader,
    out: *std.Io.Writer,
    search_uri: std.Uri,
    searchFn: searchFunc,
    default_lang: ?[]const u8,
) !void {
    while (true) {
        const maybe_line = in.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                log.warn("failed to read line too long", .{});
                try errorAnswer(out, null, types.Error{ .code = -32700, .message = "Parse error" });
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
            log.warn("failed to parse json string: {}", .{err});
            try errorAnswer(out, null, types.Error{ .code = -32700, .message = "Parse error" });
            continue;
        };
        defer req.deinit();

        const obj = switch (req.value) {
            .object => |o| o,
            else => {
                log.warn("message is not an object", .{});
                try errorAnswer(out, null, types.Error{ .code = -32600, .message = "Invalid request: not a JSON object" });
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
                log.warn("id has invalid type", .{});
                try errorAnswer(out, null, types.Error{ .code = -32600, .message = "Invalid request: invalid id" });
                continue;
            },
        }

        const method_val = obj.get("method") orelse {
            log.warn("missing field `method`", .{});
            try errorAnswer(out, id, types.Error{ .code = -32600, .message = "Invalid request: missing method" });
            continue;
        };
        const method = switch (method_val) {
            .string => |m| m,
            else => {
                log.warn("method field is not a string", .{});
                try errorAnswer(out, id, types.Error{ .code = -32600, .message = "Invalid request: method is not a string" });
                continue;
            },
        };

        if (notification) {
            log.debug("notification: {s}", .{method});
            continue;
        }

        handleRpcMethod(
            a,
            io,
            out,
            method,
            id,
            obj.get("params"),
            search_uri,
            searchFn,
            default_lang,
        ) catch |err| switch (err) {
            error.InvalidParams => {
                log.warn("invalid params: {}", .{err});
                try errorAnswer(out, id, types.Error{ .code = -32602, .message = "Invalid params" });
                continue;
            },
            error.UnknownMethod => {
                log.warn("method not found: {s}", .{method});
                try errorAnswer(out, id, types.Error{ .code = -32601, .message = "Method not found" });
                continue;
            },
            error.UnknownTool => {
                const tool = obj.get("params").?.object.get("name").?.string;
                log.warn("tool not found: {s}", .{tool});
                const msg = try a.print("Unknown tool: {s}", .{tool});
                defer a.free(msg);
                try errorAnswer(out, id, types.Error{ .code = -32602, .message = msg });
                continue;
            },
            else => return err,
        };
    }
}

fn handleRpcMethod(
    a: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    method: []const u8,
    id: std.json.Value,
    params: ?std.json.Value,
    search_uri: std.Uri,
    searchFn: searchFunc,
    default_lang: ?[]const u8,
) !void {
    switch (std.meta.stringToEnum(types.RpcMethod, method) orelse return error.UnknownMethod) {
        .initialize => try initialize(params, id, out),
        .ping => try resultAnswer(struct {}, .{}, id, out),
        .@"tools/list" => try toolsList(id, out),
        .@"tools/call" => try toolsCall(a, io, params, id, out, search_uri, searchFn, default_lang),
        else => return error.UnknownMethod,
    }
}

fn initialize(params: ?std.json.Value, id: std.json.Value, out: *std.Io.Writer) !void {
    try resultAnswer(types.InitializeResult, .{
        .protocolVersion = sw: switch (params orelse .null) {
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
}

fn toolsList(id: std.json.Value, out: *std.Io.Writer) !void {
    try resultAnswer(types.ToolsListResult, .{
        .tools = &[_]types.Tool{
            .{
                .name = "search",
                .description = "Search the web through the user's SearXNG server. Use it for recent events, software versions and documentation.",
                .inputSchema = .{
                    .type = .object,
                    .properties = .{
                        .query = .{
                            .description = "Search terms for a web search engine. Use a few keywords, not a full sentence. Add a version number or a year when the answer depends on it.",
                        },
                        .count = .{
                            .minimum = 1,
                            .maximum = 10,
                            .description = "Number of results. Default 5.",
                        },
                        .time_range = .{
                            .@"enum" = std.meta.fieldNames(types.TimeRange),
                            .description = "Only return results from this period. Use it only for news or events. Don't use it to find the latest version of something, because that release can be older than the period.",
                        },
                        .language = .{
                            .description = "Language code of the results, for example en or it. Omit it to use the default language.",
                        },
                        .categories = .{
                            .@"enum" = std.meta.fieldNames(types.Category),
                            .description = "Search category, one value. Default general. Use `news` for current events. Use `it` only to find code, packages or programming answers.",
                        },
                    },
                    .required = &[_][]const u8{"query"},
                },
            },
        },
    }, id, out);
}

fn toolsCall(
    a: std.mem.Allocator,
    io: std.Io,
    params_val: ?std.json.Value,
    id: std.json.Value,
    out: *std.Io.Writer,
    search_uri: std.Uri,
    searchFn: searchFunc,
    default_lang: ?[]const u8,
) !void {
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

    const args = switch (params.get("arguments") orelse {
        try resultAnswer(types.ToolsCallResult, .{
            .content = &[_]types.ContentBlock{.{ .text = "Missing arguments" }},
            .isError = true,
        }, id, out);
        return;
    }) {
        .object => |o| o,
        else => {
            try resultAnswer(types.ToolsCallResult, .{
                .content = &[_]types.ContentBlock{.{ .text = "Invalid arguments" }},
                .isError = true,
            }, id, out);
            return;
        },
    };

    const query = sw: switch (args.get("query") orelse {
        try resultAnswer(types.ToolsCallResult, .{
            .content = &[_]types.ContentBlock{.{ .text = "Missing query" }},
            .isError = true,
        }, id, out);
        return;
    }) {
        .string => |s| {
            if (s.len == 0) {
                try resultAnswer(types.ToolsCallResult, .{
                    .content = &[_]types.ContentBlock{.{ .text = "Empty query" }},
                    .isError = true,
                }, id, out);
                return;
            }
            break :sw s;
        },
        else => {
            try resultAnswer(types.ToolsCallResult, .{
                .content = &[_]types.ContentBlock{.{ .text = "Invalid query, must be a string" }},
                .isError = true,
            }, id, out);
            return;
        },
    };

    const count: u8 = sw: switch (args.get("count") orelse .null) {
        .integer => |i| {
            if (i < 1 or i > 10) {
                try resultAnswer(types.ToolsCallResult, .{
                    .content = &[_]types.ContentBlock{.{ .text = "Invalid count, must be between 1 and 10" }},
                    .isError = true,
                }, id, out);
                return;
            }
            break :sw @intCast(i);
        },
        .null => default_count,
        else => {
            try resultAnswer(types.ToolsCallResult, .{
                .content = &[_]types.ContentBlock{.{ .text = "Invalid count, must be an integer between 1 and 10" }},
                .isError = true,
            }, id, out);
            return;
        },
    };

    const time_range = enumArg(types.TimeRange, a, args, "time_range", id, out) catch |err| switch (err) {
        error.EnumArg => return,
        else => return err,
    };

    const language: ?[]const u8 = sw: switch (args.get("language") orelse .null) {
        .string => |s| {
            if (s.len == 0) break :sw default_lang;
            if (!isValidLanguage(s)) {
                try resultAnswer(types.ToolsCallResult, .{
                    .content = &[_]types.ContentBlock{.{ .text = "Invalid language, accepted characters are a-zA-Z and `-`. 7 chars max" }},
                    .isError = true,
                }, id, out);
                return;
            }
            break :sw s;
        },
        .null => default_lang,
        else => {
            try resultAnswer(types.ToolsCallResult, .{
                .content = &[_]types.ContentBlock{.{ .text = "Invalid language type, must be a string" }},
                .isError = true,
            }, id, out);
            return;
        },
    };

    const categories = enumArg(types.Category, a, args, "categories", id, out) catch |err| switch (err) {
        error.EnumArg => return,
        else => return err,
    };

    const query_params = QueryParams{
        .query = query,
        .time_range = time_range,
        .language = language,
        .categories = categories,
    };
    var diagnostics = Diagnostics{};

    const result = searchFn(a, io, search_uri, query_params, count, &diagnostics) catch |err| switch (err) {
        error.NoResults => {
            const msg = try a.print("No results for: {s}", .{query});
            defer a.free(msg);
            try resultAnswer(types.ToolsCallResult, .{
                .content = &[_]types.ContentBlock{.{ .text = msg }},
                .isError = false,
            }, id, out);
            return;
        },
        error.BadStatus => {
            const msg = try a.print(
                "SearXNG request returned status code {d}: {s}",
                .{
                    @backingInt(diagnostics.status_code.?),
                    diagnostics.status_code.?.phrase() orelse "Unknown",
                },
            );
            defer a.free(msg);
            try resultAnswer(types.ToolsCallResult, .{
                .content = &[_]types.ContentBlock{.{ .text = msg }},
                .isError = true,
            }, id, out);
            return;
        },
        else => {
            const msg = try a.print("SearXNG request failed: {s}", .{@errorName(err)});
            defer a.free(msg);
            try resultAnswer(types.ToolsCallResult, .{
                .content = &[_]types.ContentBlock{.{ .text = msg }},
                .isError = true,
            }, id, out);
            return;
        },
    };
    defer a.free(result);

    try resultAnswer(types.ToolsCallResult, .{
        .content = &[_]types.ContentBlock{.{ .text = result }},
        .isError = false,
    }, id, out);
}

fn enumArg(comptime T: type, a: std.mem.Allocator, args: std.json.ObjectMap, key: []const u8, id: std.json.Value, out: *std.Io.Writer) !?T {
    return switch (args.get(key) orelse .null) {
        .string => |s| std.meta.stringToEnum(T, s) orelse {
            const msg = try a.print("Invalid {s}, see the enum in the tool schema", .{key});
            defer a.free(msg);
            try resultAnswer(types.ToolsCallResult, .{
                .content = &[_]types.ContentBlock{.{ .text = msg }},
                .isError = true,
            }, id, out);
            return error.EnumArg;
        },
        .null => null,
        else => {
            const msg = try a.print("Invalid {s} type, must be a string", .{key});
            defer a.free(msg);
            try resultAnswer(types.ToolsCallResult, .{
                .content = &[_]types.ContentBlock{.{ .text = msg }},
                .isError = true,
            }, id, out);
            return error.EnumArg;
        },
    };
}

fn resultAnswer(comptime T: type, result: T, id: std.json.Value, out: *std.Io.Writer) !void {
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

fn errorAnswer(out: *std.Io.Writer, id: ?std.json.Value, err: types.Error) !void {
    var j: std.json.Stringify = .{ .writer = out };
    try j.write(struct {
        jsonrpc: []const u8,
        id: ?std.json.Value,
        @"error": types.Error,
    }{
        .jsonrpc = "2.0",
        .id = id,
        .@"error" = err,
    });
    try out.writeByte('\n');
    try out.flush();
}

fn isValidLangChar(char: u8) bool {
    return switch (char) {
        'A'...'Z', 'a'...'z', '-' => true,
        else => false,
    };
}

pub fn isValidLanguage(lang: []const u8) bool {
    if (lang.len > 7) return false;
    for (lang) |char| {
        if (!isValidLangChar(char)) return false;
    }
    return true;
}

pub fn mockSearch(a: std.mem.Allocator, _: std.Io, _: std.Uri, params: QueryParams, count: u8, _: *Diagnostics) ![]const u8 {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(a);
    try list.print(a, "query: {s}, count: {d}\n", .{ params.query, count });
    if (params.time_range) |tr| {
        try list.print(a, "time_range: {s}\n", .{@tagName(tr)});
    }
    if (params.language) |lang| {
        try list.print(a, "language: {s}\n", .{lang});
    }
    if (params.categories) |cat| {
        try list.print(a, "categories: {s}\n", .{@tagName(cat)});
    }
    return list.toOwnedSlice(a);
}

pub fn failingSearch(_: std.mem.Allocator, _: std.Io, _: std.Uri, _: QueryParams, _: u8, _: *Diagnostics) ![]const u8 {
    return error.Boom;
}

pub fn badStatusSearch(_: std.mem.Allocator, _: std.Io, _: std.Uri, _: QueryParams, _: u8, d: *Diagnostics) ![]const u8 {
    d.status_code = .teapot;
    return error.BadStatus;
}

test "serve" {
    std.testing.log_level = .err;
    const foo_uri = std.Uri{ .scheme = "foo" };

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
        \\{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"search","arguments":{"query":"searxng release notes","count":3, "time_range": "day", "language": "cr", "categories": "it"}}}
        \\{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"search","arguments":{"query":"searxng release notes","count":3, "time_range": "day", "language": "", "categories": "it"}}}
        \\{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"search","arguments":{}}}
        \\{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"search","arguments":{"query":"searxng release notes","count":3, "time_range": 42, "language": "cr", "categories": "it"}}}
        \\{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"search","arguments":{"query":"searxng release notes","count":3, "time_range": "decade", "language": "cr", "categories": "it"}}}
        \\{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"search","arguments":{"query":"searxng release notes","count":3, "time_range": "day", "language": 42, "categories": "it"}}}
        \\{"jsonrpc":"2.0","id":15,"method":"tools/call","params":{"name":"search","arguments":{"query":"searxng release notes","count":3, "time_range": "day", "language": "cr!", "categories": "it"}}}
        \\{"jsonrpc":"2.0","id":16,"method":"tools/call","params":{"name":"search","arguments":{"query":"searxng release notes","count":3, "time_range": "day", "language": "cr", "categories": 42}}}
        \\{"jsonrpc":"2.0","id":17,"method":"tools/call","params":{"name":"search","arguments":{"query":"searxng release notes","count":3, "time_range": "day", "language": "cr", "categories": "soap-opera"}}}
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        \\{"jsonrpc":"2.0","method":"notifications/xyz"}
        \\{"jsonrpc":"2.0","id":"abc","method":"ping"}
        \\{"jsonrpc":"2.0","id":true,"method":"ping"}
    );
    var buf: [1 << 13]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try serve(std.testing.allocator, std.testing.io, &r, &w, foo_uri, mockSearch, null);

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
        \\{"jsonrpc":"2.0","id":7,"result":{"tools":[{"name":"search","description":"Search the web through the user's SearXNG server. Use it for recent events, software versions and documentation.","inputSchema":{"type":"object","properties":{"query":{"type":"string","description":"Search terms for a web search engine. Use a few keywords, not a full sentence. Add a version number or a year when the answer depends on it."},"count":{"type":"integer","minimum":1,"maximum":10,"description":"Number of results. Default 5."},"time_range":{"type":"string","enum":["day","week","month","year"],"description":"Only return results from this period. Use it only for news or events. Don't use it to find the latest version of something, because that release can be older than the period."},"language":{"type":"string","description":"Language code of the results, for example en or it. Omit it to use the default language."},"categories":{"type":"string","enum":["general","news","it","science"],"description":"Search category, one value. Default general. Use `news` for current events. Use `it` only to find code, packages or programming answers."}},"required":["query"]}}]}}
        \\{"jsonrpc":"2.0","id":8,"result":{"tools":[{"name":"search","description":"Search the web through the user's SearXNG server. Use it for recent events, software versions and documentation.","inputSchema":{"type":"object","properties":{"query":{"type":"string","description":"Search terms for a web search engine. Use a few keywords, not a full sentence. Add a version number or a year when the answer depends on it."},"count":{"type":"integer","minimum":1,"maximum":10,"description":"Number of results. Default 5."},"time_range":{"type":"string","enum":["day","week","month","year"],"description":"Only return results from this period. Use it only for news or events. Don't use it to find the latest version of something, because that release can be older than the period."},"language":{"type":"string","description":"Language code of the results, for example en or it. Omit it to use the default language."},"categories":{"type":"string","enum":["general","news","it","science"],"description":"Search category, one value. Default general. Use `news` for current events. Use `it` only to find code, packages or programming answers."}},"required":["query"]}}]}}
        \\{"jsonrpc":"2.0","id":9,"result":{"content":[{"type":"text","text":"query: searxng release notes, count: 3\ntime_range: day\nlanguage: cr\ncategories: it\n"}],"isError":false}}
        \\{"jsonrpc":"2.0","id":10,"result":{"content":[{"type":"text","text":"query: searxng release notes, count: 3\ntime_range: day\ncategories: it\n"}],"isError":false}}
        \\{"jsonrpc":"2.0","id":11,"result":{"content":[{"type":"text","text":"Missing query"}],"isError":true}}
        \\{"jsonrpc":"2.0","id":12,"result":{"content":[{"type":"text","text":"Invalid time_range type, must be a string"}],"isError":true}}
        \\{"jsonrpc":"2.0","id":13,"result":{"content":[{"type":"text","text":"Invalid time_range, see the enum in the tool schema"}],"isError":true}}
        \\{"jsonrpc":"2.0","id":14,"result":{"content":[{"type":"text","text":"Invalid language type, must be a string"}],"isError":true}}
        \\{"jsonrpc":"2.0","id":15,"result":{"content":[{"type":"text","text":"Invalid language, accepted characters are a-zA-Z and `-`. 7 chars max"}],"isError":true}}
        \\{"jsonrpc":"2.0","id":16,"result":{"content":[{"type":"text","text":"Invalid categories type, must be a string"}],"isError":true}}
        \\{"jsonrpc":"2.0","id":17,"result":{"content":[{"type":"text","text":"Invalid categories, see the enum in the tool schema"}],"isError":true}}
        \\{"jsonrpc":"2.0","id":"abc","result":{}}
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid request: invalid id"}}
        \\
    , w.buffered());
}

test "serve, default language" {
    std.testing.log_level = .err;
    const foo_uri = std.Uri{ .scheme = "foo" };

    var r: std.Io.Reader = .fixed(
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search","arguments":{"query":"searxng release notes"}}}
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search","arguments":{"query":"searxng release notes", "language": "it"}}}
    );

    var buf: [1 << 13]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try serve(std.testing.allocator, std.testing.io, &r, &w, foo_uri, mockSearch, "en");

    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"query: searxng release notes, count: 5\nlanguage: en\n"}],"isError":false}}
        \\{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"query: searxng release notes, count: 5\nlanguage: it\n"}],"isError":false}}
        \\
    , w.buffered());
}

test "serve, search failure" {
    const foo_uri = std.Uri{ .scheme = "foo" };
    var r: std.Io.Reader = .fixed(
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search","arguments":{"query":"searxng release notes","count":3}}}
    );
    var buf: [1 << 12]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try serve(std.testing.allocator, std.testing.io, &r, &w, foo_uri, failingSearch, "en");

    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"SearXNG request failed: Boom"}],"isError":true}}
        \\
    , w.buffered());
}

test "serve, search bad status code" {
    const foo_uri = std.Uri{ .scheme = "foo" };
    var r: std.Io.Reader = .fixed(
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search","arguments":{"query":"searxng release notes","count":3}}}
    );
    var buf: [1 << 12]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try serve(std.testing.allocator, std.testing.io, &r, &w, foo_uri, badStatusSearch, "en");

    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"SearXNG request returned status code 418: I'm a teapot"}],"isError":true}}
        \\
    , w.buffered());
}

test "isValidLanguage" {
    try testIsValidLanguage("cr", true);
    try testIsValidLanguage("en-US", true);
    try testIsValidLanguage("en!", false);
    try testIsValidLanguage("american-english", false);
}

fn testIsValidLanguage(lang: []const u8, expected: bool) !void {
    const actual = isValidLanguage(lang);
    try std.testing.expectEqual(expected, actual);
}

const std = @import("std");
const builtin = @import("builtin");
const types = @import("./types.zig");
const Diagnostics = types.Diagnostics;
const QueryParams = @import("./search.zig").QueryParams;
