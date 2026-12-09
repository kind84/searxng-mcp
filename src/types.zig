/// RPC methods.
pub const RpcMethod = enum {
    initialize,
    ping,
    @"tools/list",
    @"tools/call",
    @"notifications/initialized",
    @"notifications/cancelled",
};

/// Available input schema types.
pub const SchemaType = enum {
    integer,
    object,
    string,
};

/// Successful response to the `initialize` RPC method.
pub const InitializeResult = struct {
    protocolVersion: ?[]const u8 = null,
    capabilities: ?Capabilities = null,
    serverInfo: ?ServerInfo = null,
};

/// The capabilities exposed to the `initialize` RPC call.
pub const Capabilities = struct { tools: Tools };

pub const Tools = struct { listChanged: bool };

pub const ServerInfo = struct {
    name: []const u8,
    version: []const u8,
};

/// Successful response to the `tools/list` RPC method.
pub const ToolsListResult = struct { tools: []const Tool };

/// Tool definition returned by the `tools/list` response.
pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    inputSchema: InputSchema,
};

/// The schema a tool expects as input.
pub const InputSchema = struct {
    type: SchemaType = .object,
    properties: SchemaProperties,
    required: []const []const u8,
};

/// The properties of the tool input schema.
pub const SchemaProperties = struct {
    query: SchemaString,
    count: SchemaInteger,
    time_range: SchemaString,
    language: SchemaString,
    categories: SchemaString,
};

/// String type schema property.
pub const SchemaString = struct {
    type: SchemaType = .string,
    @"enum": ?[]const [:0]const u8 = null,
    description: []const u8,
};

/// Integer type schema property.
pub const SchemaInteger = struct {
    type: SchemaType = .integer,
    minimum: ?u8,
    maximum: ?u8,
    description: []const u8,
};

/// The `time_range` schema property possible values.
pub const TimeRange = enum { day, week, month, year };

/// The `categories` schema property possible values.
pub const Category = enum { general, news, it, science };

/// Successful response to the `tools/call` RPC method.
pub const ToolsCallResult = struct {
    content: ?[]const ContentBlock = null,
    isError: bool,
};

/// A block of content included in the `tools/call` response `content` field.
/// This server only ever answers with `text` type.
pub const ContentBlock = struct {
    type: []const u8 = "text",
    text: []const u8,
};

/// Error response.
pub const Error = struct {
    code: i64,
    message: []const u8,
};

/// Diagnostics collects info from an error.
pub const Diagnostics = struct {
    status_code: ?std.http.Status = null,
};

const std = @import("std");
