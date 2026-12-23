# Command line (`bin/lyne`)

| Command | |
|---------|--|
| `lyne new <dir> [--ext=lerl]` | A new app in the [standard layout](project-structure.md); with `--ext=lerl` its source files end in [`.lerl`](project-structure.md#file-extensions) |
| `lyne dev [--port=8080]` | Development: hot reloading and [Studio](studio.md) |
| `lyne serve [--prod] [--port=8080]` | A server. `--prod` needs `LYN_SECRET`, see [security](security.md) |
| `lyne check [dir]` | Every mistake in the source files (`.lyne`, `.lerl`), with file and line; exit code 1 if there is one |
| `lyne build [dir] [--out=dist]` | Browser files, `.beam` files and `dist/server` |
| `lyne migrate`, `migrate:rollback`, `migrate:status` | [Migrations](database.md) |
| `lyne make:page`, `make:component`, `make:migration <name>` | A file to start from, in the folder and with the extension that [lyn.json](project-structure.md) names |
| `lyne make:model <name>` | A model in `app/`; with the columns of its table if that is there |
| `lyne make:crud <model> [--fields=title:string,done:bool] [--virtual] [--auth] [--force]` | The CRUD page Studio's UI Kit tab generates: a list (paged, or virtual for long tables), a form to add and edit, delete; every function needs the permission `<table>.manage`. Columns that hold secrets or rights by their names (`password_hash`, `api_token`, `role`, `is_admin`) are left out unless `--fields` names them. Ids and whole numbers that a browser would round are texts in the page, and it says when the database didn't take or delete a row. Without the table it writes its migration too |
| `lyne queue:work`, `schedule:work`, `schedule:run` | [Jobs and schedules](queue-and-schedule.md) |
| `lyne services:start` | [Services](microservices.md) on this computer |
| `lyne lsp` | The language server for editors |
| `lyne version` | Versions of Lyn and OTP |

An option that doesn't exist is an error. `make:*` never writes over a file. `bin/lyne` can be linked into your `PATH`.

## What `check` finds

Syntax, names of functions, modules, variables, components and middleware that don't exist (with the nearest one that does), wrong numbers of arguments, annotations that Lyn can't read or that stand twice, two pages at one address, functions that a handler calls without `-rpc.`, and what browser code can't do. `lyne dev`, `serve` and `build` check the same; a server with mistakes doesn't start.
