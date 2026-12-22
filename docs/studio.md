# Lyn Studio (`/_lyn/studio`)

`lyne dev`, then http://127.0.0.1:8080/_lyn/studio: pages, routes and functions, the component graph, a form to call functions, the database with an SQL field, jobs, recent requests with their times, signing in as a test user, and a page generated from a table.

## Who can open it

Studio, hot reloading and source maps (they hold the text of your `.lyne` files) are for you, at this computer. In production they don't exist.

- The address bar says `localhost`, a name that ends in `.localhost`, `127.0.0.1` or `[::1]`.
- Other computers and other sites' pages are refused.
- So are visitors of a tunnel or proxy that says whom it connects for, as ngrok and cloudflared do. It connects from this computer too, so Lyn also reads the address it passes on, in `X-Forwarded-For`, `X-Real-IP`, `CF-Connecting-IP`, `True-Client-IP`, `X-Client-IP`, `X-Cluster-Client-IP`, `Fly-Client-IP` or `Forwarded`, and the name in `X-Forwarded-Host`. Studio's 403 says which header it was. `trustedProxies` changes nothing here.

### Tunnels and proxies

**What passes on no address opens Studio to everybody it lets in**: Lyn can't tell its visitors from you. Never put one of these in front of `lyne dev` where others can reach it:

- a raw TCP forward: `ssh -R`, `ngrok tcp`, or a port forwarded in a router
- a proxy that isn't set to pass the address on, such as nginx with only `proxy_pass`

A proxy on this computer has to send the name you browse to and the visitor's address. In nginx:

```nginx
proxy_set_header Host $host;
proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
```

Apache passes the address on by itself; add `ProxyPreserveHost On`.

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

`kind` is `page`, `layout` or `component`. A context's `kind` is `client` and its `id` is `client:key`: Lyn Erlang has one kind of context, which the server can give a value and the page shares. Every Lyn port answers in this shape and draws it with the same view, `priv/studio-graph.js`.
