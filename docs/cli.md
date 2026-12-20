# Command line (`bin/lyne`)

| Command | |
|---------|--|
| `lyne new <dir>` | A new app, with `.vscode/` for [breakpoints in handlers](hot-reloading.md#debug-in-vs-code) |
| `lyne dev [--port=8080]` | Development: hot reloading and [Studio](studio.md) |
| `lyne dev --reuse` | The same, but if this project's development server already runs on the port, say so and exit with 0. [VS Code](hot-reloading.md#debug-in-vs-code) starts it like this |
| `lyne serve [--prod] [--port=8080]` | A server. `--prod` needs `LYN_SECRET`, see [security](security.md) |
| `lyne check [dir]` | Every mistake in the `.lyne` files, with file and line; exit code 1 if there is one |
| `lyne build [dir] [--out=dist]` | Browser files, `.beam` files and `dist/server` |
| `lyne migrate`, `migrate:rollback`, `migrate:status` | [Migrations](database.md) |
| `lyne make:page`, `make:component`, `make:migration <name>` | A file to start from |
| `lyne make:model <name>` | A model; with the columns of its table if that is there |
| `lyne make:crud <table>` | A page that lists, adds and deletes rows, for the permission `<table>.manage` |
| `lyne queue:work`, `schedule:work`, `schedule:run` | [Jobs and schedules](queue-and-schedule.md) |
| `lyne services:start` | [Services](microservices.md) on this computer |
| `lyne lsp` | The language server for editors |
| `lyne version` | Versions of Lyn and OTP |

An option that doesn't exist is an error. `make:*` never writes over a file. `bin/lyne` can be linked into your `PATH`.

## What `check` finds

Syntax, names of functions, modules, variables, components and middleware that don't exist (with the nearest one that does), wrong numbers of arguments, annotations that Lyn can't read or that stand twice, two pages at one address, functions that a handler calls without `-rpc.`, and what browser code can't do. `lyne dev`, `serve` and `build` check the same; a server with mistakes doesn't start. It doesn't start either when its port is taken: `port 8080 is in use by another server`.
