# Getting started

You need Erlang/OTP 27 or newer, `rebar3`, a C compiler and SQLite's headers (`libsqlite3-dev`; macOS has them).

Lyn Erlang isn't on Hex (the package `lyn` there is something else): you use it from a clone.

```bash
git clone https://github.com/lynjsx/lyn-erlang
cd lyn-erlang
rebar3 compile
./bin/lyne new ../hello_app
cd ../hello_app
../lyn-erlang/bin/lyne dev
```

Open http://127.0.0.1:8080, and http://127.0.0.1:8080/_lyn/studio for [Studio](studio.md).

```text
hello_app/
├── lyn.json              settings (see project-structure.md)
├── .env                  APP_KEY (random), APP_NAME; not committed
├── app/
│   └── bootstrap.erl     init/1 runs once at the start; your other .erl modules go here too
├── database/
│   ├── app.sqlite        the default database, made on first use
│   └── migrations/
├── public/style.css      served from /
└── ui/
    ├── components/
    │   └── counter.lyne  <Counter />
    └── pages/
        ├── layout.lyne   around every page
        └── index.lyne    /
```

## A page

`ui/pages/hello.lyne`:

```erlang
-module(hello).

-page("/hello").
hello() ->
    Name = state(<<"world">>),
    <main>
        <h1>Hello {Name}</h1>
        <input value={Name} onInput={fun(E) -> Name := E.target.value end} />
    </main>.
```

## Production

```bash
../lyn-erlang/bin/lyne check
../lyn-erlang/bin/lyne build
export LYN_SECRET="$(openssl rand -hex 32)"     # keep it: a new one signs everybody out
./dist/server --port=8080
```

`dist/server` starts the app it was built from, from whatever folder you start it, with the copy of Lyn that built it; `LYN_PACKAGE_ROOT` names another. Put a proxy with HTTPS in front, and read [security](security.md).
