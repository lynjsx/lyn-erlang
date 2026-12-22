# Lyn Studio (`/_lyn/studio`)

`lyne dev`, then http://127.0.0.1:8080/_lyn/studio. Studio is the same page, with the same API, in every Lyn port
(`priv/ui/studio.html`, a copy of lyn-php's, never edited here). Its tabs:

| Tab | What it shows and does |
|-----|------------------------|
| Overview | Counts of files, components, pages, endpoints and functions, the last compile, the database, `.env` (each value masked, a short one whole; reveal one at a time), the cache's keys |
| Routes | Pages with their layouts, endpoints, server functions with their callers, services; a playground that calls a function through `/_lyn/rpc` |
| Components | The component graph (below) |
| Auth | Sign in as another account of the `users` table (and back), each route's guards, the global and built-in middleware |
| Database | Tables with their columns and rows (secret columns included: it is your development database), an SQL field (one read-only `SELECT` unless "Allow write queries" is ticked), migrations: run and roll back |
| Queue | Pending, failed and running jobs: run some, retry, forget |
| Profiler | Recent requests with their time, queries, parameters and answer (secrets redacted) |
| UI Kit | Add the kit's components (DataTable, Pagination, VirtualList, CrudPanel) to `ui/components`; browse, preview and install components from a GitHub repository (`lynjsx/erlang-components` unless you name another); generate a CRUD page; export a component as a `lyn-ui/v1` bundle and install one |
| Diagnostics | What `lyne check` finds |

Looking doesn't make anything: a database file that isn't there yet is made by the first SQL you run or the first
migration, in the place `lyn.json` names. While a file doesn't compile, Studio and the Admin Console go on with what the
last version that compiled had, and Diagnostics and Components name the file.

A component's Live Demo in the Online Explorer is code from a repository, so it doesn't run in the dev server. An Erlang
of its own compiles and renders it, with no variable of your environment or `.env`, in a new folder that is removed
afterwards, with limits on time (10 seconds), output and memory, and only with functions that compute or build a page: a
demo that calls `os:cmd/1` or opens a file is refused. That is a layer, not a container, so Studio asks before it runs
one from a repository other than the default one. The browser shows the page in a sandboxed frame.

It is for development on this computer only. Production has none (unless the app turns it on with
`lyn_studio:configure(#{in_production => true, guard => fun(Req) -> ... end})`). It refuses:

- Host names other than `localhost`, `*.localhost` and IP addresses, unless `LYN_STUDIO_HOSTS` (or
  `lyn_studio:configure(#{allowed_hosts => [...]})`) names them. A page on another site can't reach it through DNS
  rebinding.
- Requests that say another site sent them (`Sec-Fetch-Site: cross-site`, or an `Origin` that isn't this host).
- Other computers, and the visitors of a tunnel or proxy that says whom it connects for. ngrok, cloudflared and
  reverse proxies run on this computer and connect from `127.0.0.1` for visitors anywhere, so Studio also reads
  `X-Forwarded-For`, `X-Real-IP`, `CF-Connecting-IP`, `True-Client-IP`, `X-Client-IP`, `X-Cluster-Client-IP`,
  `Fly-Client-IP` and `Forwarded` (`for=`), under any spelling (`X_Forwarded_For`, `x.forwarded.for`) and every time
  one is sent. Unless each address in them is this computer's (an address that isn't one, such as `unknown`, isn't),
  it answers `403` and names the header, even at a name in `LYN_STUDIO_HOSTS`. It does the same when
  `X-Forwarded-Host` names another host than the one asked for. Headers only ever take access away: a visitor from
  another computer who sends `X-Forwarded-For: 127.0.0.1` is still refused.
- Changes without `POST` and the header `X-Lyn-Studio: 1`, which only Studio's own page sends.

A guard (`lyn_studio:configure(#{guard => Fun})`) replaces the check for this computer; only `true` from it lets a
request in.

**What passes on no address can't be told from you, and opens Studio to everyone it lets in.** Studio has no
password. Never put these in front of `lyne dev` where others can reach it:

- Raw TCP forwards: `ssh -R`, `ngrok tcp`, a port forwarded in a router.
- A proxy that isn't set to pass the address on, such as nginx with only `proxy_pass`.

A proxy on your own computer needs these lines (Apache passes the address on by itself; add `ProxyPreserveHost On`):

```nginx
proxy_set_header Host $host;
proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
```

To use Studio on another machine, bring its port to your own computer and open `http://localhost:8080/_lyn/studio`:

```bash
ssh -L 8080:127.0.0.1:8080 yourserver
```

## Components: the component graph

The **Components** tab draws the app as boxes and arrows, in columns from the pages to what they render:

- Every component: pages with their address (the 404 page as `/*`), layouts, and the other components.
- An arrow from a component to each component it renders, with the props it passes (`title, count, children`). A tag in a `{...}` or a list comprehension counts, and so does a component called as a function: `{card(#{<<"title">> => T})}` or `{shop_ui:card(...)}`. `key` and `permission` are left out: Lyn reads them, the component doesn't get them. A layout's dashed arrow points to the pages it is around.
- The props, in the order they are first used. A key in the head's map (`#{<<"sku">> := Sku}`) or in `maps:get(<<"title">>, Props)` is required. `maps:get(<<"count">>, Props, 0)` isn't, and `0` is its default, as Erlang prints it. A component with several arguments, `badge(Label, Tone)`, has one prop per argument: `label` and `tone`. Erlang writes no types here, so props have none.
- Contexts as round boxes. An orange arrow comes from each component that writes one: a handler or other code assigns its variable (`Cart := ...`, `set(Cart, ...)`), or server code gives it its value (`lyn:provide/2`). A dotted one goes to each component that only reads it (`context/2` in a component, `lyn:context/2` on the server).
- Click a box for its props, what it renders and with which props, who renders it (and a required prop they leave out), the layouts around it and its contexts. Click a context for who writes and who reads it.
- The list on the left filters by name, address or file. Scroll to zoom, drag to move. A file that doesn't parse is listed, and the rest is still drawn.

```erlang
-module(shop).

-component.
buy_button(#{<<"sku">> := Sku}) ->
    Cart = context(<<"cart">>, #{}),
    <button onClick={fun() -> Cart := maps:put(Sku, 1, Cart) end}>Buy</button>.

-component.
cart_badge() ->
    Cart = context(<<"cart">>, #{}),
    <span>{maps:size(Cart)}</span>.

-page("/shop").
shop() ->
    <main><CartBadge /><BuyButton sku="tea" /></main>.
```

Here `shop:shop` renders `shop:cart_badge` and `shop:buy_button` (with `sku`), `shop:buy_button` writes `client:cart` and `shop:cart_badge` reads it.

A component's `id` is `module:function`, as in Routes and in errors. A tag is found as `lyne check` finds it: a component of the same file first, then the one file that has a component of that name.

`GET /_lyn/studio/api/graph` answers the same as JSON, with the same checks as the rest of Studio:

```
{ components: [{ id, name, file, line, kind, route, layouts,
                 props: [{ name, type, required, default }],
                 renders: [{ component, tag, props, line }],
                 contexts: [{ id, key, kind, access, variable }] }],
  contexts:   [{ id, key, kind, default, readers, writers }],
  problems:   [{ file, line, message }] }
```

`kind` is `page`, `layout` or `component`. A context's `kind` is `client` and its `id` is `client:key`: Lyn Erlang has one kind of context, which the server can give a value and the page shares. Every Lyn port answers in this shape and draws it with the same view, `priv/ui/studio-graph.js`.
