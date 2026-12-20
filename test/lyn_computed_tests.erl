-module(lyn_computed_tests).
-include_lib("eunit/include/eunit.hrl").

%% A state() variable that the component's body changes is computed: it works like the same code with a variable for each
%% value. Changing it in a handler too is an error.

-define(MARKUP, "    <section><b>{Level}</b><button onClick={fun() -> Count := Count + 1 end}>{Count}</button></section>.\n").

source(Mod, Body) ->
    unicode:characters_to_binary(["-module(", Mod, ").\n-component.\nindex(Admin) ->\n    Count = state(0),\n", Body]).

js(Body) ->
    {ok, _} = application:ensure_all_started(lyn),
    maps:get(js_code, lyn_file_compiler:compile_source(source("computed", Body), #{file => <<"computed.lyne">>})).

%% The line from the one after Count = state(0), and the message
error_of(Body) ->
    try js(Body) of Js -> Js
    catch throw:{lyn_compile_error, #{line := L, message := M, file := <<"computed.lyne">>}} -> {L - 4, M}
    end.

forms() ->
    [
        {"    Level = state(<<\"low\">>),\n    case Count > 2 of true -> Level := <<\"high\">>; false -> Level := <<\"low\">> end,\n",
         "    Level = case Count > 2 of true -> <<\"high\">>; false -> <<\"low\">> end,\n"},
        {"    Level = state(<<\"low\">>),\n    case Count > 2 of true -> Level := <<\"high\">>; false -> ok end,\n",
         "    Level__1 = <<\"low\">>,\n    Level = case Count > 2 of true -> <<\"high\">>; false -> Level__1 end,\n"},
        {"    Level = state(<<\"low\">>),\n    if Count > 2 -> Level := <<\"high\">>; true -> ok end,\n",
         "    Level__1 = <<\"low\">>,\n    Level = if Count > 2 -> <<\"high\">>; true -> Level__1 end,\n"},
        {"    Level = state(Count),\n    Level := Level * 2,\n    Level := Level + 1,\n",
         "    Level__1 = Count,\n    Level__2 = Level__1 * 2,\n    Level = Level__2 + 1,\n"},
        {"    {Level, SetLevel} = state(1),\n    SetLevel(Count + Level),\n",
         "    Level__1 = 1,\n    Level = Count + Level__1,\n"},
        %% B computed from A
        {"    A = state(1),\n    Level = state(0),\n    A := Count + A,\n    set(Level, A * 2),\n",
         "    A__1 = 1,\n    Level__1 = 0,\n    A = Count + A__1,\n    Level = A * 2,\n"},
        %% Two in one choice, statements in a branch, one choice in another
        {"    A = state(1),\n    Level = state(0),\n    case Count of 1 -> A := 5, Level := A + 1; N when N > 3 -> case N of 4 -> Level := 9; _ -> A := N end; _ -> ok end,\n    Level := Level + A,\n",
         "    A__1 = 1,\n    Level__1 = 0,\n    {A, Level__3} = case Count of 1 -> A__2 = 5, Level__2 = A__2 + 1, {A__2, Level__2};"
         " N when N > 3 -> {A__3, Level__4} = case N of 4 -> {A__1, 9}; _ -> {N, Level__1} end, {A__3, Level__4}; _ -> {A__1, Level__1} end,\n    Level = Level__3 + A,\n"}
    ].

%% What the browser shows for each number of clicks
shown(Mod, Body, Clicks) ->
    {ok, _} = application:ensure_all_started(lyn),
    _ = lyn_file_compiler:compile_and_load(source(Mod, Body), #{file => unicode:characters_to_binary([Mod, ".lyne"])}),
    lyn_component_registry:reset_page_usage(),
    Html = lyn_html:render_children((list_to_atom(Mod)):index(false)),
    Js = lyn_component_registry:page_js(#{}),
    {ok, #{<<"result">> := Seen}} = lyn_test:browser_eval(
        <<"<!DOCTYPE html><html><body>", Html/binary, "<script data-lyn-components>", Js/binary, "</script></body></html>">>,
        iolist_to_binary(["const seen = [document.querySelector('b').textContent];\n"
            "for (let i = 0; i < ", integer_to_list(Clicks), "; i++) { document.querySelector('button').click(); await flush(); seen.push(document.querySelector('b').textContent); }\n"
            "return seen;"])),
    Seen.

each_form_shows_what_plain_variables_show_test_() ->
    [{timeout, 60, fun() ->
        Computed = shown("computed_a" ++ integer_to_list(I), State ++ ?MARKUP, 6),
        ?assertEqual(shown("computed_b" ++ integer_to_list(I), Plain ++ ?MARKUP, 6), Computed),
        ?assert(length(lists:usort(Computed)) > 1)
    end} || {I, {State, Plain}} <- lists:enumerate(forms())].

simple_forms_compile_to_what_plain_variables_compile_to_test() ->
    [?assertEqual(js(Plain ++ ?MARKUP), js(State ++ ?MARKUP)) || {State, Plain} <- lists:droplast(forms())].

if_else_in_the_browser_test() ->
    {State, _} = hd(forms()),
    ?assertEqual([<<"low">>, <<"low">>, <<"low">>, <<"high">>], shown("computed_if", State ++ ?MARKUP, 3)).

the_server_renders_it_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    Src = binary:replace(source("computed_ssr", element(1, hd(forms())) ++ ?MARKUP), <<"state(0)">>, <<"state(3)">>),
    _ = lyn_file_compiler:compile_and_load(Src, #{file => <<"computed_ssr.lyne">>}),
    ?assertNotEqual(nomatch, binary:match(lyn_html:render_children(computed_ssr:index(false)), <<"high">>)).

without_state_it_stays_on_the_server_test() ->
    Body = "    Level = state(<<\"user\">>),\n    case Admin of true -> Level := <<\"admin\">>; false -> ok end,\n" ?MARKUP,
    Js = js(Body),
    [?assertEqual(nomatch, binary:match(string:lowercase(Js), W)) || W <- [<<"level">>, <<"user">>, <<"admin">>]].

%% What only an admin can come to see isn't in a guest's page
a_guest_does_not_get_the_secret_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    Body = "    Secret = lists:reverse(\"TERCES\"),\n    Level = state(<<\"no\">>),\n"
        "    case Admin of true -> case Count > 2 of true -> Level := Secret; false -> ok end; false -> ok end,\n" ?MARKUP,
    _ = lyn_file_compiler:compile_and_load(source("computed_guard", Body), #{file => <<"computed_guard.lyne">>}),
    ?assertEqual(nomatch, binary:match(lyn_html:render_children(computed_guard:index(false)), <<"SECRET">>)),
    ?assertNotEqual(nomatch, re:run(lyn_html:render_children(computed_guard:index(true)), "SECRET|83,69,67")).

markup_between_the_values_has_the_value_of_its_place_test() ->
    Body = "    Level = state(1),\n    Before = <i>{Level}</i>,\n    Level := Level + Count,\n    <section>{Before}<b>{Level}</b><button onClick={fun() -> Count := Count + 1 end}>+</button></section>.\n",
    ?assertEqual([<<"1">>, <<"2">>], shown("computed_between", Body, 1)),
    ?assertNotEqual(nomatch, binary:match(lyn_html:render_children(computed_between:index(false)), <<"<i>1</i>">>)).

changed_in_a_handler_too_test() ->
    State = "    Level = state(1),\n    Level := Count,\n",
    Both = <<"state variable \"Level\" is computed in the component body and also changed in an event handler. Change it in one place: "
        "compute it in the body, or let handlers change it and compute a second variable from it">>,
    [?assertEqual({2, Both}, error_of(Body)) || Body <- [
        State ++ "    <button onClick={fun() -> Level := 0 end}>{Level}</button>.\n",
        State ++ "    <button onClick={fun() -> case Count of 1 -> set(Level, 0); _ -> ok end end}>{Level}</button>.\n",
        State ++ "    <input value={Level} onInput={fun(E) -> Level := E.target.value end} />.\n",
        State ++ "    Reset = fun() -> Level := 0 end,\n    <button onClick={Reset}>{Level}</button>.\n",
        "    {Level, SetLevel} = state(1),\n    SetLevel(Count),\n    <button onClick={fun() -> SetLevel(0) end}>{Level}</button>.\n",
        State ++ "    <ul>{[<li onClick={fun() -> Level := I end}>{I}</li> || I <- [1, Count]]}</ul>.\n"
    ]].

what_cannot_be_computed_test() ->
    ?assertEqual({2, <<"Level is changed while the page is drawn. Change state in an event handler">>},
        error_of("    Level = context(<<\"l\">>, 0),\n    Level := Count,\n" ?MARKUP)),
    ?assertEqual({2, <<"Level is changed while the page is drawn. Change state in an event handler">>},
        error_of("    Level = live(<<\"l\">>, 0),\n    Level := Count,\n" ?MARKUP)),
    ?assertEqual({2, <<"Level is changed while the page is drawn. Change state in an event handler">>},
        error_of("    {Level, _} = call(<<\"/l\">>),\n    Level := Count,\n" ?MARKUP)),
    ?assertEqual({2, <<"`:=` changes state, and Level isn't state (Level = state(...))">>},
        error_of("    Level = 1,\n    Level := Count,\n" ?MARKUP)),
    ?assertEqual({2, <<"Level has a value, and `=` only compares with it. Write `Level := ...` to compute it in the component's body">>},
        error_of("    Level = state(1),\n    Level = case Count of 1 -> 2; _ -> Level end,\n" ?MARKUP)),
    ?assertMatch({2, <<"Level can't be computed here. ", _/binary>>},
        error_of("    Level = state(1),\n    _ = [begin Level := X end || X <- [1, Count]],\n" ?MARKUP)),
    ?assertMatch({2, <<"Level can't be computed here. ", _/binary>>},
        error_of("    Level = state(1),\n    try Level := Count catch _:_ -> ok end,\n" ?MARKUP)),
    ?assertMatch({1, <<"context() is a statement of its own", _/binary>>},
        error_of("    Level = state(context(<<\"l\">>, 0)),\n    Level := Count,\n" ?MARKUP)).
