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
