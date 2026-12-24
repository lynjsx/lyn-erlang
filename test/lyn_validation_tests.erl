-module(lyn_validation_tests).
-include_lib("eunit/include/eunit.hrl").

ok(Value, Rules) ->
    case lyn_validation:validate(#{<<"x">> => Value}, #{<<"x">> => Rules}) of
        {ok, _} -> true;
        {error, #{<<"x">> := [_ | _]}} -> false
    end.

sizes_test() ->
    %% characters of a text
    ?assertEqual([true, true, false], [ok(<<"žluť"/utf8>>, R) || R <- [<<"min:4">>, <<"max:4">>, <<"max:3">>]]),
    ?assertEqual([true, false], [ok(T, <<"max:3">>) || T <- [<<"150">>, <<"1500">>]]),
    %% the value of a number, from JSON or from a form
    ?assertEqual([true, false, false, false, true], [ok(V, <<"integer|max:99">>) || V <- [99, 150, <<"150">>, <<"-x">>, <<"5">>]]),
    ?assertEqual([true, false], [ok(V, <<"integer|min:18">>) || V <- [<<"18">>, <<"5">>]]),
    ?assertEqual([true, false], [ok(V, [float, {between, 1, 5}]) || V <- [<<"4.5">>, <<"5.5">>]]),
    ?assertEqual([true, false], [ok(V, <<"array|max:2">>) || V <- [[1, 2], [1, 2, 3]]]).

empty_test() ->
    ?assertEqual([true, true, false, false], [ok(V, R) || {V, R} <- [{<<>>, <<"min:3">>}, {undefined, <<"email">>}, {<<"  ">>, <<"required">>}, {undefined, <<"required">>}]]).

only_fields_with_rules_test() ->
    ?assertEqual({ok, #{<<"a">> => 1}}, lyn_validation:validate(#{<<"a">> => 1, <<"role">> => <<"admin">>}, #{<<"a">> => <<"integer">>})),
    ?assertEqual({ok, #{a => 1}}, lyn_validation:validate(#{a => 1, b => 2}, #{<<"a">> => integer})).

mistakes_in_rules_test() ->
    ?assertError({unknown_rule, <<"requird">>}, lyn_validation:validate(#{}, #{<<"x">> => <<"requird|max:3">>})),
    ?assertError({unknown_rule, sting}, ok(<<"a">>, [sting])),
    ?assertEqual(false, ok(7, [{regex, <<"^a">>}])).

%% ---------------------------------------------------------------------------------------------
%% Each rule: what it lets through, and what it says about the rest

errors(Data, Rules) ->
    case lyn_validation:validate(Data, #{<<"x">> => Rules}) of {ok, _} -> []; {error, #{<<"x">> := E}} -> E end.

types_test() ->
    Check = fun(Rules, Good, Bad, Message) ->
        [?assertEqual({Rules, V, []}, {Rules, V, errors(#{<<"x">> => V}, Rules)}) || V <- Good],
        [?assertEqual({Rules, V, [Message]}, {Rules, V, errors(#{<<"x">> => V}, Rules)}) || V <- Bad]
    end,
    Check(<<"string">>, [<<"a">>], [1, true, #{}, [1]], <<"x must be a string">>),
    [Check(R, [1, <<"-7">>], [1.5, <<"1.5">>, <<"1 ">>, true, [1]], <<"x must be an integer">>) || R <- [<<"int">>, <<"integer">>]],
    [Check(R, [1, 1.5, <<"2">>, <<"2.5">>], [<<"two">>, true, #{a => 1}], <<"x must be a number">>) || R <- [<<"float">>, <<"number">>]],
    [Check(R, [true, false], [<<"yes">>, 2, [1]], <<"x must be a boolean">>) || R <- [<<"boolean">>, <<"bool">>]],
    Check(<<"array">>, [[1]], [<<"a">>, #{a => 1}], <<"x must be a list">>),
    Check(<<"email">>, [<<"a@b.co">>], [<<"a@b">>, <<"a@b.co\n">>, <<"a b@c.de">>, 5], <<"x must be a valid email address">>),
    Check(<<"url">>, [<<"https://a.b/c?d=1">>, <<"HTTP://a">>], [<<"javascript:alert(1)">>, <<"https://a\nb">>, <<" https://a">>, <<"//a">>, 5], <<"x must be a valid URL">>),
    Check(<<"in:a,b,3">>, [<<"a">>, <<"3">>, 3, a], [<<"c">>, <<"a,b">>, 4, 1.5], <<"x has an invalid value">>),
    Check([{in, [1, two, "three"]}], [1, <<"1">>, <<"two">>, <<"three">>], [<<"four">>], <<"x has an invalid value">>),
    Check(<<"not_in:root,admin">>, [<<"ann">>], [<<"root">>, admin], <<"x is not allowed">>),
    Check([{regex, <<"^[a-z]+\\z">>}], [<<"abc">>], [<<"abc\n">>, <<"A">>, 5], <<"x format is invalid">>),
    Check([<<"regex:^[a-z]+\\z">>], [<<"abc">>], [<<"A">>], <<"x format is invalid">>),
    %% `nullable`, and a field that isn't there
    [?assertEqual({V, []}, {V, errors(#{<<"x">> => V}, <<"nullable|email">>)}) || V <- [null, nil, undefined, <<>>, []]],
    ?assertEqual([<<"x is required">>], errors(#{<<"x">> => []}, <<"required|array">>)).

confirmed_test() ->
    ?assertEqual([], errors(#{<<"x">> => <<"p">>, <<"x_confirmation">> => <<"p">>}, <<"confirmed">>)),
    [?assertEqual([<<"x confirmation does not match">>], errors(D#{<<"x">> => <<"p">>}, <<"required|confirmed">>)) || D <- [#{}, #{<<"x_confirmation">> => <<"q">>}, #{<<"x_confirmation">> => null}]].

%% Bytes of a form that aren't text: an answer, not a crash
not_text_test() ->
    ?assertEqual([], errors(#{<<"x">> => <<255, 254>>}, <<"required|string|max:2">>)),
    ?assertEqual([<<"x must be at most 1">>], errors(#{<<"x">> => <<255, 254>>}, <<"max:1">>)),
    ?assertEqual([<<"x must be an integer">>], errors(#{<<"x">> => <<255>>}, <<"integer|min:1">>)).

in_the_database_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    {ok, _} = lyn_db:connect(<<":memory:">>),
    try
        ok = lyn_db:exec_raw(<<"CREATE TABLE v (id INTEGER PRIMARY KEY, email TEXT); INSERT INTO v VALUES (1, 'a@b.co');">>),
        E = fun(V, R) -> errors(#{<<"x">> => V}, R) end,
        ?assertEqual([[<<"x has already been taken">>], [], [<<"x has already been taken">>], []], [E(V, R) || {V, R} <- [{<<"a@b.co">>, <<"unique:v,email">>}, {<<"' OR 1=1 --">>, <<"unique:v,email">>}, {1, <<"unique:v">>}, {2, <<"unique:v">>}]]),
        ?assertEqual([[], [<<"x does not exist">>], [], [<<"x does not exist">>]], [E(V, R) || {V, R} <- [{<<"a@b.co">>, <<"exists:v,email">>}, {<<"' OR 1=1 --">>, <<"exists:v,email">>}, {1, <<"exists:v">>}, {2, <<"exists:v">>}]])
    after lyn_db:close() end.

raised_test() ->
    ?assertEqual(#{<<"x">> => 1}, lyn_validation:validate_or_throw(#{<<"x">> => 1, <<"y">> => 2}, #{<<"x">> => <<"required">>})),
    ?assertThrow({lyn_rpc_error, 422, <<"Validation failed">>, #{<<"x">> := [<<"x is required">>]}}, lyn_validation:validate_or_throw(#{}, #{<<"x">> => <<"required">>})).
