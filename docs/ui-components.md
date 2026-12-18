# Helpers for markup

```erlang
-module(notice).

-component.
notice(Props) ->
    Open = state(true),
    <div class={classes([<<"notice">>, {<<"open">>, Open}])} style={<<"z-index: ", (integer_to_binary(z_index(<<"toast">>)))/binary>>}>
        {humanize(maps:get(<<"kind">>, Props, <<"new_message">>))}
        <button onClick={fun() -> Open := false end}>Close</button>
    </div>.
```

- `classes/1`: texts, `{Class, Condition}` and maps. A condition counts only if it is `true`.
- `z_index/1,2`: `base` 0, `sticky` 100, `dropdown` 200, `overlay` 300, `drawer` 400, `modal` 500, `popover` 600, `toast` 700, `tooltip` 800. `z_index_next/1` goes on top of those that are open, `z_index_release/2` gives the place back.
- `number_format/1,2,4`, `slugify/1`, `humanize/1` and the [text functions](browser-stdlib.md).
- `lyn_ui:csrf_input/0`: the hidden field for [forms that post](endpoints.md).
