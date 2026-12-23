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
├── .gitignore            .env, the cache, database/*.sqlite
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
`.lyne` file under a source folder belongs to the project, and every `.erl` file under `app/` is compiled and
loaded at the start (the bootstrap runs on its own, first).

## lyn.json

```json
{
    "name": "My App",
    "sources": ["ui"],
    "pages": "ui/pages",
    "components": "ui/components",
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
| `public` | Static files, served as they are (never dotfiles) | `public` |
| `cache` | Compiled files and the cache's data | `.lyn-cache` |
| `navigation` | `"spa"`: links load the next page in the background and keep shared layouts alive; `"mpa"`: every link loads a whole page | `"spa"` |
| `bootstrap` | The module every entry point runs first (`init/1`, or `init/0`): `.env`, the database, auth, the Admin Console, queues | `app/bootstrap.erl` when that file exists |
| `database` | The default SQLite database: used when the bootstrap connects no database. Opened on the first query | `database/app.sqlite` |
| `migrations` | The migrations folder: `lyne migrate`, `lyne make:migration`, Studio's Migrations tab | `database/migrations` |
| `port` | The port `lyne serve` listens on unless `--port` is given | `8080` |

lyn-erlang reads more keys that only it has (`env`, `studio`, `admin`, `hotReload`, `secret`, `trustedProxies`,
`limits`, `services`, `mail`, `storage`, `storageDir`, ...); see the guides. `.env`'s `LYN_DB_PATH` points the
default database at another file. `APP_ENV=production` there makes the app a production one, whatever `env` says;
`APP_ENV=dev` doesn't undo an `env` that says production.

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
`public/style.css` and `database/migrations/` (with a `.gitkeep`). lyn-erlang has one preset.

The app's name comes from its folder: `lyne new my-shop` names it "My Shop" in `lyn.json` and `.env`.
`lyne new` makes a new folder, or fills an empty one; it never writes into a folder that has files in it.

## Upgrading an existing project

Nothing has to change. To use the standard layout:

1. Move `bootstrap.erl` to `app/bootstrap.erl` and set `"bootstrap": "app/bootstrap.erl"` (or leave the key
   out: that file is found by itself).
2. Move the modules in `lib/` to `app/`.
3. Rename `"title"` to `"name"`, and add the keys you want: `components`, `database`, `migrations`, `port`.
4. A database under `data/` can stay where it is (`"database": "data/app.sqlite"`), or move to
   `database/app.sqlite`.

What behaves differently from version 0.2:

- **Schedules**: weekday `7` is Sunday, as `0` is (it never matched). A task that fails, or an expression that can't be read,
  no longer stops the other tasks. A lock against overlapping is only given back by the run that took it.
- **Redis**: the user and password in the address are sent to the server. (They weren't: a server that asks for them refused
  every command.)
- **Named connections**: `lyn_db:query(reports, ...)` before `lyn_db:connect(reports, ...)`, or after closing it, is an error.
  It used the default database's file.
- **Access Control**: a role or group that was deleted from the tables by hand gives nobody a permission any more.
- **The Admin Console**: items of the type `form`, `action`, `import` and `custom` don't load by themselves, whatever
  `auto_load` says. A `prefix` that isn't a path, or a `studio_url` that isn't a path or `http(s)`, is left out.
- **Studio** has its scheduled tasks, live events and sent mail under Activity. For the mail it keeps the last 50 in
  `.lyn-cache/studio`, in development only ([what is kept](studio.md#what-is-kept-for-these-pages)).
- **Demos of components from GitHub** run only where the system has a sandbox: macOS, and Linux 5.13 or newer
  ([the list](studio.md#live-demos-of-components-from-github)).
- **Elli with HTTPS**: requests count as `https`, so the session's cookie is `Secure`.
