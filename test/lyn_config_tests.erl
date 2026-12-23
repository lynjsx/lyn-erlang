-module(lyn_config_tests).

%% lyn.json and .env as people really write them: broken, half-typed, with old and new keys, Windows line endings,
%% and folders outside ASCII.

-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

project(Name, Json) ->
    Dir = lyn_test:tmp_dir(Name),
    ok = filelib:ensure_path(Dir),
    case Json of
        none -> ok;
        _ -> ok = file:write_file(filename:join(Dir, "lyn.json"), Json)
    end,
    Dir.

load(Json) ->
    Dir = project("config", Json),
    try lyn_config:load(Dir) after file:del_dir_r(Dir) end.

refused(Json) ->
    try load(Json) of
        Cfg -> {loaded, Cfg}
    catch error:{lyn_config_error, Why} -> Why
    end.

no_lyn_json_test() ->
    Cfg = load(none),
    ?assertEqual([<<"ui">>], Cfg#lyn_config.sources),
    ?assertEqual(<<"ui/pages">>, Cfg#lyn_config.pages),
    ?assertEqual(<<"ui/components">>, Cfg#lyn_config.components),
    ?assertEqual(<<"database/app.sqlite">>, Cfg#lyn_config.db_path),
    ?assertEqual(8080, Cfg#lyn_config.port),
    ?assertEqual(undefined, Cfg#lyn_config.name),
    ?assertEqual(undefined, Cfg#lyn_config.bootstrap),
    ?assertEqual(<<"spa">>, Cfg#lyn_config.navigation),
    ?assertEqual(#{}, Cfg#lyn_config.mail).

invalid_json_test() ->
    [begin
         Why = refused(J),
         ?assert(is_binary(Why)),
         ?assertMatch({_, {_, _}}, {J, binary:match(Why, <<"lyn.json is not a JSON object">>)})
     end || J <- [<<>>, <<"{">>, <<"{\"name\": ">>, <<"[]">>, <<"[\"ui\"]">>, <<"\"ui\"">>, <<"42">>, <<"null">>,
                  <<"{\"a\": 1,}">>, <<"{'name': 'x'}">>, <<"{\"name\": \"a\"} trailing">>, <<0, 1, 2>>, <<255, 254>>]].

unreadable_lyn_json_test() ->
    %% A folder where the file should be
    Dir = project("config_dir", none),
    ok = filelib:ensure_path(filename:join(Dir, "lyn.json")),
    try
        ?assertError({lyn_config_error, <<"can't read ", _/binary>>}, lyn_config:load(Dir))
    after file:del_dir_r(Dir) end.

%% A key with a wrong value is named, its default is used, and the other keys still count
wrong_types_test() ->
    Cases = [
        {<<"{\"name\": 5}">>, <<"\"name\" is the app's name, a string">>},
        {<<"{\"name\": \"  \"}">>, <<"\"name\" is the app's name, a string">>},
        {<<"{\"name\": [\"a\"]}">>, <<"\"name\" is the app's name, a string">>},
        {<<"{\"title\": {\"x\": 1}}">>, <<"\"title\" is the app's name, a string">>},
        {<<"{\"pages\": {}}">>, <<"\"pages\" is a string">>},
        {<<"{\"pages\": false}">>, <<"\"pages\" is a string">>},
        {<<"{\"components\": 1.5}">>, <<"\"components\" is a string">>},
        {<<"{\"database\": \"\"}">>, <<"\"database\" is a string">>},
        {<<"{\"migrations\": [\"a\"]}">>, <<"\"migrations\" is a string">>},
        {<<"{\"cache\": true}">>, <<"\"cache\" is a string">>},
        {<<"{\"navigation\": \"pjax\"}">>, <<"\"navigation\" is \"spa\" or \"mpa\"">>},
        {<<"{\"navigation\": 1}">>, <<"\"navigation\" is a string">>},
        {<<"{\"port\": \"http\"}">>, <<"\"port\" is a port number (1-65535)">>},
        {<<"{\"port\": -1}">>, <<"\"port\" is a port number (1-65535)">>},
        {<<"{\"port\": 65536}">>, <<"\"port\" is a port number (1-65535)">>},
        {<<"{\"port\": 9007199254740993}">>, <<"\"port\" is a port number (1-65535)">>},
        {<<"{\"port\": 80.5}">>, <<"\"port\" is a port number (1-65535)">>},
        {<<"{\"port\": [8080]}">>, <<"\"port\" is a port number (1-65535)">>},
        {<<"{\"debug\": \"maybe\"}">>, <<"\"debug\" is true or false">>},
        {<<"{\"studio\": 2}">>, <<"\"studio\" is true or false">>},
        {<<"{\"admin\": {}}">>, <<"\"admin\" is true or false">>},
        {<<"{\"hotReload\": []}">>, <<"\"hotReload\" is true or false">>},
        {<<"{\"mail\": []}">>, <<"\"mail\" is an object">>},
        {<<"{\"services\": \"billing\"}">>, <<"\"services\" is an object">>},
        {<<"{\"limits\": 5}">>, <<"\"limits\" is an object">>},
        {<<"{\"oauth\": true}">>, <<"\"oauth\" is an object">>},
        {<<"{\"storage\": 1}">>, <<"\"storage\" is an object">>},
        {<<"{\"trustedProxies\": \"10.0.0.1\"}">>, <<"\"trustedProxies\" is a list of addresses">>},
        {<<"{\"trustedProxies\": [1]}">>, <<"\"trustedProxies\" is a list of addresses">>},
        {<<"{\"sessionTtl\": -1}">>, <<"\"sessionTtl\" is a number of seconds">>},
        {<<"{\"sessionTtl\": \"a day\"}">>, <<"\"sessionTtl\" is a number of seconds">>},
        {<<"{\"csp\": 5}">>, <<"\"csp\" is a string">>},
        {<<"{\"secret\": 12345}">>, <<"\"secret\" is a string">>}
    ],
    Default = load(<<"{}">>),
    [begin
         <<"{", Pair/binary>> = J,
         Cfg = load(<<"{\"host\": \"kept\", ", Pair/binary>>),
         ?assertEqual({J, [<<"lyn.json: ", Want/binary>>]}, {J, Cfg#lyn_config.problems}),
         %% Everything else as if the key weren't there, and nothing of the wrong value left in `extra`
         [Key] = maps:keys(lyn_json:decode(J)),
         ?assertEqual({J, false}, {J, maps:is_key(Key, Cfg#lyn_config.extra)}),
         Same = Cfg#lyn_config{root = Default#lyn_config.root, secret = Default#lyn_config.secret, problems = [],
                               extra = maps:with([<<"host">>], Cfg#lyn_config.extra)},
         Expected = Default#lyn_config{host = <<"kept">>, extra = #{<<"host">> => <<"kept">>}},
         ?assertEqual({J, []}, {J, [{A, B} || {A, B} <- lists:zip(tuple_to_list(Expected), tuple_to_list(Same)), A =/= B]})
     end || {J, Want} <- Cases],
    %% Two wrong keys: both are named
    ?assertMatch([<<"lyn.json: \"name\"", _/binary>>, <<"lyn.json: \"port\"", _/binary>>],
                 lists:sort((load(<<"{\"name\": 5, \"port\": \"x\"}">>))#lyn_config.problems)),
    %% The next project read by this process starts without them
    ?assertEqual([], (load(<<"{}">>))#lyn_config.problems).

%% Three keys stop the app: without them it would run as another app than the one that was meant (without its pages,
%% without the sign-in its bootstrap sets up, or in development mode with Studio open)
keys_that_stop_test() ->
    Cases = [
        {<<"{\"sources\": 5}">>, <<"\"sources\" is a list of folders, like [\"ui\"]">>},
        {<<"{\"sources\": [\"ui\", 1]}">>, <<"\"sources\" is a list of folders, like [\"ui\"]">>},
        {<<"{\"sources\": [\"\"]}">>, <<"\"sources\" is a list of folders, like [\"ui\"]">>},
        {<<"{\"sources\": true}">>, <<"\"sources\" is a list of folders, like [\"ui\"]">>},
        {<<"{\"env\": 1}">>, <<"\"env\" is \"dev\" or \"production\"">>},
        {<<"{\"env\": \"\"}">>, <<"\"env\" is \"dev\" or \"production\"">>},
        {<<"{\"bootstrap\": 5}">>, <<"\"bootstrap\" is the path of an Erlang file, like \"app/bootstrap.erl\"">>},
        {<<"{\"bootstrap\": \"\"}">>, <<"\"bootstrap\" is the path of an Erlang file, like \"app/bootstrap.erl\"">>}
    ],
    [?assertEqual({J, <<"lyn.json: ", Want/binary>>}, {J, refused(J)}) || {J, Want} <- Cases].

%% APP_ENV, which `lyne new` writes into .env: "production" there is production, "dev" doesn't undo lyn.json's
app_env_test() ->
    Saved = [{N, os:getenv(N)} || N <- ["APP_ENV", "LYN_ENV"]],
    Dir = project("config_env", <<"{\"secret\": \"0123456789abcdef0123456789abcdef\"}">>),
    Prod = fun(Json, Env) ->
        ok = file:write_file(filename:join(Dir, "lyn.json"), lyn_json:encode(Json#{<<"secret">> => <<"0123456789abcdef0123456789abcdef">>})),
        ok = file:write_file(filename:join(Dir, ".env"), Env),
        [os:unsetenv(N) || {N, _} <- Saved],
        Cfg = lyn_config:load(Dir),
        {lyn_config:is_prod(Cfg), Cfg#lyn_config.studio, Cfg#lyn_config.hot_reload}
    end,
    try
        ?assertEqual({false, true, true}, Prod(#{}, <<>>)),
        ?assertEqual({false, true, true}, Prod(#{}, <<"APP_ENV=local\n">>)),
        [?assertEqual({E, {true, false, false}}, {E, Prod(#{}, <<"APP_ENV=", E/binary, "\n">>)}) || E <- [<<"production">>, <<"prod">>, <<" PRODUCTION ">>]],
        ?assertEqual({true, false, false}, Prod(#{<<"env">> => <<"production">>}, <<"APP_ENV=dev\n">>)),
        %% With a comment behind it, after a byte order mark, beside a letter that isn't UTF-8: still production
        [?assertEqual({E, {true, false, false}}, {E, Prod(#{}, E)})
         || E <- [<<"APP_ENV=\"production\" # live\n">>, <<"APP_ENV='production'# live\n">>, <<"APP_ENV=production # live\n">>, <<"APP_ENV=production\t# live\n">>,
                  <<"APP_ENV=\"production\"\t# say \"live\"\n">>, <<16#EF, 16#BB, 16#BF, "APP_ENV=production\n">>, <<"export\tAPP_ENV=production\n">>,
                  <<"# caf", 16#E9, "\nAPP_ENV=production # caf", 16#E9, "\n">>, <<"A=1\rAPP_ENV=production\r">>, <<"LYN_ENV=\nAPP_ENV=production\n">>]],
        %% LYN_ENV is asked first
        ?assertEqual({false, true, true}, Prod(#{}, <<"APP_ENV=production\nLYN_ENV=dev\n">>)),
        ?assertEqual({true, false, false}, Prod(#{}, <<"APP_ENV=dev\nLYN_ENV=production\n">>)),
        %% The names of a developer's computer, in any case; every other name is production, and that is said
        [?assertEqual({E, {false, true, true}}, {E, Prod(#{}, <<"APP_ENV=", E/binary, "\n">>)})
         || E <- [<<"development">>, <<"dev">>, <<"Local">>, <<"test">>, <<" TESTING ">>, <<>>]],
        [begin
             Notice = {lyn_config, notice, <<Said/binary, " counts as production. Where you develop, write local, development or test">>},
             _ = persistent_term:erase(Notice),
             ?assertEqual({E, {true, false, false}}, {E, Prod(Json, E)}),
             ?assert(persistent_term:get(Notice, false))
         end || {Json, E, Said} <- [
             {#{}, <<"APP_ENV=staging\n">>, <<"APP_ENV=staging">>},
             {#{}, <<"APP_ENV=\" Developement \"\n">>, <<"APP_ENV=Developement">>},
             {#{}, <<"LYN_ENV=preview\nAPP_ENV=dev\n">>, <<"LYN_ENV=preview">>},
             {#{}, <<"APP_ENV=é\n"/utf8>>, <<"APP_ENV=é"/utf8>>},
             {#{<<"env">> => <<"staging">>}, <<"APP_ENV=dev\n">>, <<"\"env\" in lyn.json: staging">>}]],
        %% Nothing is said about a name that doesn't count, or about production itself
        Quiet = [{lyn_config, notice, <<"APP_ENV=", V/binary, " counts as production. Where you develop, write local, development or test">>} || V <- [<<"qa">>, <<"production">>]],
        ?assertEqual({false, true, true}, Prod(#{}, <<"LYN_ENV=dev\nAPP_ENV=qa\n">>)),
        ?assertEqual({true, false, false}, Prod(#{}, <<"APP_ENV=production\n">>)),
        ?assertEqual([false, false], [persistent_term:get(Q, false) || Q <- Quiet])
    after
        [case V of false -> os:unsetenv(N); _ -> os:putenv(N, V) end || {N, V} <- Saved],
        file:del_dir_r(Dir)
    end.

%% null is the same as leaving a key out
nulls_are_defaults_test() ->
    Cfg = load(<<"{\"name\": null, \"title\": null, \"sources\": null, \"pages\": null, \"port\": null, \"debug\": null,"
                 " \"bootstrap\": null, \"mail\": null, \"trustedProxies\": null, \"csp\": null, \"sessionTtl\": null,"
                 " \"navigation\": null}">>),
    ?assertEqual(undefined, Cfg#lyn_config.name),
    ?assertEqual([<<"ui">>], Cfg#lyn_config.sources),
    ?assertEqual(<<"ui/pages">>, Cfg#lyn_config.pages),
    ?assertEqual(8080, Cfg#lyn_config.port),
    ?assertEqual(true, Cfg#lyn_config.debug),
    ?assertEqual(undefined, Cfg#lyn_config.bootstrap),
    ?assertEqual(#{}, Cfg#lyn_config.mail),
    ?assertEqual([], Cfg#lyn_config.trusted_proxies),
    ?assertEqual(undefined, Cfg#lyn_config.csp),
    ?assertEqual(86400, Cfg#lyn_config.session_ttl),
    ?assertEqual(<<"spa">>, Cfg#lyn_config.navigation).

accepted_shapes_test() ->
    Cfg = load(<<"{\"name\": \"Caf\\u00e9 \\u2615 </script>\\n\", \"sources\": {\"ui\": \"App\\\\Ui\", \"lib/ui\": \"x\"},"
                 " \"port\": \" 8081 \", \"debug\": \"no\", \"admin\": \"yes\", \"studio\": \"0\", \"sessionTtl\": \"60\","
                 " \"navigation\": \"mpa\", \"trustedProxies\": [\"10.0.0.1\"], \"csp\": \"default-src 'self'\"}">>),
    ?assertEqual(<<"Café ☕ </script>\n"/utf8>>, Cfg#lyn_config.name),
    %% An object's keys are the folders (as ports with namespaces write it)
    ?assertEqual([<<"lib/ui">>, <<"ui">>], Cfg#lyn_config.sources),
    ?assertEqual(8081, Cfg#lyn_config.port),
    ?assertEqual({false, true, false}, {Cfg#lyn_config.debug, Cfg#lyn_config.admin, Cfg#lyn_config.studio}),
    ?assertEqual(60, Cfg#lyn_config.session_ttl),
    ?assertEqual(<<"mpa">>, Cfg#lyn_config.navigation),
    ?assertEqual([<<"10.0.0.1">>], Cfg#lyn_config.trusted_proxies),
    ?assertEqual(<<"default-src 'self'">>, Cfg#lyn_config.csp),
    ?assertEqual([<<"ui">>], (load(<<"{\"sources\": \"ui\"}">>))#lyn_config.sources),
    %% An empty secret, URL or CSP is none
    Empty = load(<<"{\"csp\": \"\", \"redisUrl\": \"\", \"serviceSecret\": \"\"}">>),
    ?assertEqual({undefined, undefined, <<>>}, {Empty#lyn_config.csp, Empty#lyn_config.redis_url, Empty#lyn_config.service_secret}),
    %% Port 0: any free port
    ?assertEqual(0, (load(<<"{\"port\": 0}">>))#lyn_config.port),
    ?assertEqual(<<"ssr">>, (load(<<"{\"navigation\": \"ssr\"}">>))#lyn_config.navigation).

%% Keys lyn-erlang doesn't know are kept (for the app) and change nothing
unknown_keys_test() ->
    Cfg = load(<<"{\"name\": \"Shop\", \"namespace\": \"App\\\\Ui\", \"frobnicate\": [1, {\"x\": null}], \"\": 1}">>),
    ?assertEqual(<<"Shop">>, Cfg#lyn_config.name),
    ?assertEqual([1, #{<<"x">> => null}], maps:get(<<"frobnicate">>, Cfg#lyn_config.extra)),
    ?assertEqual(8080, Cfg#lyn_config.port).

%% Nearly one of Lyn's: said, for "env" misspelled would leave Studio open on a server
misspelled_keys_test() ->
    Notice = fun(K, Meant) -> {lyn_config, notice, <<"lyn.json: \"", K/binary, "\" isn't one of Lyn's settings: did you mean \"", Meant/binary, "\"?">>} end,
    Wrong = [Notice(<<"evn">>, <<"env">>), Notice(<<"databse">>, <<"database">>), Notice(<<"trustedproxies">>, <<"trustedProxies">>)],
    [persistent_term:erase(N) || N <- Wrong],
    Before = [K || {{lyn_config, notice, _} = K, _} <- persistent_term:get()],
    _ = load(<<"{\"evn\": \"production\", \"databse\": \"x\", \"trustedproxies\": [], \"namespace\": \"App\", \"tests\": 1, \"\": 1, \"port\": 8080}">>),
    ?assertEqual(lists:sort(Wrong), lists:sort([K || {{lyn_config, notice, _} = K, _} <- persistent_term:get()] -- Before)).

%% Old and new keys together: the new one wins, and nothing is said about the old one
old_and_new_keys_test() ->
    Notice = {lyn_config, notice, <<"lyn.json: \"title\" is now \"name\"">>},
    _ = persistent_term:erase(Notice),
    Both = load(<<"{\"title\": \"Old\", \"name\": \"New\", \"hot_reload\": false, \"hotReload\": true,"
                  " \"storage_dir\": \"old\", \"storageDir\": \"new\"}">>),
    ?assertEqual(<<"New">>, Both#lyn_config.name),
    ?assert(Both#lyn_config.hot_reload),
    ?assertEqual(<<"new">>, Both#lyn_config.storage_dir),
    ?assertEqual(false, persistent_term:get(Notice, false)),
    %% Only the old ones: still read, and said once
    Old = load(<<"{\"title\": \"Old\", \"hot_reload\": false, \"storage_dir\": \"old\"}">>),
    ?assertEqual(<<"Old">>, Old#lyn_config.name),
    ?assertNot(Old#lyn_config.hot_reload),
    ?assertEqual(<<"old">>, Old#lyn_config.storage_dir),
    ?assert(persistent_term:get(Notice, false)).

bootstrap_test() ->
    %% app/bootstrap.erl is picked up when lyn.json doesn't name a bootstrap file
    Dir = project("config_boot", <<"{}">>),
    try
        ?assertEqual(undefined, (lyn_config:load(Dir))#lyn_config.bootstrap),
        ok = filelib:ensure_path(filename:join(Dir, "app")),
        ok = file:write_file(filename:join([Dir, "app", "bootstrap.erl"]), <<"-module(bootstrap).\n">>),
        ?assertEqual(<<"app/bootstrap.erl">>, (lyn_config:load(Dir))#lyn_config.bootstrap),
        %% The older place still works, with a notice
        Notice = {lyn_config, notice, <<"lyn.json: the bootstrap file now goes in app/ (\"bootstrap\": \"app/bootstrap.erl\")">>},
        _ = persistent_term:erase(Notice),
        ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"bootstrap\": \"bootstrap.erl\"}">>),
        ?assertEqual(<<"bootstrap.erl">>, (lyn_config:load(Dir))#lyn_config.bootstrap),
        ?assert(persistent_term:get(Notice, false))
    after file:del_dir_r(Dir) end.

%% Windows editors: CRLF line endings and a byte order mark
windows_files_test() ->
    Dir = project("config_win", <<16#EF, 16#BB, 16#BF, "{\r\n  \"name\": \"Shop\",\r\n  \"port\": 8090\r\n}\r\n">>),
    ok = file:write_file(filename:join(Dir, ".env"),
                         <<"# comment\r\nLYN_CFG_T_A=one\r\nexport LYN_CFG_T_B = \"two words\" \r\n\r\nLYN_CFG_T_C='x=y'\r\n"
                           "LYN_CFG_T_D=Caf\xc3\xa9 \xe2\x98\x95 cr\xc3\xa8me\r\nLYN_CFG_T_E=\xff\xfe\r\nnot a line\r\nLYN_CFG_T_F=\r\n">>),
    Keys = ["LYN_CFG_T_A", "LYN_CFG_T_B", "LYN_CFG_T_C", "LYN_CFG_T_D", "LYN_CFG_T_E", "LYN_CFG_T_F"],
    try
        Cfg = lyn_config:load(Dir),
        ?assertEqual({<<"Shop">>, 8090}, {Cfg#lyn_config.name, Cfg#lyn_config.port}),
        ?assertEqual(<<"one">>, lyn_config:env(<<"LYN_CFG_T_A">>)),
        ?assertEqual(<<"two words">>, lyn_config:env(<<"LYN_CFG_T_B">>)),
        ?assertEqual(<<"x=y">>, lyn_config:env(<<"LYN_CFG_T_C">>)),
        ?assertEqual(<<"Café ☕ crème"/utf8>>, lyn_config:env(<<"LYN_CFG_T_D">>)),
        ?assertEqual(<<"Café ☕ crème"/utf8>>, lyn_config:dotenv_value(<<"LYN_CFG_T_D">>)),
        %% A line that isn't UTF-8 is read as Latin-1
        ?assertEqual(<<"ÿþ"/utf8>>, lyn_config:env(<<"LYN_CFG_T_E">>)),
        ?assertEqual(undefined, lyn_config:env(<<"LYN_CFG_T_F">>)),
        ?assertEqual(undefined, lyn_config:dotenv_value(<<"PATH">>)),
        ?assertEqual(undefined, lyn_config:dotenv_value(not_a_key)),
        Masked = maps:from_list([{K, V} || #{<<"key">> := K, <<"value">> := V} <- lyn_config:env_masked()]),
        ?assertEqual(<<"Ca••••••••me"/utf8>>, maps:get(<<"LYN_CFG_T_D">>, Masked)),
        ?assertEqual(<<"••••••••"/utf8>>, maps:get(<<"LYN_CFG_T_A">>, Masked)),
        ?assertEqual(<<>>, maps:get(<<"LYN_CFG_T_F">>, Masked))
    after
        [os:unsetenv(K) || K <- Keys],
        file:del_dir_r(Dir)
    end.

%% Where a value ends: at its closing quote, or at a comment
%% "database" written as an address is that file, not a new, empty one with the address as its name.
database_address_test() ->
    Dir = lyn_test:tmp_dir("config"),
    ok = filelib:ensure_path(Dir),
    Path = fun(Given) ->
        ok = file:write_file(filename:join(Dir, "lyn.json"), [<<"{\"database\": \"">>, Given, <<"\"}">>]),
        (lyn_config:load(Dir))#lyn_config.db_path
    end,
    try
        [?assertEqual({Given, Want}, {Given, Path(Given)}) || {Given, Want} <- [
            {<<"sqlite:database/app.sqlite">>, <<"database/app.sqlite">>}, {<<"sqlite://data/app.sqlite">>, <<"data/app.sqlite">>},
            {<<"SQLite3:///var/app.sqlite">>, <<"/var/app.sqlite">>}, {<<"file:app.sqlite?mode=rw">>, <<"app.sqlite">>},
            {<<"data/a:b.sqlite">>, <<"data/a:b.sqlite">>}, {<<"/var/app.sqlite">>, <<"/var/app.sqlite">>}]],
        [?assertError({lyn_config_error, <<"lyn.json: \"database\" is no path", _/binary>>}, Path(Given)) ||
            Given <- [<<"mysql://root@localhost/shop">>, <<"postgres://localhost/shop">>, <<"sqlite:">>]],
        %% the file that version 0.2 made of such an address stays in use
        ok = file:write_file(filename:join(Dir, "sqlite:app.sqlite"), <<>>),
        ?assertEqual(<<"sqlite:app.sqlite">>, Path(<<"sqlite:app.sqlite">>))
    after
        file:del_dir_r(Dir)
    end.

env_values_test() ->
    Dir = lyn_test:tmp_dir("config"),
    ok = filelib:ensure_path(Dir),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{}">>),
    Given = [{<<"a#b">>, <<"a#b">>}, {<<"#fff">>, <<"#fff">>}, {<<" # nothing">>, undefined}, {<<"a b # c">>, <<"a b">>}, {<<"\"a # b\"">>, <<"a # b">>},
             {<<"\"a # b\" # c \"d\"">>, <<"a # b">>}, {<<"'it''s'">>, <<"it''s">>}, {<<"\"p\"w\"">>, <<"p\"w">>}, {<<"\"open">>, <<"\"open">>},
             {<<"\"">>, <<"\"">>}, {<<"\"\"">>, undefined}, {<<"voil\xc3\xa0#1">>, <<"voil\xc3\xa0#1">>}, {<<"a=b">>, <<"a=b">>}],
    Set = fun(Text) -> os:unsetenv("LYN_CFG_V"), ok = file:write_file(filename:join(Dir, ".env"), Text), lyn_config:load(Dir) end,
    try
        [begin
             #lyn_config{} = Set([<<"LYN_CFG_V=">>, V, <<"\n">>]),
             ?assertEqual({V, Want}, {V, lyn_config:env(<<"LYN_CFG_V">>)})
         end || {V, Want} <- Given],
        %% UTF-16: no line of it could be read
        [?assertError({lyn_config_error, _}, Set([unicode:encoding_to_bom({utf16, E}), unicode:characters_to_binary(<<"APP_ENV=production\n">>, utf8, {utf16, E})])) || E <- [little, big]]
    after
        os:unsetenv("LYN_CFG_V"),
        file:del_dir_r(Dir)
    end.

%% A masked value never gives most of itself away, and lines that name no variable don't stop the app
env_mask_test() ->
    Dir = lyn_test:tmp_dir("config"),
    ok = filelib:ensure_path(Dir),
    Values = [{<<"LYN_CFG_M7">>, <<"abcdefg">>, <<"••••••••"/utf8>>}, {<<"LYN_CFG_M8">>, <<"abcdefgh">>, <<"ab••••••••gh"/utf8>>},
              {<<"LYN_CFG_M15">>, <<"abcdefghijklmno">>, <<"ab••••••••no"/utf8>>}, {<<"LYN_CFG_M16">>, <<"abcdefghijklmnop">>, <<"abcd••••••••mnop"/utf8>>},
              {<<"LYN_CFG_M0">>, <<>>, <<>>}],
    Keys = [binary_to_list(K) || {K, _, _} <- Values],
    [os:unsetenv(K) || K <- Keys],
    ok = file:write_file(filename:join(Dir, ".env"), [[K, "=", V, "\n"] || {K, V, _} <- Values] ++ [<<"=nameless\nA B=c\nLYN_CFG_NUL=a", 0, "b\n1ST=x\n">>]),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{}">>),
    try
        #lyn_config{} = lyn_config:load(Dir),
        Env = lyn_config:env_masked(),
        [?assertEqual([#{<<"key">> => K, <<"value">> => M, <<"masked">> => V =/= <<>>}], [E || #{<<"key">> := K1} = E <- Env, K1 =:= K]) || {K, V, M} <- Values],
        ?assertEqual(<<>>, lyn_config:dotenv_value(<<"LYN_CFG_M0">>)),
        ?assertEqual([], [K || #{<<"key">> := K} <- Env, lists:member(K, [<<>>, <<"A B">>, <<"LYN_CFG_NUL">>, <<"1ST">>])]),
        %% One that was unset since isn't listed
        os:unsetenv("LYN_CFG_M8"),
        ?assertEqual([], [E || #{<<"key">> := <<"LYN_CFG_M8">>} = E <- lyn_config:env_masked()])
    after
        [os:unsetenv(K) || K <- Keys],
        file:del_dir_r(Dir)
    end.

%% A project folder with spaces and characters outside ASCII: paths stay in it
unicode_folder_test() ->
    Dir = filename:join(lyn_test:tmp_dir("config"), "café ☕ app"),
    ok = filelib:ensure_path(Dir),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"database\": \"data/ä.sqlite\"}"/utf8>>),
    try
        Cfg = lyn_config:load(Dir),
        Root = Cfg#lyn_config.root,
        ?assertEqual(unicode:characters_to_binary(filename:absname(Dir)), Root),
        ?assertEqual(<<Root/binary, "/data/ä.sqlite"/utf8>>, lyn_config:resolve_path(Cfg, Cfg#lyn_config.db_path)),
        ?assertEqual(<<"/abs/ü"/utf8>>, lyn_config:resolve_path(Cfg, <<"/abs/ü"/utf8>>)),
        %% Development's own secret is made inside the project, not in a look-alike folder
        ?assert(filelib:is_regular(filename:join([Dir, ".lyn-cache", "dev.secret"]))),
        ?assertEqual(Cfg, lyn_config:load(unicode:characters_to_binary(Dir)))
    after file:del_dir_r(filename:dirname(Dir)) end.

%% Variables beat lyn.json; junk in a variable leaves lyn.json's value
environment_test() ->
    Vars = ["LYN_ENV", "PORT", "LYN_DEBUG", "LYN_STUDIO", "LYN_SECRET", "LYN_ADMIN", "LYN_HOT"],
    Saved = [{V, os:getenv(V)} || V <- Vars],
    try
        [os:unsetenv(V) || V <- Vars],
        os:putenv("PORT", "not-a-port"),
        os:putenv("LYN_DEBUG", "perhaps"),
        Cfg = load(<<"{\"port\": 8123, \"debug\": false}">>),
        ?assertEqual({8123, false}, {Cfg#lyn_config.port, Cfg#lyn_config.debug}),
        os:putenv("PORT", "9001"),
        ?assertEqual(9001, (load(<<"{\"port\": 8123}">>))#lyn_config.port),
        %% Production: everything for development is off, whatever lyn.json asks for
        os:putenv("LYN_ENV", " Production "),
        os:putenv("LYN_SECRET", "0123456789abcdef0123456789abcdef"),
        Prod = load(<<"{\"studio\": true, \"debug\": true, \"hotReload\": true}">>),
        ?assertEqual(<<"production">>, Prod#lyn_config.env),
        ?assertEqual({false, false, false, false},
                     {Prod#lyn_config.studio, Prod#lyn_config.debug, Prod#lyn_config.hot_reload, Prod#lyn_config.admin}),
        ?assert(lyn_config:is_prod(Prod))
    after
        [case Old of false -> os:unsetenv(V); _ -> os:putenv(V, Old) end || {V, Old} <- Saved]
    end.

%% A bootstrap file that doesn't compile: check names it, and the app doesn't start
broken_bootstrap_test() ->
    Dir = project("config_badboot", <<"{}">>),
    ok = filelib:ensure_path(filename:join(Dir, "app")),
    ok = file:write_file(filename:join([Dir, "app", "bootstrap.erl"]), <<"-module(edge_badboot).\n-export([init/0]).\ninit() -> oops(.\n">>),
    try
        #{errors := Errors} = lyn_project:check_all(Dir),
        ?assertMatch([_ | _], [F || {F, _} <- Errors, binary:match(F, <<"app/bootstrap.erl">>) =/= nomatch]),
        ?assertThrow({lyn_compile_error, _}, lyn_project:load(Dir))
    after file:del_dir_r(Dir) end.
