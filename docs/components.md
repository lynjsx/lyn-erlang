# Components

Every function in a `.lyne` file that returns markup is a component. One without state, handlers or other browser code sends no JavaScript.

## State and events

```erlang
-module(counter_card).

-component.
counter(Props) ->
    Count = state(maps:get(<<"start">>, Props, 0)),
    Doubled = Count * 2,
    <div class="counter">
        <p>{Count} (2x: {Doubled})</p>
        <button disabled={Count =:= 0} onClick={fun() -> Count := Count - 1 end}>-</button>
        <button onClick={fun() -> Count := Count + 1 end}>+</button>
    </div>.

-page("/").
index() -> <main><Counter start={3} /></main>.
```

A component is a tag in CamelCase: `size_check` is `<SizeCheck />`, in this file or another one. Its attributes come as a map with binary keys, what stands between its tags as `<<"children">>`.

`{Count, SetCount} = state(0)` gives a setter too: `SetCount(Count + 1)`, the same as `Count := Count + 1` and `set(Count, Count + 1)`.

## Computed values

A plain variable that reads state is computed: the browser works it out again after each change, like `Doubled` above. The body of a component can also change a `state(...)` variable with `:=`. Then that variable is computed too:

```erlang
-module(crowd_level).

-component.
crowd_level() ->
    Count = state(0),
    Level = state(<<"low">>),
    case Count > 2 of
        true -> Level := <<"high">>;
        false -> ok
    end,
    <button onClick={fun() -> Count := Count + 1 end}>{Count} is {Level}</button>.
```

This is the same as `Level = case Count > 2 of true -> <<"high">>; false -> <<"low">> end`. `state(...)` gives the value that `Level` has before the body changes it. If the body reads no state for it, the value is worked out once, on the server.

- Change such a variable in one place: in the body or in event handlers. Both is an error, with the file and line. If handlers have to change it, compute a second variable from it.
- The body can do this at its top level and in the branches of `case` and `if`. In a `fun`, a list comprehension or a `try` it is an error.
- `Level = ...` after `Level = state(...)` is an error: in Erlang, `=` would only compare.
- The body can't change `context(...)`, `live(...)` or `call(...)`. Event handlers can.

## Conditions

`case` and `if` work between tags, in attributes and as the whole answer of a component, with patterns and guards. What the server draws first and what the browser draws later is the same.

```erlang
-module(size_hint).

-component.
size_hint() ->
    Points = state(0),
    case Points of
        0 -> <button onClick={fun() -> Points := 8 end}>Estimate</button>;
        N when N > 5 -> <p>{N} points: split it up. <button onClick={fun() -> Points := 0 end}>Again</button></p>;
        N -> <p>{N} points: fine</p>
    end.
```

A branch that the server rules out (`case IsAdmin of ...`, `can(...)`, `permission="..."`) isn't sent at all, and neither is its data.

## Lists

```erlang
-module(task_list).

-component.
task_list(#{<<"tasks">> := Tasks}) ->
    Dragged = state(undefined),
    <ul>
        {[<li key={Id} draggable="true" class={classes([{<<"lifted">>, Dragged =:= Id}])}
              onDragStart={fun(E) -> Dragged := Id, E.dataTransfer.setData(<<"text/plain">>, integer_to_binary(Id)) end}>
            {maps:get(<<"title">>, T)}
          </li> || #{<<"id">> := Id} = T <- Tasks]}
    </ul>.
```

Give each item a `key`, so that the browser moves it instead of drawing it again.

## Server functions

```erlang
-module(notes).

-rpc.
-auth(true).
add_note(Text) ->
    lyn_query:insert(lyn_query:from(<<"notes">>), #{<<"body">> => Text}),
    lyn_query:get(lyn_query:from(<<"notes">>)).

-component.
note_form() ->
    Draft = state(<<>>),
    Notes = state([]),
    <form onSubmit={fun(E) -> E.preventDefault(), Notes := add_note(Draft), Draft := <<>> end}>
        <input value={Draft} onInput={fun(E) -> Draft := E.target.value end} />
        <button type="submit">Add</button>
        <ul>{[<li key={maps:get(<<"id">>, N)}>{maps:get(<<"body">>, N)}</li> || N <- Notes]}</ul>
    </form>.
```

A browser can call a function only if it is marked `-rpc.` **and** browser code of the app calls it. Every other one is the same 404 as one that isn't there. Calling one without `-rpc.` from a handler is a compile error. Check the user in the function: anybody can send the request without the page.

## `call`: loading, errors, progress

```erlang
-module(stats).

-route({get, "/api/stats"}).
read_stats() -> #{<<"users">> => 12}.

-component.
stats_card() ->
    {Data, Loading, Err, Run} = call(<<"/api/stats">>, #{initial => #{}}),
    <div>
        <button disabled={Loading} onClick={fun() -> Run() end}>Refresh</button>
        <p>{case Err of undefined -> maps:get(<<"users">>, Data, 0); _ -> <<"Not available">> end}</p>
    </div>.
```

## HTML that you trust

`{Value}` is always escaped. `<div html={Html}></div>` and `lyn:raw(Html)` aren't: only for markup you wrote or cleaned.
