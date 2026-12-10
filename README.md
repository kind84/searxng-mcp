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

Optional: set `SEARXNG_LANGUAGE` to a language code, for example `en`.
The server uses it when the model gives no language. If it is not set,
the default language of your SearXNG instance applies. Set it to `all`
to search all languages.

### OpenCode

Tested with OpenCode `v2.4.2`.

```
$ opencode mcp add --global --env SEARXNG_URL=http://localhost:8888 searxng -- ~/.local/bin/searxng_mcp
```

Then edit the `searxng` entry in `~/.config/opencode/opencode.json` and add
`"codemode": false`. By default OpenCode exposes MCP tools only through
its _Code Mode_ runtime, and smaller local models rarely use them there.
With `codemode` off, the model sees the tool as `searxng_search`.

Optional: to keep all searches on your SearXNG instance, deny OpenCode's
built-in `websearch` tool in your permissions and add a rule to your
`AGENTS.md`, for example:

```
- For web searches, use the `searxng_search` tool.
```

## Tool

The server has one tool, `search`:

| Argument     | Type    | Required | Description                                              |
|--------------|---------|----------|----------------------------------------------------------|
| `query`      | string  | yes      | The search terms                                         |
| `count`      | integer | no       | Number of results, 1 to 10. Default 5.                   |
| `time_range` | string  | no       | `day`, `week`, `month` or `year`. Default: no limit.     |
| `language`   | string  | no       | Language code, for example `en`. Default: see above.     |
| `categories` | string  | no       | `general`, `news`, `it` or `science`. Default `general`. |

It returns each result as plain text with title, a URL and a short snippet.

## Test

```
$ zig build test
```

## License

BSD 2-Clause. See [LICENSE](LICENSE).
