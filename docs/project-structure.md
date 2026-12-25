# Project structure and lyn.json

Every Lyn port (PHP, Go, Python, Ruby, Erlang and the rest) uses the same project layout and the same `lyn.json`
keys, so a Lyn app looks the same whatever language runs it. This page is the same in every port; only the
code-entry file and the module syntax change. In lyn-erlang the code entry is `app/bootstrap.erl`, and modules
are named after their file unless the file says `-module(...)`.

## The layout

`lyne new my-app` creates:

```text
my-app/
├── lyn.json              the project's settings (below)
├── .env                  APP_ENV, APP_KEY (random), APP_NAME; never committed
├── .gitignore            .env, the cache, builds, database/*.sqlite
├── ui/
│   ├── pages/            pages: ui/pages/index.lyne is /, ui/pages/layout.lyne wraps them
│   └── components/       components the pages use
├── public/               static files (images, CSS, favicon), served as they are
├── database/
│   ├── app.sqlite        the default SQLite database (created on first use, gitignored)
│   └── migrations/       migrations, run in file-name order
├── app/                  server code in Erlang (.erl modules), with the bootstrap: app/bootstrap.erl
└── tests/                optional
```

Other folders under `ui/` are yours: `ui/api/` for JSON endpoints, `ui/billing/` for a team's feature. Every
`.lyne` or `.lerl` file under a source folder belongs to the project, and every `.erl` file under `app/` is compiled and
loaded at the start (the bootstrap runs on its own, first).

## lyn.json

```json
{
    "name": "My App",
    "sources": ["ui"],
    "pages": "ui/pages",
    "components": "ui/components",
    "extension": "lyne",
    "public": "public",
    "cache": ".lyn-cache",
    "navigation": "spa",
    "bootstrap": "app/bootstrap.erl",
    "database": "database/app.sqlite",
    "migrations": "database/migrations",
    "port": 8080
}
```

Every key may be left out; the default is used then. `lyne new` writes them all so they are easy to find and
change. Paths are relative to the folder lyn.json is in (absolute paths work too).

A key with a wrong value (`"port": "http"`, a number where a folder goes) is named once on the command line (or in
the server's log) and its default is used: the other keys still count. `lyne check` and `lyne build` fail until it is
right. Only a wrong `sources`, `bootstrap` or `env` stops the app: without its bootstrap it would run without its
sign-in and access rules, and with a wrong `env` a server that meant production would run in development. A lyn.json
that isn't a JSON object stops every command. A key set to `null` is the same as leaving it out, and keys Lyn doesn't
know are ignored; one that is nearly a key of Lyn's (`"evn"`) is named once, with the key that was probably meant. lyn.json may be saved with Windows line endings and a byte order mark.

| Key | Meaning | Default |
| --- | --- | --- |
| `name` | The app's name: the Admin Console's title (`<name> Admin`) | none (`Lyn Admin`) |
| `sources` | The source folders. Erlang has no namespaces, so a list (`["ui"]`); an object (`{"ui": "..."}`, as other ports write it) is read as its keys | `["ui"]` |
| `pages` | The pages folder: also where `lyne make:page` and the CRUD generator write | `ui/pages` |
| `components` | The components folder: where Studio's UI kit, `lyne make:component` and the CRUD generator put components | `ui/components` |
| `extension` | What the generators name source files: `"lyne"` or `"lerl"`, which mean the same ([File extensions](#file-extensions)) | `lyne` |
| `public` | Static files, served as they are (never dotfiles) | `public` |
| `cache` | Compiled files and the cache's data | `.lyn-cache` |
| `navigation` | `"spa"`: links load the next page in the background and keep shared layouts alive; `"mpa"`: every link loads a whole page | `"spa"` |
| `bootstrap` | The module every entry point runs first (`init/1`, or `init/0`): `.env`, the database, auth, the Admin Console, queues | `app/bootstrap.erl` when that file exists |
| `database` | The default SQLite database: used when the bootstrap connects no database. Opened on the first query | `database/app.sqlite` |
| `migrations` | The migrations folder: `lyne migrate`, `lyne make:migration`, Studio's Migrations tab | `database/migrations` |
| `port` | The port `lyne serve` listens on unless `--port` is given | `8080` |

lyn-erlang reads more keys that only it has (`env`, `studio`, `admin`, `hotReload`, `secret`, `trustedProxies`,
`limits`, `services`, `mail`, `storage`, `storageDir`, ...); see the guides. `database` is the path of an SQLite
file (`sqlite:database/app.sqlite` means the same file; the address of another database stops the start). `.env`'s
`LYN_DB_PATH` points the default database at another file. `APP_ENV=production` there makes the app a production one,
whatever `env` says;
`APP_ENV=dev` doesn't undo an `env` that says production.

## File extensions

A source file ends in `.lyne` or in `.lerl`: `card.lyne` and `card.lerl` are the same kind of file. Use the one you
like, or both in one project; components, pages, layouts and hot reloading work across them. To switch, rename the
files: nothing in them changes, and addresses and the names of functions stay the same (`ui/pages/about.lerl` is still
`/about`).

`"extension"` in lyn.json says which one the generators write (`lyne make:page`, `make:component`, `make:crud`, Studio's
UI kit). `lyne new my-app --ext=lerl` starts an app with it. `card.lyne` and `card.lerl` in one folder are an error that
names both files, and so are two layouts or two 404 pages in one folder. The generators refuse or replace the file that
is there, whichever extension it has.

Every Lyn port has two extensions: its own `.lyn…` one, and `l` with the language's (`.lpy`, `.lrs`, `.lgo`).

## Folder names and case

The standard folders are lowercase: `ui/pages`, `ui/components`. Erlang has no rule against that: module names
are lowercase atoms, and a component's file is named after it in snake case (`ui/components/card.lyne` has
`card/1`, used as `<Card />`).

## Compatibility

Projects made before this layout keep working unchanged:

- `lib/` (the older place of the app's `.erl` modules) is still compiled and loaded, and a bootstrap file
  outside `app/` (`"bootstrap": "bootstrap.erl"`) still runs.
- `"title"` still names the app when `"name"` isn't there.
- Each of these prints one line naming the new key or folder, once per start:
  `lyn.json: "title" is now "name"`,
  `lyn.json: the bootstrap file now goes in app/ ("bootstrap": "app/bootstrap.erl")`,
  `lib/ is now app/: move the app's Erlang modules there`.
- `LYN_SECRET` still sets the secret; `APP_KEY` (what `lyne new` writes into `.env`) is used when it isn't set.

`lyne new` only writes the standard layout.

## What `lyne new` writes

`lyn.json` with every key above, `.env` with a random `APP_KEY` (64 hex digits), `.gitignore`,
`app/bootstrap.erl`, `ui/pages/layout.lyne`, `ui/pages/index.lyne`, `ui/components/counter.lyne`,
(or their `.lerl` with `--ext=lerl`), `public/style.css` and `database/migrations/` (with a `.gitkeep`). The preset adds:

- without an option: `app/accounts.erl`, the migration for `users`, `/register`, `/login` and `/dashboard`;
- `--saas`: those, `/projects` with its migration, and `/settings`;
- `--api`: `ui/api/items.lyne` with its migration;
- `--minimal`: nothing.

`.env` can be read by you alone (mode 0600).

The app's name comes from its folder: `lyne new my-shop` names it "My Shop" in `lyn.json` and `.env`.
`lyne new` makes a new folder, or fills an empty one; it never writes into a folder that has files in it (`.git` alone is fine).

## Upgrading an existing project

Nothing has to change. To use the standard layout:

1. Move `bootstrap.erl` to `app/bootstrap.erl` and set `"bootstrap": "app/bootstrap.erl"` (or leave the key
   out: that file is found by itself).
2. Move the modules in `lib/` to `app/`.
3. Rename `"title"` to `"name"`, and add the keys you want: `components`, `database`, `migrations`, `port`.
4. A database under `data/` can stay where it is (`"database": "data/app.sqlite"`), or move to
   `database/app.sqlite`.

What version 0.4.1 changes:

- **What a condition refuses isn't sent when state is in it too**: `case May andalso Open of true -> Secret; ...` had `Secret` in the
  page's JSON for everybody, though nobody saw it; so had `if Open, May -> ...`, `case {May, Open} of ...`, a list with such a
  condition, and an early answer (`case Open orelse not May of true -> <p>no</p>; false -> ...`). Only `case May of ...` by itself
  kept it back. Look for such places in your app: what stood there may have been read
  ([what is sent](components.md#conditions)).
- **Markup made by a local fun or held in a name** (`Row = fun(R) -> <li>...</li> end`, `X = case N of 0 -> <b>...</b>; ... end`)
  follows state in the browser; it stayed as it was, or showed `[object Object]`.

What behaves differently from version 0.3:

- **A page without a title** has the app's name (lyn.json's `name`, else `.env`'s `APP_NAME`, else the folder's). It was "Lyn Erlang".
- **Commands** refuse options that they don't have (some were taken and did nothing), and a folder without an app: `lyne check` in
  an empty folder was "0 problems", and `lyne dev nowhere` made the folder. In a folder below the app's they work on the app.
- **`lyne make:crud`**: an unknown type in `--fields` is an error (it became `string`), and new pages of tables with a `_` are at
  `/log-entries` instead of `/log_entries`. Pages that are there stay as they are.
- **`lyne migrate`, `migrate:rollback` and `migrate:status`** print a line for each migration instead of Erlang terms.
- **The log** of the `lyne` command has one line where Erlang wrote `=ERROR REPORT====`.

What behaves differently from version 0.2:

- **Production needs a secret**: without `LYN_SECRET` or `APP_KEY` of 32 characters or more a production server doesn't start.
- **Settings that can't be read stop the start**: a lyn.json that isn't a JSON object, and a `.env` that is there but
  can't be read. A key with a wrong value is named and its default used.
- **`.env`**: a comment behind a value (`APP_ENV="production" # live`) isn't a part of it any more, and a byte order mark not
  of the first name. Both left an app in development. A value with a blank and `#` in it goes in quotes.
- **Error pages** name the `.lyne` file and line. In development they show code, paths and the stack to you, at this
  computer, and to nobody else ([Error pages](security.md#error-pages)).
- **The bootstrap uses lyn.json's database**: a query in `init/1` before any `lyn_db:connect` went to an empty database in
  memory.
- **Transactions**: when the database's program ends in a transaction, nothing of it is kept and the error says so; what came
  after it was written on its own. A database file that is replaced while the server runs is opened again. A `BEGIN` that is never ended is taken back at the end of the request, job or task.
- **Mail**: `cc`, `bcc`, `reply_to` and `headers` are sent, and a message with both `html` and `text` has both. `attachments`
  are refused with an error (they were left out without a word). A queued mail that can't be sent is tried again, and is
  a failed job in the end.
- **Jobs**: the event on `job:<id>`, `lyn_queue:status/1` and `lyn_queue:list/1` say of a job that failed "The job failed",
  not why: the reason may have a password in it. Studio, the log and `lyn_queue:failed/1` have it, and what a job says
  with `lyn_rpc_error:raise/1` is told as it is ([Jobs](queue-and-schedule.md)). A payload that can't be read is a failed job;
  the job ran with an empty one.
- **Other names of an environment**: `staging`, or a typo, in `LYN_ENV`, `APP_ENV` or `"env"` counts as production, and the
  start says so. It was development, with Studio open. A developer's computer says `local`, `development` (`dev`) or `test`.
- **CRUD pages** that `lyne make:crud` or Studio made send every column of the table to the browser, a password's hash too.
  Make them again (`lyne make:crud user --force`), or put `lyn_query:select(Q, [<<"id">> | fields()])` in `list_rows`. New ones
  leave out the columns that hold secrets or rights by their names; a comment in the page names them. New ones also keep
  ids and values past 9007199254740991 exact, and say when a row wasn't saved or deleted.
- **`<meta name="lyn-permissions">`** is only in pages whose code in the browser asks for a permission (`is_allowed`, `can`,
  or `permission=""` in what the browser draws). Other pages no longer ask the database for a signed-in user's roles.
- **Tables and columns named like a word of SQL** (`order`, `group`) work in `lyn_query`; they were a syntax error.
- **`lyne schedule:run`** exits with 1 when a task failed. A cron step of 0 (`*/0`) is refused.
- **Text typed before the page's script starts** stays, and the component gets it. A `<textarea>` that starts with an empty
  line keeps that line.
- **Two layouts or two 404 pages in one folder** are an error; one of them was used, and it wasn't said which.
- **Redirects** are written in ASCII: `/č` goes out as `/%C4%8D`. `lyn_response:redirect/1` refuses an address with a
  space in front.
- **Schedules**: weekday `7` is Sunday, as `0` is (it never matched). A task that fails, or an expression that can't be read,
  no longer stops the other tasks. A lock against overlapping is only given back by the run that took it.
- **Redis**: the user and password in the address are sent to the server. (They weren't: a server that asks for them refused
  every command.) The number at its end is the database that is used; everything went to database 0, so cached values
  and counters start anew. What isn't a number there is refused. `rediss://` really uses TLS ([Cache](cache.md)).
- **`lyn_cache:increment`** keeps the time a counter has; it set it to an hour each time.
- **JSON** with a key that stands twice in an object: the last one counts, as in browsers. It was the first.
- **Rate limits** count the visitors of one IPv6 network (/64) together.
- **Named connections**: `lyn_db:query(reports, ...)` before `lyn_db:connect(reports, ...)`, or after closing it, is an error.
  It used the default database's file.
- **Access Control**: a role or group that was deleted from the tables by hand gives nobody a permission any more.
- **The Admin Console** opens without a sign-in only in development, for you at this computer, and only while the app has no
  accounts; other host names go in `LYN_ADMIN_HOSTS`. While the accounts can't be read it is closed for everybody
  ([who may open it](admin.md)). Items of the type `form`, `action`, `import` and `custom` don't load by themselves, whatever
  `auto_load` says. A `prefix` that isn't a path, or a `studio_url` that isn't a path or `http(s)`, is left out.
- **Studio** has its scheduled tasks, live events and sent mail under Activity. For the mail it keeps the last 50 in
  `.lyn-cache/studio`, in development only ([what is kept](studio.md#what-is-kept-for-these-pages)).
- **Demos of components from GitHub** run only where the system has a sandbox: macOS, and Linux 5.13 or newer
  ([the list](studio.md#live-demos-of-components-from-github)).
- **Elli with HTTPS**: requests count as `https`, so the session's cookie is `Secure`.
- **Functions that are gone**: `lyn_admin:export_csv/2` and `import_csv/2` (the console does both itself),
  `lyn_cli:generate_crud_for_table/2` (`lyn_crud:generate/3`) and `lyn_profiler:record_rpc/3`.
