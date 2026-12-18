# Snippets

## A list that is saved on the server

```erlang
-module(notes_page).

-rpc.
add_note(Text) ->
    lyn_query:insert(lyn_query:from(<<"notes">>), #{<<"body">> => Text}),
    all_notes().

all_notes() -> lyn_query:get(lyn_query:from(<<"notes">>)).

-page("/notes").
notes() ->
    Notes = state(all_notes()),
    Draft = state(<<>>),
    <main>
        <form onSubmit={fun(E) -> E.preventDefault(), Notes := add_note(Draft), Draft := <<>> end}>
            <input value={Draft} onInput={fun(E) -> Draft := E.target.value end} />
            <button type="submit" disabled={string:trim(Draft) =:= <<>>}>Save</button>
        </form>
        <ul>{[<li key={maps:get(<<"id">>, N)}>{maps:get(<<"body">>, N)}</li> || N <- Notes]}</ul>
    </main>.
```

## Filter as you type

```erlang
-module(people).

-component.
people(#{<<"names">> := Names}) ->
    Q = state(<<>>),
    Found = [N || N <- Names, str_contains(strtolower(N), strtolower(Q))],
    <div>
        <input placeholder="Search" onInput={fun(E) -> Q := E.target.value end} />
        {case Found of
            [] -> <p>Nobody by that name</p>;
            _ -> <ul>{[<li key={N}>{N}</li> || N <- Found]}</ul>
        end}
    </div>.
```

## A question with two answers: form, answer, form

```erlang
-module(quote).

-rpc.
delivery_days(Postcode) ->
    case string:trim(Postcode) of
        <<"1", _/binary>> -> 1;
        _ -> 3
    end.

-component.
delivery_quote() ->
    Postcode = state(<<>>),
    Days = state(undefined),
    if
        Days =:= undefined ->
            <form onSubmit={fun(E) -> E.preventDefault(), Days := delivery_days(Postcode) end}>
                <input value={Postcode} onInput={fun(E) -> Postcode := E.target.value end} />
                <button type="submit">Ask</button>
            </form>;
        true ->
            <p>{Days} day(s) <button onClick={fun() -> Days := undefined end}>Ask again</button></p>
    end.
```
