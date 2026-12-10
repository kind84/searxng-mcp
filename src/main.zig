pub fn main(init: std.process.Init) !void {
    var read_buf: [1 << 16]u8 = undefined; // 64 KiB
    var write_buf: [1 << 16]u8 = undefined; // 64 KiB
    var stdin = std.Io.File.stdin().reader(init.io, &read_buf);
    var stdout = std.Io.File.stdout().writer(init.io, &write_buf);

    const search_url = init.environ_map.get("SEARXNG_URL") orelse {
        std.log.err("Missing SEARXNG_URL env var", .{});
        return error.MissingSearxngUrl;
    };

    const default_lang: ?[]const u8 = blk: {
        if (init.environ_map.get("SEARXNG_LANGUAGE")) |lang| {
            if (lang.len == 0) break :blk null;
            if (!isValidLanguage(lang)) {
                std.log.err("Invalid SEARXNG_LANGUAGE: {s}", .{lang});
                return error.InvalidLanguage;
            }
            break :blk lang;
        } else break :blk null;
    };

    const search_uri = std.Uri.parse(search_url) catch |err| {
        std.log.err("Invalid SEARXNG_URL: {s}", .{search_url});
        return err;
    };
    if (!std.ascii.eqlIgnoreCase("http", search_uri.scheme) and !std.ascii.eqlIgnoreCase("https", search_uri.scheme)) {
        std.log.err("SEARXNG_URL scheme must be `http` or `https`", .{});
        return error.BadSearxngUriScheme;
    }
    if (search_uri.host == null or search_uri.host.?.isEmpty()) {
        std.log.err("Missing host value in SEARXNG_URL", .{});
        return error.MissingSearxngHost;
    }

    try serve(
        init.gpa,
        init.io,
        &stdin.interface,
        &stdout.interface,
        search_uri,
        search,
        default_lang,
    );
}

test {
    _ = @import("serve.zig");
    _ = @import("search.zig");
}

const std = @import("std");
const search = @import("./search.zig").search;
const serve = @import("./serve.zig").serve;
const isValidLanguage = @import("./serve.zig").isValidLanguage;
