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

A text in quotes is plain text, as in HTML: `pattern="\d+"` has its backslash. `\"` is a quote in it. `&amp;`, `&lt;`, `&gt;`, `&quot;`, `&copy;`, `&nbsp;`, `&hellip;`, `&mdash;`, `&rarr;` and other common names, and numbers like `&#8364;`, stand for their characters, in quotes and between tags; a name that Lyn doesn't know is shown as written. `title={<<"two\nlines">>}` takes an Erlang text. A comment is `{/* … */}`, or braces with only Erlang comments (`%% …`) in them.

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

A branch that the server rules out (`case IsAdmin of ...`, `can(...)`, `permission="..."`) isn't drawn, and its data isn't sent. That holds when state is in the same condition too: the server works out the part that it knows, and state never changes what that part says.

```erlang
-module(salary).

-component.
salary(#{<<"staff">> := Staff, <<"may">> := May, <<"budget">> := Budget}) ->
    Open = state(false),
    <section>
        <button onClick={fun() -> Open := not Open end}>Details</button>
        {case May andalso Open of true -> <p>{Budget}</p>; false -> undefined end}
        <ul>{[case maps:get(<<"leaver">>, P) andalso Open of
                true -> <li>{maps:get(<<"name">>, P)}: of {Budget}</li>;
                false -> <li>{maps:get(<<"name">>, P)}</li>
              end || P <- Staff]}</ul>
    </section>.
```

`Budget` is in the page of a visitor who may see it, or when one of the staff is a leaver; in every other page it is nowhere, whatever `Open` is. The same goes for `orelse`, `if`, guards, patterns (`case {May, Open} of {true, true} -> ...`), a name for the condition (`Show = May andalso Open`), local funs, filters of a list, attributes and handlers.

What is sent, also when a condition hides it:

- **A list that the browser draws**, with everything its rows hold: `Staff` above goes out whole, `leaver` included. Take out what a visitor may not see in the function that loads the rows, or give the component only the fields it needs.
- **What a component is given**, where it is drawn: `<Card secret={S} open={Open} />` sends `S` even if `card` doesn't show it. Put the condition around `<Card>`.
- **What depends on state alone**: `Open andalso Budget` sends `Budget`, for the browser has to show it without asking. Fetch it with a [server function](#server-functions) when it is asked for.
- **Rows that are in state**, or that `maps:map/2`, `maps:fold/3` and the like go through: the server doesn't know what a row will be, so a condition about the row counts as "maybe". One about `May` still holds.
- **Text written in the component** (`<<"like this">>`) is part of its code, which every visitor gets. A secret comes from the server's settings or its database.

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

## Before the script starts

A page is there before its script runs, and somebody may type at once. What they typed, ticked or chose stays when the component starts, and the component's `onInput` and `onChange` get it, so its state and the field agree.

## HTML that you trust

`{Value}` is always escaped. `<div html={Html}></div>` and `lyn:raw(Html)` aren't: only for markup you wrote or cleaned.
