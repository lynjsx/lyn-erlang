# Pages, layouts and navigation

## Addresses

Files under `ui/pages/` have the address of their name: `index.lyne` is `/`, `about.lyne` is `/about`, `[id].lyne` is `/:id`, `[...slug].lyne` is `/*slug`. `-page` sets another one, with types:

```erlang
-module(product_page).

-page("/products/:id::int").
show(#{<<"id">> := Id}) ->
    case lyn_query:find(lyn_query:from(<<"products">>), Id) of
        undefined -> lyn_page:redirect(<<"/products">>);
        #{<<"name">> := Name} ->
            lyn_page:title(Name),
            lyn_page:meta(<<"description">>, <<"About ", Name/binary>>),
            <h1>{Name}</h1>
    end.
```

Types are `int`, `float` and `bool`; without one it is text. An address that doesn't fit the type is a 404.

## Layouts and the 404 page

```erlang
-module(site_layout).

-layout.
layout(Props) ->
    <div>
        <nav><a href="/">Home</a> <a href="/products">Products</a></nav>
        {maps:get(<<"children">>, Props)}
    </div>.
```

`layout.lyne` holds for the pages in its folder and below it, and so do its guards. `not_found.lyne` with `-not_found.` is the page for a 404.

## Redirects

`lyn_page:redirect/1,2` ends the page: nothing after it runs, in a layout too. It stays on this site, so a `?next=` from the address can't send visitors elsewhere. `lyn_page:redirect_external/1` goes to another site.

## Navigation

`"navigation": "spa"` in `lyn.json` (the default) changes pages without loading them anew. From a handler: `navigate(<<"/products">>)`.

`lyn_page:head/1` adds markup of your own to `<head>`, `lyn_page:json_ld/1` structured data. `lyn_page:query_param(<<"q">>, <<>>)` reads the address.
