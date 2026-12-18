# Shared state on a page

Components that name the same context share its value: a change in one shows in all.

```erlang
-module(shop).

-component.
buy_button(#{<<"sku">> := Sku}) ->
    Cart = context(<<"cart">>, #{}),
    <button onClick={fun() -> Cart := maps:put(Sku, maps:get(Sku, Cart, 0) + 1, Cart) end}>Buy</button>.

-component.
cart_badge() ->
    Cart = context(<<"cart">>, #{}),
    <span>{lists:sum(maps:values(Cart))}</span>.

-page("/shop").
shop() ->
    lyn:provide(<<"cart">>, #{<<"tea">> => 1}),
    <main><CartBadge /><BuyButton sku="tea" /></main>.
```

`lyn:provide/2` on the server gives the first value; without it, the default holds.
