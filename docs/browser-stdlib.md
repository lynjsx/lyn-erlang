# Erlang in the browser

Handlers, and what a page shows from state, run in the browser. These functions work there; a page gets only those it uses. They give the same as on the server, errors included: `hd([])` is `badarg` in both. `maps:put(a, 1, [1, 2])` is `{badmap, [1, 2]}`, `#{} ++ [3]` is `badarg`: the handler stops there, the state stays as it was, and the browser's console says what was given.

Erlang leaves the order of a map's keys open. In `.lyne` files `maps:keys`, `maps:values`, `maps:to_list` and `maps:fold`, `json_encode`, and maps as `class` and `style` have one order, on the server and in the browser: whole numbers by size, then the other keys by their text, whether they are atoms or binaries. To show another order, sort the list, or start with a list of pairs.

- **`lists`**: `all`, `any`, `append`, `concat`, `delete`, `droplast`, `duplicate`, `enumerate`, `filter`, `filtermap`, `flatmap`, `flatten`, `foldl`, `foldr`, `foreach`, `join`, `keyfind`, `keysort`, `last`, `map`, `max`, `member`, `min`, `nth`, `nthtail`, `partition`, `reverse`, `search`, `seq`, `sort`, `sublist`, `sum`, `uniq`, `usort`, `zip`
- **`maps`**: `filter`, `find`, `fold`, `from_list`, `get`, `is_key`, `keys`, `map`, `merge`, `new`, `put`, `remove`, `size`, `to_list`, `update_with`, `values`, `with`, `without`
- **`string`**: `equal`, `find`, `is_empty`, `length`, `lowercase`, `pad`, `prefix`, `replace`, `reverse`, `slice`, `split`, `titlecase`, `to_float`, `to_integer`, `trim`, `uppercase`
- **`binary`**: `copy`, `match`, `part`, `replace`, `split`
- **`math`**: `ceil`, `floor`, `log`, `pow`, `sqrt`
- **`erlang`**: the type tests and number functions, `length`, `byte_size`, `map_size`, `tuple_size`, `element`, `hd`, `tl`, `integer_to_binary`, `binary_to_integer`, `float_to_binary`, `binary_to_float`, `iolist_to_binary`, `error`, `throw`
- **Lyn's own**, without a module name: `classes`, `number_format`, `sprintf`, `slugify`, `humanize`, `to_string`, `trim`, `strtolower`, `strtoupper`, `strlen` (bytes), `str_contains`, `str_starts_with`, `str_ends_with`, `json_encode`, `json_decode`, `rawurlencode`, `escape_html`, `can`, `z_index`, `z_index_next`, `z_index_current`, `z_index_release`

```erlang
-module(price_tag).

-component.
price_tag() ->
    Cents = state(1250),
    <button class={classes([<<"price">>, {<<"high">>, Cents > 2000}])} onClick={fun() -> Cents := Cents + 500 end}>
        {number_format(Cents / 100, 2)} {sprintf(<<"(%d cents)">>, Cents)}
    </button>.
```

The browser's own objects work in handlers: `E.target.value`, `E.dataTransfer`, `document`, `window`, `localStorage`.
