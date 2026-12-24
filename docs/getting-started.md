# Getting started

You need Erlang/OTP 27 or newer, a C compiler and SQLite's headers:

```bash
# Ubuntu (its own Erlang is too old: this PPA has a newer one)
sudo add-apt-repository -y ppa:rabbitmq/rabbitmq-erlang
sudo apt-get install -y git erlang gcc libc6-dev libsqlite3-dev
# macOS (with Apple's command line tools: xcode-select --install)
brew install erlang
```

Lyn Erlang isn't on Hex (the package `lyn` there is something else): you use it from a clone. `lyne` compiles itself when it first runs.

```bash
git clone https://github.com/lynjsx/lyn-erlang
cd lyn-erlang
./bin/lyne new ../hello_app
cd ../hello_app
../lyn-erlang/bin/lyne migrate
../lyn-erlang/bin/lyne dev
```

Open http://127.0.0.1:8080 and make your account at http://127.0.0.1:8080/register. http://127.0.0.1:8080/_lyn/studio is [Studio](studio.md).

To type `lyne` alone, link it into a folder of your `PATH`: `ln -s "$PWD/bin/lyne" ~/.local/bin/lyne` in the clone.

`lyne new` starts an app with sign-up, sign-in and a page for signed-in people. `--minimal` has pages only, `--api` is a JSON API, and `--saas` adds projects (everybody sees their own) and a settings page.

```text
hello_app/
├── lyn.json              settings (see project-structure.md)
├── .env                  APP_KEY (random), APP_NAME; not committed
├── app/
│   ├── accounts.erl      sign-up and sign-in: the users table and lyn_auth
│   └── bootstrap.erl     init/1 runs once at the start; your other .erl modules go here too
├── database/
│   ├── app.sqlite        the default database, made on first use
│   └── migrations/       ..._create_users.sql; `lyne migrate` runs them
├── public/style.css      served from /
└── ui/
    ├── components/
    │   ├── counter.lyne  <Counter />
    │   └── sign_out.lyne <SignOut />
    └── pages/
        ├── layout.lyne   around every page
        ├── index.lyne    /
        ├── register.lyne, login.lyne
        └── dashboard.lyne  for signed-in people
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

## A page for a table

```bash
../lyn-erlang/bin/lyne make:crud product --fields=name:string,price:float
../lyn-erlang/bin/lyne migrate
```

writes the page `/products` and its migration. Only accounts with the permission `products.manage` may open it: the command prints how to give it to yours. `--public` opens the page to everybody ([command line](cli.md)).

## Production

```bash
../lyn-erlang/bin/lyne check
../lyn-erlang/bin/lyne build
export LYN_SECRET="$(openssl rand -hex 32)"     # keep it: a new one signs everybody out
./dist/server --port=8080
```

`dist/server` starts the app it was built from, from whatever folder you start it, with the copy of Lyn that built it; `LYN_PACKAGE_ROOT` names another. Put a proxy with HTTPS in front, and read [security](security.md).
