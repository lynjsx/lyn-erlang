# Lyn Erlang (`.lyne`)

**Server-first reactive JSX for Erlang/OTP. No Hex packages, no Node.js build step.**

**[Lyn Erlang on lynjsx.com](https://lynjsx.com/erlang)** · [Guides](https://lynjsx.com/erlang/docs) · [Live demos](https://lynjsx.com/erlang/demo)

Write web apps in `.lyne` files: Erlang with markup. The server draws every page; components with state or handlers also run in the browser, the others send no JavaScript. Version 0.3.0, for Erlang/OTP 27 and newer.

In the box: server functions, live updates, sessions, permissions, OAuth, SQLite with a query builder, migrations and models, cache, jobs, schedules, mail, file storage (disk or S3), services, an admin console, hot reloading, Studio and a language server.

## Quick Example (`ui/pages/index.lyne`)

```erlang
-module(tickets_page).
-page("/").

tickets() ->
    Qty = state(2),
    <section>
        <button disabled={Qty =:= 0} onClick={fun() -> Qty := Qty - 1 end}>-</button>
        <span>{Qty}</span>
        <button onClick={fun() -> Qty := Qty + 1 end}>+</button>
        <p>Total: ${Qty * 25}</p>
    </section>.
```

## Quick Start

You need Erlang/OTP 27 or newer, `rebar3`, a C compiler and SQLite's headers. Lyn Erlang isn't on Hex: you use it from a clone.

```bash
git clone https://github.com/lynjsx/lyn-erlang
cd lyn-erlang
rebar3 compile
./bin/lyne new ../my_app
cd ../my_app
../lyn-erlang/bin/lyne dev --port=8080
```

Production needs a secret that stays the same:

```bash
../lyn-erlang/bin/lyne check
../lyn-erlang/bin/lyne build
export LYN_SECRET="$(openssl rand -hex 32)"
./dist/server --port=8080
```

## Demos

Start one with `cd examples/board && ../../bin/lyne dev`. `examples/app.lyne` shows the basics in one file.

- `examples/board/` — Sprint task board with client sorting, filtering, checklists, and server RPC
- `examples/site/` — Multi-page tea shop with nested SPA layout, shared `context()`, typed params, and 404
- `examples/kanban/` — SprintFlow Kanban with HTML5 drag-and-drop across columns & card reordering, drawers, modals, sprints, insights, jobs, and Admin
- `examples/roster/` — Team shift roster with staff scheduling, time-off requests, analytics, and jobs
- `examples/coop/` — Co-op financial portal with RBAC permissions, auth, savings, loans, appliances, store, raffles, and approvals
- `examples/forum/` — Community forum with categories, tags, threads, voting, bookmarks, notifications, and search

## Documentation

[`docs/`](docs/README.md): components, pages, live updates, database, [security](docs/security.md), Studio, the admin console, testing and deployment. A test compiles each Erlang block in them.

## Security

Read [docs/security.md](docs/security.md) before you put an app on the internet: what Lyn does by itself and what it leaves to you. [SECURITY.md](SECURITY.md) says how to report a problem.

## License

MIT
