-module(lyn_config_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% What .env says: LYN_ENV above all, as an app that takes production for development opens Studio to its visitors.

%% The configuration of an app with this .env; the variables of the test are gone before and after
with_env(Text, Fun) ->
    Names = ["LYN_ENV", "LYN_CFG_V", "LYN_CFG_W"],
    Before = [{K, os:getenv(K)} || K <- Names],
    Dir = lyn_test:tmp_dir("config"),
    ok = filelib:ensure_path(Dir),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{}">>),
    ok = file:write_file(filename:join(Dir, ".env"), Text),
    [os:unsetenv(K) || K <- Names],
    try Fun(lyn_config:load_file(Dir), Dir)
    after
        [case V of false -> os:unsetenv(K); _ -> os:putenv(K, V) end || {K, V} <- Before],
        file:del_dir_r(Dir)
    end.

production_test() ->
    Modes = fun(Text) -> with_env(Text, fun(#lyn_config{studio = S, debug = D, hot_reload = H} = C, _) -> {lyn_config:is_prod(C), S, D, H} end) end,
    ?assertEqual({false, true, true, true}, Modes(<<"LYN_ENV=dev # production is on the server\n">>)),
    %% All of them, so that a failure names each that is read wrong
    ?assertEqual([], [E || E <- [
        <<"LYN_ENV=production\n">>, <<"LYN_ENV=\"production\"\n">>, <<"LYN_ENV = 'production' \n">>, <<"export LYN_ENV=production\n">>, <<"A=1\r\nLYN_ENV=production\r\nB=2\r\n">>,
        <<"LYN_ENV=production # live\n">>, <<"LYN_ENV=production\t# live\n">>, <<"LYN_ENV=\"production\" # live\n">>, <<"LYN_ENV='production' # it's live\n">>,
        <<"LYN_ENV=\"production\"# say \"live\"\n">>, <<"LYN_ENV=\"production\" # live\r\n">>, <<16#EF, 16#BB, 16#BF, "LYN_ENV=production\n">>, <<"export\tLYN_ENV=production\n">>,
        <<"A=1\rLYN_ENV=production\r">>], Modes(E) =/= {true, false, false, false}]).

%% Where a value ends: at its closing quote, or at a comment
values_test() ->
    Read = fun(V) -> with_env([<<"LYN_CFG_V=">>, V, <<"\nLYN_CFG_W=next\n">>], fun(_, _) -> {lyn_config:env(<<"LYN_CFG_V">>), lyn_config:env(<<"LYN_CFG_W">>)} end) end,
    [?assertEqual({V, {Want, <<"next">>}}, {V, Read(V)}) || {V, Want} <- [
        {<<"a#b">>, <<"a#b">>}, {<<"#fff">>, <<"#fff">>}, {<<" # nothing">>, undefined}, {<<"a b # c">>, <<"a b">>}, {<<"\"a # b\"">>, <<"a # b">>},
        {<<"\"a # b\" # c \"d\"">>, <<"a # b">>}, {<<"'it''s'">>, <<"it''s">>}, {<<"\"p\"w\"">>, <<"p\"w">>}, {<<"\"open">>, <<"\"open">>},
        {<<"\"">>, <<"\"">>}, {<<"\"\"">>, undefined}, {<<"\" a \"">>, <<" a ">>}, {<<"a=b">>, <<"a=b">>}]].

%% A file that is there but can't be read stops the app; it would run in development. One that isn't there is fine.
unreadable_test() ->
    with_env(<<>>, fun(_, Dir) ->
        Env = filename:join(Dir, ".env"),
        ok = file:delete(Env),
        ?assertMatch(#lyn_config{}, lyn_config:load_file(Dir)),
        ok = file:make_dir(Env),
        ?assertError({lyn_config_error, <<"can't read ", _/binary>>}, lyn_config:load_file(Dir))
    end).
