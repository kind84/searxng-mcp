# searxng-mcp

MCP server for [SearXNG](https://github.com/searxng/searxng)

## Requirements

- **Zig** `0.18.0-dev.1005+75d48dfff` or later.
- A SearXNG instance with JSON output turned on. In its `settings.yml`:

  ```yaml
  search:
    formats: [html, json]
  ```

## Installation
```
$ zig build -Doptimize=ReleaseSafe --prefix ~/.local
```

This installs the binary to `~/.local/bin/searxng_mcp`.

## Configuration

Set `SEARXNG_URL` to the base URL of your SearXNG instance, for example
`http://localhost:8888`. The server adds `/search` itself. It does not
start without this variable.

To add the server to OpenCode:

```
$ opencode mcp add --global --env SEARXNG_URL=<your-searxng-base-url> searxng -- ~/.local/bin/searxng_mcp
```

## Tool

The server has one tool, `search`:

| Argument | Type    | Required | Description                            |
|----------|---------|----------|----------------------------------------|
| `query`  | string  | yes      | The search terms                       |
| `count`  | integer | no       | Number of results, 1 to 10. Default 5. |

It returns each result as plain text with title, a URL and a short snippet.

## Test

```
$ zig build test
```

## License

BSD 2-Clause. See [LICENSE](LICENSE).
