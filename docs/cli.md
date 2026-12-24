# Command line (`bin/lyne`)

| Command | |
|---------|--|
| `lyne new <dir> [--minimal] [--api] [--saas] [--ext=lerl]` | A new app in the [standard layout](project-structure.md), with sign-up and sign-in. `--minimal`: pages only. `--api`: a JSON API, open to everybody until you put a guard on it. `--saas`: with projects (everybody sees and changes their own) and settings. `--preset=saas` is the same as `--saas`. With `--ext=lerl` its source files end in [`.lerl`](project-structure.md#file-extensions). It prints the next steps |
| `lyne dev [--port=8080]` | Development: hot reloading and [Studio](studio.md) |
| `lyne serve [--prod] [--port=8080]` | A server. `--prod` needs `LYN_SECRET`, see [security](security.md) |
| `lyne check [dir]` | Every mistake in the source files (`.lyne`, `.lerl`), with file and line; exit code 1 if there is one |
| `lyne build [dir] [--out=dist]` | Browser files, `.beam` files and `dist/server` |
| `lyne migrate`, `migrate:rollback [--steps=1]`, `migrate:status` | [Migrations](database.md) |
| `lyne make:page`, `make:component`, `make:migration <name>` | A file to start from, in the folder and with the extension that [lyn.json](project-structure.md) names |
| `lyne make:model <name>` | A model in `app/`; with the columns of its table if that is there |
| `lyne make:crud <model> [--fields=title:string,done:bool] [--virtual] [--auth] [--public] [--force]` | The CRUD page Studio's UI Kit tab generates: a list (paged, or virtual for long tables), a form to add and edit, delete. See [below](#who-may-open-a-crud-page). Fields may stand by themselves too: `make:crud tea name:string price:float:nullable`; types are `string text int float bool email`. Columns that hold secrets or rights by their names (`password_hash`, `api_token`, `role`, `is_admin`) are left out unless `--fields` names them. Ids and whole numbers that a browser would round are texts in the page, and it says when the database didn't take or delete a row. Without the table it writes its migration too |
| `lyne ui:list`, `ui:add <names> [--all] [--force]` | The components of the [UI kit](ui-components.md), and copying them into the app |
| `lyne queue:work [--queue=mail]`, `queue:failed`, `schedule:list`, `schedule:run`, `schedule:work` | [Jobs and schedules](queue-and-schedule.md) |
| `lyne services:start` | [Services](microservices.md) on this computer |
| `lyne lsp` | The language server for editors |
| `lyne version` | Versions of Lyn and OTP |

A command or an option that doesn't exist is an error, and nothing is written. Every command but `new` works in the app that you are in, also from a folder below it, or in the folder that you name last (`lyne check ../shop`); without a `lyn.json` there or above it says so. `make:*` never writes over a file. `bin/lyne` can be linked into your `PATH`.

## Who may open a CRUD page

The page and each of its functions ask for the permission `<table>.manage`. The role `admin` has every permission. In an app with the sign-in that `lyne new` makes, sign up at `/register`, and then either

- make your account an admin, in Studio's SQL Runner (tick "Allow write queries"): `UPDATE users SET role = 'admin' WHERE email = 'you@example.com'`, or
- give the permission to everybody who signs up, in `app/bootstrap.erl`: `lyn_permissions:define_role(<<"member">>, [<<"products.manage">>])`.

`--public` leaves the guards out: everybody may then read, change and delete the rows. `--auth` adds `-auth(true).`

## What `check` finds

Syntax, names of functions, modules, variables, components and middleware that don't exist (with the nearest one that does), wrong numbers of arguments, annotations that Lyn can't read or that stand twice, two pages at one address, functions that a handler calls without `-rpc.`, and what browser code can't do. `lyne dev`, `serve` and `build` check the same; a server with mistakes doesn't start.
