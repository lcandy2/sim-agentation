# Setup and troubleshooting

## Connecting the tools

The MCP server is the `sim-agentation` binary, run with `mcp`. It speaks stdio and starts the web server on port 38470 if it isn't running. The SimAgentation plugin for Claude Code, Codex or Cursor configures the server and downloads the binary the first time it starts; Homebrew installs it too (`brew install lcandy2/tap/sim-agentation`). Without the plugin:

```sh
claude mcp add sim-agentation -- sim-agentation mcp
codex mcp add sim-agentation -- sim-agentation mcp
```

A source build's binary is `app/host/.build/debug/sim-agentation` in the SimAgentation repository.

To have each annotation arrive in a Claude Code session as the user sends it, the session is started or resumed with the server as a channel:

```sh
claude --dangerously-load-development-channels server:sim-agentation
claude --resume <session> --dangerously-load-development-channels server:sim-agentation
```

Without the flag, nothing is pushed and the tools work as before: use `sim_watch` to wait for annotations.

Adding an MCP server changes the user's configuration, so suggest the command and let the user run it.

## When something fails

| Symptom                                                       | What it means                                                                                                                                                                                                                                                       |
| ------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| No `sim_*` tools                                              | The MCP server isn't configured for this client, or failed to start. The plugin's server says "couldn't be downloaded, and none is installed" when it was offline on first start and no copy is installed.                                                          |
| "No authenticated local host is available"                    | The MCP server could not connect to the host. If an older host is running, stop it and restart from the same installation as the MCP server. For a source build, run `pnpm start`.                                                                                  |
| The page says the browser can't be recognized                 | Only Safari, Chrome and other Chromium browsers, opened normally, can stay signed in. The user chooses **Use a password instead**, runs the `pair` command the MCP server's instructions name, and enters the username `sim-agentation` with the password it shows. |
| "…waiting for the user to choose Send to Agent"               | The annotation was saved before the host restarted. The user checks it on the page and clicks **Send to Agent**.                                                                                                                                                    |
| "another agent session is already working on this annotation" | Another session acknowledged it first. Leave it.                                                                                                                                                                                                                    |
| `sim_watch` returns "Nothing new yet"                         | It timed out (about 100 seconds). Call it again to keep waiting.                                                                                                                                                                                                    |
| An annotation has no **Source** line                          | The app doesn't run the SimAgentationPlus SDK. Search by labels; if the user wants exact source lines, the `sim-agentation-sdk` skill adds the SDK.                                                                                                                 |

## Without MCP

The web server has the same data over HTTP, on `http://localhost:38470` unless `SIM_AGENTATION_PORT` says otherwise. Run `sim-agentation pair` in your terminal and enter the password at curl's prompt. Replace `<id>` with the annotation ID for single-annotation requests.

```sh
curl -s --user sim-agentation 'http://localhost:38470/api/annotations?status=pending'
curl -s --user sim-agentation 'http://localhost:38470/api/annotations/<id>'
curl -s --user sim-agentation -X PATCH 'http://localhost:38470/api/annotations/<id>' \
  -H 'Content-Type: application/json' \
  -d '{"status":"acknowledged","by":"<a name for this session>"}'
curl -s --user sim-agentation -X PATCH 'http://localhost:38470/api/annotations/<id>' \
  -H 'Content-Type: application/json' \
  -d '{"status":"resolved","resolution":"<one-line summary>"}'      # or "dismissed", with the reason
curl -s --user sim-agentation -X PATCH 'http://localhost:38470/api/annotations/<id>' \
  -H 'Content-Type: application/json' \
  -d '{"reply":{"from":"agent","message":"<question>"}}'
```
