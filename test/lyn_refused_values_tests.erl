%% A value behind a condition that the server's part of refuses isn't sent, however state is mixed into it; and when
%% the state changes, the browser shows what the server would draw with that state.
-module(lyn_refused_values_tests).
-include_lib("eunit/include/eunit.hrl").
-export([given/1]).

%% {Name, code after `N = state(..)`, sent to a visitor who may, sent to one who may not}. A, B and C are the secrets,
%% Kind is <<"two">>, Rows are open for a visitor who may, All are open for everyone. {..} is what the page shows.
forms() ->
    [
        {a, "", "case May andalso N < 5 of true -> A; false -> <<>> end", "A", ""},
        {b, "", "case N < 5 andalso May of true -> A; false -> <<>> end", "A", ""},
        {c, "", "case (not May) orelse N > 5 of true -> <<>>; false -> A end", "A", ""},
        {d, "", "case N < 5 of true -> case May of true -> A; false -> <<>> end; false -> <<>> end", "A", ""},
        {e, "", "<b title={case May andalso N < 5 of true -> A; false -> <<>> end}>x</b>", "A", ""},
        {f, "", "case May andalso N < 5 of true -> <button onClick={fun() -> M := A end}>x</button>; false -> <<>> end", "A", ""},
        {g, "X = case N < 5 andalso May of true -> A; false -> <<>> end,", "X", "A", ""},
        {h, "X = case N < 5 of true -> case May of true -> A; false -> <<>> end; false -> <<>> end,", "X", "A", ""},
        {j, "", "case N < 5 of true -> case Kind of <<\"one\">> -> A; <<\"two\">> -> B; _ -> C end; false -> <<>> end", "B", "B"},
        {j2, "", "case {Kind, N < 5} of {<<\"one\">>, true} -> A; {<<\"two\">>, true} -> B; {_, true} -> C; _ -> <<>> end", "B", "B"},
        {k, "", "[case maps:get(<<\"open\">>, R) andalso N < 5 of true -> <b>{A}</b>; false -> <<>> end || R <- Rows]", "A", ""},
        {w, "", "[case maps:get(<<\"open\">>, R) andalso May andalso N < 5 of true -> <b>{A}</b>; false -> <<>> end || R <- All]", "A", ""},
        {q, "", "if N < 5, May -> A; true -> <<>> end", "A", ""},
        {q2, "", "if not (N < 5 andalso May) -> <<>>; true -> A end", "A", ""},
        {q3, "", "if N > 5; not May -> <<>>; true -> A end", "A", ""},
        {q4, "", "if N > 5 orelse not May -> <<>>; N < 5 -> A; true -> <<>> end", "A", ""},
        {q5, "", "case N of X when X < 5, May -> A; _ -> <<>> end", "A", ""},
        {r, "Show = N < 5 andalso May, X = case Show of true -> A; false -> <<>> end,", "X", "A", ""},
        {r2, "Show = fun() -> N < 5 andalso May end,", "case Show() of true -> A; false -> <<>> end", "A", ""},
        {r3, "Show = fun(Ok, What) -> case Ok andalso N < 5 of true -> <b>{What}</b>; false -> <<>> end end,", "[Show(May, A), Show(true, B)]", "AB", "B"},
        {t, "", "May andalso N < 5 andalso A", "A", ""},
        {t2, "", "(not May) orelse N > 5 orelse A", "A", ""},
        {u, "", "case {May, N < 5} of {true, true} -> A; _ -> <<>> end", "A", ""},
        {u2, "", "case {May, N} of {false, _} -> <<>>; {_, 9} -> <<>>; {Ok, _} when Ok -> A end", "A", ""},
        {x, "", "case (May andalso N < 5) =:= true of true -> A; false -> <<>> end", "A", ""},
        {x2, "", "case (May and (N < 5)) =/= true of true -> <<>>; _ -> A end", "A", ""},
        {x3, "", "begin Show = May andalso N < 5, case Show of true -> A; false -> <<>> end end", "A", ""},
        {x4, "", "case case N < 5 of true -> May; false -> false end of true -> A; false -> <<>> end", "A", ""},
        {z, "", "case May andalso N < 5 of true -> <b title={A}>{N}{A}</b>; false -> <<>> end", "A", ""},
        %% both ways round: what is shown instead isn't sent to those who don't see it
        {o, "", "case May andalso N < 5 of true -> A; false -> case May of true -> B; false -> C end end", "AB", "C"},
        {o2, "", "case May orelse N < 5 of true -> A; false -> B end", "A", "AB"},
        %% one refusal doesn't take what another place shows
        {v, "", "[case May andalso N < 5 of true -> A; false -> <<>> end, case N > 5 of true -> A; false -> B end]", "AB", "AB"},
        %% lists in other words
        {k2, "", "lists:map(fun(R) -> case maps:get(<<\"open\">>, R) andalso N < 5 of true -> <b>{A}</b>; false -> <<>> end end, Rows)", "A", ""},
        {k3, "Row = fun(R) -> case maps:get(<<\"open\">>, R) of true when N < 5 -> <b title={A}>{maps:get(<<\"id\">>, R)}</b>; _ -> <<>> end end,", "lists:map(Row, Rows)", "A", ""},
        {k4, "Row = fun(R) -> case maps:get(<<\"open\">>, R) andalso N < 5 of true -> <b>{A}</b>; _ -> <<>> end end,", "[Row(R) || R <- Rows]", "A", ""},
        {k5, "", "[<b>{A}</b> || R <- Rows, maps:get(<<\"open\">>, R), N < 5]", "A", ""},
        {k6, "", "[<b>{A}{Id + N}</b> || #{<<\"open\">> := true, <<\"id\">> := Id} <- Rows]", "A", ""},
        {k7, "Shown = [R || R <- Rows, maps:get(<<\"id\">>, R) > N],", "[case R of #{<<\"open\">> := true} -> <b>{A}</b>; _ -> <i>{maps:get(<<\"id\">>, R)}</i> end || R <- Shown]", "A", ""},
        {k8, "Shown = lists:filter(fun(R) -> maps:get(<<\"open\">>, R) andalso maps:get(<<\"id\">>, R) > N end, Rows),", "[<b>{A}</b> || _ <- lists:reverse(Shown)]", "A", ""},
        {k9, "Shown = lists:filter(fun(R) -> maps:get(<<\"id\">>, R) > N end, Rows),",
            "[case maps:get(<<\"open\">>, R) of true -> <b>{I}{A}</b>; false -> <i>{I}</i> end || {I, R} <- lists:enumerate(Shown)]", "A", ""},
        %% (one row is open, another is new: none is both)
        {k10, "", "[case maps:get(<<\"id\">>, R) =:= 1 of true -> case maps:get(<<\"id\">>, S) =:= 2 of true when N < 5 -> A; _ -> <<>> end; false -> <<>> end || R <- All, S <- [R]]", "", ""},
        {k11, "", "[case maps:get(<<\"id\">>, R) =:= 1 andalso N < 5 of true -> [case maps:get(<<\"id\">>, S) =:= 2 andalso May of true -> <b>{A}</b>; false -> <u>{B}</u> end || S <- All]; false -> <<>> end || R <- All]", "AB", "B"},
        {k12, "", "lists:foldl(fun(R, Sum) -> case maps:get(<<\"open\">>, R) andalso N < 5 of true -> <<Sum/binary, A/binary>>; false -> Sum end end, <<>>, Rows)", "A", ""},
        {k13, "", "[case maps:get(<<\"open\">>, R) andalso N < 5 of true -> <b>{A}</b>; false -> <<>> end || R <- case N of 0 -> Rows ++ Rows; _ -> Rows end]", "A", ""},
        {z2, "X = case May andalso N < 5 of true -> <b>{A}</b>; false -> <u>{N}</u> end,", "X", "A", ""},
        {k15, "", "[case maps:get(<<\"open\">>, R) of true -> <b>{A}</b>; false -> <i>{N}</i> end || R <- case N < 5 of true -> Rows; false -> [] end]", "A", ""},
        {k14, "", "[case N < 5 of true -> <b>{A}</b>; false -> <<>> end || _ <- Rows]", "A", "A"}
    ].

%% The whole answer of the component behind a condition
answers() ->
    [
        {i, "case N > 5 orelse not May of true -> <main><p>no</p><button class=\"to\" onClick={fun() -> N := (N + 9) rem 18 end}>{N}</button></main>;"
            " false -> <main><button class=\"to\" onClick={fun() -> N := (N + 9) rem 18 end}>{N}</button><i>{A}</i></main> end", "A", ""},
        {s, "case May of false -> <main><button class=\"to\" onClick={fun() -> N := (N + 9) rem 18 end}>{N}</button></main>;"
            " true -> <main><button class=\"to\" onClick={fun() -> N := (N + 9) rem 18 end}>{N}</button><i>{A}</i></main> end", "A", ""}
    ].

source(Name, Before, Answer) ->
    unicode:characters_to_binary([
        "-module(refused_", Name, ").\n-page(\"/\").\nview() ->\n"
        "    N = state(lyn_refused_values_tests:given(start)),\n    M = state(<<>>),\n    May = lyn_refused_values_tests:given(may),\n"
        "    A = <<\"SECRET\", \"-A\">>, B = <<\"SECRET\", \"-B\">>, C = <<\"SECRET\", \"-C\">>,\n    Kind = lists:last([<<\"one\">>, <<\"two\">>]),\n"
        "    All = [#{<<\"id\">> => I, <<\"open\">> => true} || I <- [1, 2]],\n    Rows = [#{<<\"id\">> => I, <<\"open\">> => May} || I <- [1, 2]],\n"
        "    _ = {A, B, C, Kind, All, Rows, M},\n    ", Before, "\n    ", Answer, ".\n"]).

given(What) ->
    maps:get(What, get(given)).

draw(Module, May, Start) ->
    put(given, #{may => May, start => Start}),
    lyn_component_registry:reset_page_usage(),
    Html = lyn_html:render_children(Module:view()),
    {Html, lyn_component_registry:page_js(#{})}.

secrets(Text) ->
    case re:run(Text, <<"SECRET-([A-Z])">>, [global, {capture, [1], list}]) of
        {match, Found} -> lists:usort(lists:append(lists:append(Found)));
        nomatch -> ""
    end.

%% The markup, the state and the scripts
sent({Html, Js}) -> secrets([Html, Js]).

forms_test_() ->
    {setup, fun() -> {ok, _} = application:ensure_all_started(lyn) end, [
        {atom_to_list(Name), {timeout, 60, fun() -> check(Name, Src, Allowed, Refused) end}}
        || {Name, Src, Allowed, Refused} <-
            [{Name, source(atom_to_list(Name), Before, ["<main><button class=\"to\" onClick={fun() -> N := (N + 9) rem 18 end}>{N}</button><i>{", Shown, "}</i><u>{M}</u></main>"]), Allowed, Refused}
             || {Name, Before, Shown, Allowed, Refused} <- forms()]
            ++ [{Name, source(atom_to_list(Name), "", Answer), Allowed, Refused} || {Name, Answer, Allowed, Refused} <- answers()]
    ]}.

check(Name, Src, Allowed, Refused) ->
    #{module := Module} = lyn_file_compiler:compile_and_load(Src, #{file => <<(atom_to_binary(Name))/binary, ".lyne">>}),
    [begin
        {Html, Js} = Page = draw(Module, May, Start),
        ?assertEqual({may, May, start, Start, sent, Sent}, {may, May, start, Start, sent, sent(Page)}),
        {Other, _} = draw(Module, May, 9 - Start),
        {ok, #{<<"result">> := [Here, There, Back, Told]}} = lyn_test:browser_eval(
            <<"<!DOCTYPE html><html><head><title></title></head><body>", Html/binary, "<script data-lyn-components>", Js/binary, "</script></body></html>">>,
            <<"
            const clean = (el) => el.innerHTML.replace(/<!--[^]*?-->/g, '').replace(/<script[^]*?<\\/script>/g, '').replace(/ data-pe-[a-z]+(=\"[^\"]*\")?/g, '');
            const parsed = (html) => { const d = document.createElement('div'); d.innerHTML = html; return clean(d.querySelector('main')); };
            const seen = [], look = () => clean(document.querySelector('main')), press = async () => { document.querySelector('.to').click(); await flush(); await flush(); };
            const own = parsed(", (lyn_json:encode(Html))/binary, "), other = parsed(", (lyn_json:encode(Other))/binary, ");
            seen.push([look(), own]); await press(); seen.push([look(), other]); await press(); seen.push([look(), own]);
            if (", (integer_to_binary(Start))/binary, " > 5) await press();
            const b = document.querySelector('i button'); if (b) { b.click(); await flush(); }
            seen.push(b ? document.querySelector('u').textContent : null);
            return seen;">>),
        [?assert(Browser =:= Server orelse begin ?debugFmt("~p ~p ~p~n server:  ~ts~n browser: ~ts", [Name, May, Start, Server, Browser]), false end) || [Browser, Server] <- [Here, There, Back]],
        ?assertEqual(case Name =:= f andalso May of true -> <<"SECRET-A">>; false -> null end, Told)
     end || {May, Sent} <- [{true, Allowed}, {false, Refused}], Start <- [0, 9]].

%% ---- What isn't about one yes or no

sent_by(Name, Source) ->
    {ok, _} = application:ensure_all_started(lyn),
    #{module := Module} = lyn_file_compiler:compile_and_load(iolist_to_binary(["-module(refused_", Name, ").\n", Source]), #{file => <<"refused.lyne">>}),
    sent(draw(Module, true, 0)).

-define(SECRETS, "    N = state(0),\n    A = <<\"SECRET\", \"-A\">>, B = <<\"SECRET\", \"-B\">>, C = <<\"SECRET\", \"-C\">>, _ = {A, B, C},\n").

%% Each secret goes with the rows that show it: the condition has to hold for one row as a whole
rows_test() ->
    Page = fun(Rows) -> sent_by("rows", ["-page(\"/\").\nview() ->\n", ?SECRETS,
        "    Rows = ", Rows, ",\n"
        "    <ul onClick={fun() -> N := N + 1 end}>{[<li key={Id}>{case Open of true when N < 5, New -> A; true -> B; _ when N > 5 -> C; _ -> N end}</li>"
        " || #{<<\"id\">> := Id, <<\"open\">> := Open, <<\"new\">> := New} <- Rows]}</ul>.\n"]) end,
    Row = fun(Id, Open, New) -> io_lib:format("#{<<\"id\">> => ~p, <<\"open\">> => ~p, <<\"new\">> => ~p}", [Id, Open, New]) end,
    ?assertEqual("AB", Page(["[", Row(1, true, true), "]"])),
    ?assertEqual("B", Page(["[", Row(1, true, false), "]"])),
    ?assertEqual("BC", Page(["[", Row(1, true, false), ", ", Row(2, false, true), "]"])),
    ?assertEqual("C", Page(["[", Row(1, false, true), "]"])),
    %% nobody there, and a row without the key: neither shows anything
    ?assertEqual("", Page("[]")),
    ?assertEqual("", Page("[#{<<\"id\">> => 1}]")).

%% What a handler of a row sends to the server is read when the row has that handler
handlers_of_rows_test() ->
    Page = fun(Open) -> sent_by("row_handlers", ["-rpc.\nsave(X, Y) -> {X, Y}.\n-page(\"/\").\nview() ->\n", ?SECRETS,
        "    Rows = [#{<<\"id\">> => 1, <<\"open\">> => ", Open, "}],\n"
        "    <ul>{[case maps:get(<<\"open\">>, R) of true -> <button onClick={fun() -> N := N + 1, save(A, maps:get(<<\"id\">>, R)) end}>go</button>;"
        " false -> <button onClick={fun() -> save(B, N) end}>ask</button> end || R <- Rows]}</ul>.\n"]) end,
    ?assertEqual("A", Page("true")),
    ?assertEqual("B", Page("false")).

%% In a handler, state changes between two lines: a test of it says nothing about the next one
state_changes_in_a_handler_test() ->
    ?assertEqual("AB", sent_by("changes", ["-page(\"/\").\nview() ->\n", ?SECRETS,
        "    M = state(<<>>),\n    <button title={M} onClick={fun() ->\n"
        "        case N < 1 of true -> N := N + 1, case N < 1 of true -> M := B; false -> M := A end; false -> ok end\n    end}>{N}</button>.\n"])).

%% A permission in a list and beside state, in an attribute and in a condition
permissions_test() ->
    Page = fun(Mine) ->
        {ok, _} = application:ensure_all_started(lyn),
        lyn_state:put_req(current_user, #{<<"id">> => 1, <<"permissions">> => Mine}),
        try
            sent_by("permitted", ["-page(\"/\").\nview() ->\n", ?SECRETS,
                "    Rows = [#{<<\"needs\">> => <<\"edit\">>}, #{<<\"needs\">> => <<\"never\">>}],\n"
                "    <main onClick={fun() -> N := N + 1 end}>{N}{case can(<<\"see\">>) andalso N < 5 of true -> A; false -> <<>> end}"
                "{[<b permission={maps:get(<<\"needs\">>, R)}>{case N of 0 -> B; _ -> N end}</b> || R <- Rows]}"
                "{case N < 5 andalso (not is_allowed(<<\"edit\">>)) of true -> C; false -> <<>> end}</main>.\n"])
        after
            lyn_state:put_req(current_user, undefined)
        end
    end,
    ?assertEqual("C", Page([])),
    ?assertEqual("AC", Page([<<"see">>])),
    ?assertEqual("B", Page([<<"edit">>])).

%% What a component is given stands behind the same conditions. What the component does with it isn't looked at.
components_test() ->
    Page = fun(May) -> sent_by("given", ["-component.\npill(#{<<\"text\">> := T, <<\"n\">> := N}) -> <b>{T}{N}</b>.\n-page(\"/\").\nview() ->\n", ?SECRETS,
        "    May = lists:member(", May, ", [1]),\n"
        "    <main onClick={fun() -> N := N + 1 end}>{case May andalso N < 5 of true -> <Pill text={A} n={N} />; false -> <Pill text={C} n={N} /> end}</main>.\n"]) end,
    ?assertEqual("AC", Page("1")),
    ?assertEqual("C", Page("2")).

%% Only the fields of a map that are read, each where it is read
fields_test() ->
    Page = fun(May) -> sent_by("fields", ["-page(\"/\").\nview() ->\n", ?SECRETS,
        "    User = #{<<\"may\">> => lists:member(", May, ", [1]), <<\"phone\">> => A, <<\"mail\">> => B, <<\"pay\">> => C},\n"
        "    <main onClick={fun() -> N := N + 1 end}>{case User of #{<<\"may\">> := true, <<\"phone\">> := Phone} when N < 5 -> Phone; _ -> maps:get(<<\"mail\">>, User) end}</main>.\n"]) end,
    ?assertEqual("AB", Page("1")),
    ?assertEqual("B", Page("2")).
