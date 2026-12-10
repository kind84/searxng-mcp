const log = std.log.scoped(.search);
const searxng = @embedFile("./testdata/searxng.json");
const timeout_s: i64 = 15;

const Race = union(enum) {
    fetch: std.http.Client.FetchError!std.http.Client.FetchResult,
    timeout: std.Io.Cancelable!void,
};

fn validCharFn(c: u8) bool {
    return switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => true,
        else => false,
    };
}

/// Query parameters to call `search`.
pub const QueryParams = struct {
    query: []const u8,
    time_range: ?types.TimeRange = null,
    language: ?[]const u8 = null,
    categories: ?types.Category = null,
};

pub fn search(
    a: std.mem.Allocator,
    io: std.Io,
    search_uri: std.Uri,
    params: QueryParams,
    count: u8,
    diagnostics: *types.Diagnostics,
) ![]const u8 {
    var http = std.http.Client{
        .allocator = a,
        .io = io,
    };
    defer http.deinit();

    var w: std.Io.Writer.Allocating = .init(a);
    defer w.deinit();

    const base_path = switch (search_uri.path) {
        .raw, .percent_encoded => |s| std.mem.trimEnd(u8, s, "/"),
    };
    const path = try a.print("{s}/search", .{base_path});
    defer a.free(path);

    const q = try buildQuery(a, params);
    defer a.free(q);

    var u = search_uri;
    u.path = .{ .percent_encoded = path };
    u.query = .{ .percent_encoded = q };

    var slots: [2]Race = undefined;
    var select: std.Io.Select(Race) = .init(io, &slots);
    defer select.cancelDiscard();

    try select.concurrent(.fetch, std.http.Client.fetch, .{
        &http,
        .{
            .location = .{ .uri = u },
            .method = .GET,
            .response_writer = &w.writer,
        },
    });
    try select.concurrent(.timeout, std.Io.Timeout.sleep, .{
        .{
            .duration = .{
                .raw = .fromSeconds(timeout_s),
                .clock = .awake,
            },
        },
        io,
    });

    const res = switch (try select.await()) {
        .fetch => |r_u| if (r_u) |r| r else |err| {
            log.warn("request failed with error: {}", .{err});
            return err;
        },
        .timeout => {
            log.warn("request failed with timeout ({d}s)", .{timeout_s});
            return error.Timeout;
        },
    };

    const res_str = try w.toOwnedSlice();
    defer a.free(res_str);

    if (res.status.class() != .success) {
        log.warn("request failed with status code {d}", .{res.status});
        diagnostics.status_code = res.status;
        return error.BadStatus;
    }

    return formatResponse(a, res_str, count);
}

fn buildQuery(a: std.mem.Allocator, params: QueryParams) ![]const u8 {
    var q: std.Io.Writer.Allocating = .init(a);
    defer q.deinit();

    try q.writer.writeAll("q=");

    try percentEncode(&q.writer, params.query);

    try q.writer.writeAll("&format=json");
    if (params.time_range) |tr| {
        try q.writer.print("&time_range={s}", .{@tagName(tr)});
    }
    if (params.language) |lang| {
        try q.writer.print("&language={s}", .{lang});
    }
    if (params.categories) |cat| {
        try q.writer.print("&categories={s}", .{@tagName(cat)});
    }
    return q.toOwnedSlice();
}

/// Query must be percent encoded by its own.
/// Passing it as raw would not escape valid url query characters like `?` and `&`.
fn percentEncode(w: *std.Io.Writer, query: []const u8) !void {
    try std.Uri.Component.percentEncode(w, query, validCharFn);
}

/// Response is formatted as plain text with this format:
///
/// 1. title
/// url
/// content
///
/// 2. title
/// url
/// content
///
/// ...
///
fn formatResponse(a: std.mem.Allocator, res_str: []const u8, count: u8) ![]const u8 {
    var body = std.json.parseFromSlice(std.json.Value, a, res_str, .{}) catch |err| {
        log.warn("failed parsing search results to json: {}", .{err});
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

test "formatResponse" {
    std.testing.log_level = .err;

    // Real searxng response.
    try testFormatResponse(searxng, 3,
        \\1. SearXNG
        \\https://priv.au/
        \\🇦🇺 Powered by SearXNG - 2026.12.3+44427d4a8 — a privacy-respecting, open metasearch engine Source code | Issue tracker | …Read more
        \\
        \\2. GitHub - searxng/searxng: SearXNG is a free internet metasearch …
        \\https://github.com/searxng/searxng
        \\Setup To install SearXNG, see Installation guide. To fine-tune SearXNG, see Configuration guide. Further information on how-to can …Read more
        \\
        \\3. Installation container - SearXNG Documentation (2026.12.1+21ec6283b)
        \\https://docs.searxng.org/admin/installation-docker.html
        \\... note, custom container images are not officially supported):. $ git ... If using Valkey features like bot protection (limiter), you will need to update
    ++ "\u{a0}...\n\n" ++
        \\
    );
    // Asking for more restults than returned gives max returned.
    try testFormatResponse(
        \\{
        \\  "query": "searxng release notes",
        \\  "results": [
        \\      {
        \\          "url": "https://test1.com",
        \\          "title": "Test 1",
        \\          "content": "This is a test pt.1"
        \\      },
        \\      {
        \\          "url": "https://test2.com",
        \\          "title": "Test 2",
        \\          "content": "This is a test pt.2"
        \\      }
        \\  ]
        \\}
    , 5,
        \\1. Test 1
        \\https://test1.com
        \\This is a test pt.1
        \\
        \\2. Test 2
        \\https://test2.com
        \\This is a test pt.2
        \\
        \\
    );
    // No results error.
    try testFormatResponse(
        \\{
        \\  "query": "searxng release notes",
        \\  "results": []
        \\}
    , 5, error.NoResults);
    // No content parsed as empty.
    try testFormatResponse(
        \\{
        \\  "query": "searxng release notes",
        \\  "results": [
        \\      {
        \\          "url": "https://test1.com",
        \\          "title": "Test 1"
        \\      }
        \\  ]
        \\}
    , 5,
        \\1. Test 1
        \\https://test1.com
        \\
        \\
        \\
    );
    try testFormatResponse("{\"query\":\"\"}", 5, error.MissingResults);
    try testFormatResponse("{\"query\":\"\",\"results\":42}", 5, error.InvalidResults);
    try testFormatResponse("[]", 5, error.InvalidResponse);
    try testFormatResponse("{bad", 5, error.ParseHttpBody);
}

fn testFormatResponse(in: []const u8, count: u8, expected_u: anyerror![]const u8) !void {
    var a = std.testing.allocator;
    if (expected_u) |expected| {
        const actual = try formatResponse(a, in, count);
        defer a.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    } else |expected_err| {
        const actual = formatResponse(a, in, count);
        try std.testing.expectError(expected_err, actual);
    }
}

test "percentEncode" {
    const a = std.testing.allocator;
    const q = "?q=query-with_unreserved.characters~&format=json, #fragment, 100%, c++ 20, AT&T, città";
    const expected = "%3Fq%3Dquery-with_unreserved.characters~%26format%3Djson%2C%20%23fragment%2C%20100%25%2C%20c%2B%2B%2020%2C%20AT%26T%2C%20citt%C3%A0";
    var buf: std.Io.Writer.Allocating = .init(a);
    defer buf.deinit();
    try percentEncode(&buf.writer, q);
    const actual = buf.written();
    try std.testing.expectEqualStrings(expected, actual);
}

test "buildQuery" {
    const a = std.testing.allocator;
    try testBuildQuery(a, .{ .query = "my query" }, "q=my%20query&format=json");
    try testBuildQuery(
        a,
        .{ .query = "my query", .time_range = .day, .language = "cr", .categories = .it },
        "q=my%20query&format=json&time_range=day&language=cr&categories=it",
    );
    try testBuildQuery(
        a,
        .{ .query = "my query", .language = "cr" },
        "q=my%20query&format=json&language=cr",
    );
}

fn testBuildQuery(a: std.mem.Allocator, params: QueryParams, expected: []const u8) !void {
    const actual = try buildQuery(a, params);
    defer a.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

const std = @import("std");
const types = @import("./types.zig");
