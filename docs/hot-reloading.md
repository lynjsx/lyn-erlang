# Hot reloading

`lyne dev` watches the `.lyne` files. After a change the browser gets the new components and keeps their state; a mistake shows in the page with its file, line and column, until it is mended.

Off in production, and with `LYN_HOT=0`. After a change to `lyn.json`, `bootstrap.erl` or a module in `lib/`, start the server again.

## Debug in VS Code

`lyne new` writes a `.vscode` folder. Open the app's folder in VS Code, set a breakpoint in an event handler of a `.lyne` file, and press F5:

| Option | What it does |
|--------|--------------|
| **Lyn: browser only** | Starts `lyne dev --reuse`, opens Chrome at `http://127.0.0.1:8080`, and stops at breakpoints in event handlers |

- The development server sends the browser a map from each handler to its lines in the `.lyne` file. It has the text of the handlers, and nothing else of the file. `lyne serve` sends no map.
- `lyne` has to be on the `PATH` that VS Code has. Start VS Code with `code .` from a terminal where `lyne help` works.
- A server of this project that runs already is used. If another program has port 8080, the task stops with a message: change the port in both files.
- With DevTools open in that Chrome window, both DevTools and VS Code stop at a breakpoint. Use one of them.
- Breakpoints in code that runs on the server don't work: Erlang's debuggers for VS Code don't know `.lyne` files. `io:format("~p~n", [Value])` in a server function shows a value in the terminal.

For a project without these files, make `.vscode/launch.json`:

```json
{
  "version": "0.2.0",
  "configurations": [
    {
      "name": "Lyn: browser only",
      "type": "chrome",
      "request": "launch",
      "url": "http://127.0.0.1:8080",
      "webRoot": "${workspaceFolder}",
      "preLaunchTask": "lyne dev",
      "skipFiles": ["**/_lyn/**"]
    }
  ]
}
```

and `.vscode/tasks.json`:

```json
{
  "version": "2.0.0",
  "tasks": [
    {
      "label": "lyne dev",
      "type": "shell",
      "command": "lyne dev --reuse",
      "options": { "cwd": "${workspaceFolder}" },
      "isBackground": true,
      "problemMatcher": {
        "owner": "lyn",
        "pattern": { "regexp": "^(__lyn_none__)(\\d+)(.*)$", "file": 1, "line": 2, "message": 3 },
        "background": {
          "activeOnStart": true,
          "beginsPattern": "^__lyn_none__$",
          "endsPattern": "\\[lyn-erlang\\] (Listening|Already running) on"
        }
      }
    }
  ]
}
```

and put `"debug.allowBreakpointsEverywhere": true` in `.vscode/settings.json`, so that VS Code lets you set breakpoints in `.lyne` files.
