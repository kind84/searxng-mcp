# searxng-mcp

### MCP server for [SearXNG](https://github.com/searxng/searxng)

### Requirements
**Zig** minimum version `0.18.0-dev.1005+75d48dfff`

### Installation
```
$ zig build -Doptimize=ReleaseSafe --prefix ~/.local
```

Then you can point your agent to use it. For instance with OpenCode:
```
$ opencode mcp add --global searxng -- $HOME/.local/bin/searxng_mcp
```
