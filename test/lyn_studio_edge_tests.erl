-module(lyn_studio_edge_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").
-compile(nowarn_update_literal).
%% (called by logger)
-export([log/2]).

%% Studio on the edges: bodies that aren't what they should be, names and values that aren't plain ASCII, no
%% database, big tables, the same action twice, paths that try to leave the project, production.

-define(STUDIO, #{<<"x-lyn-studio">> => <<"1">>}).

app_files() ->
    #{
        "lyn.json" => <<"{\"name\": \"Edge\", \"sources\": [\"ui\"], \"database\": \"database/app.sqlite\", "
                        "\"services\": {\"billing\": \"http://127.0.0.1:9\", \"search\": {\"url\": \"http://127.0.0.1:8\"}}}">>,
        "ui/pages/layout.lyne" => <<"-module(edge_layout).\n-layout.\nlayout(#{<<\"children\">> := C}) -> <div>{C}</div>.\n">>,
        "ui/pages/index.lyne" => <<"
-module(edge_index).
-page(\"/\").
-auth(true).
-rate_limit({30, 60}).
index() ->
    N = state(0),
    <main><button onClick={fun() -> N := hello(<<\"x\">>) end}>Hi</button></main>.

-rpc.
-middleware(edge_mw).
hello(Name) when is_binary(Name) -> <<\"hi \", Name/binary>>.

-rpc.
-service(\"billing\").
charge(Amount) -> Amount.
">>,
        "app/edge_mw.erl" => <<"-module(edge_mw).\n-export([call/2]).\ncall(Req, Next) -> Next(Req).\n">>,
        "ui/api/files.lyne" => <<"
-module(edge_files).
-route({get, \"/files/*path\"}).
file(P) -> P.

-route({get, \"/items/:id::int\"}).
-permission(<<\"items.read\">>).
item(P) -> P.
">>
    }.

with_app(Fun) -> with_app(app_files(), Fun).
with_app(Files, Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    try lyn_db:close() catch _:_ -> ok end,
    %% A space in the folder's name too
    Dir = lyn_test:tmp_dir("studio edge"),
    maps:foreach(fun(F, Text) ->
        Path = filename:join(Dir, F),
        ok = filelib:ensure_dir(Path),
        ok = file:write_file(Path, Text)
    end, Files),
    lyn_studio:configure(#{}),
    %% (what an example's bootstrap of another test set)
    lyn_auth:set_user_loader(undefined),
    lyn_auth:set_accounts_resolver(undefined),
    try
        Fun(lyn_test:new(Dir), Dir)
    after
        lyn_studio:configure(#{}),
        try lyn_db:close() catch _:_ -> ok end,
        os:cmd("chmod -R u+w '" ++ Dir ++ "'"),
        file:del_dir_r(Dir)
    end.

connect(Dir) -> {ok, _} = lyn_db:connect(filename:join(Dir, "database/app.sqlite")).

status(R) -> maps:get(status, R).
json(R) -> maps:get(json, R).
header(R, H) -> maps:get(H, maps:get(headers, R), undefined).
err(R) -> maps:get(<<"error">>, json(R)).

sget(C, Action) -> sget(C, Action, #{}).
sget(C, Action, Headers) -> lyn_test:get(C, <<"/_lyn/studio/api/", Action/binary>>, #{headers => Headers}).
spost(C, Action, Body) -> spost(C, Action, Body, ?STUDIO).
spost(C, Action, Body, Headers) -> lyn_test:post_json(C, <<"/_lyn/studio/api/", Action/binary>>, Body, #{headers => Headers}).
%% A raw body, as it arrives
sraw(C, Action, Raw) ->
    lyn_test:dispatch(C, <<"POST">>, <<"/_lyn/studio/api/", Action/binary>>, Raw,
                      #{headers => ?STUDIO#{<<"content-type">> => <<"application/json">>}}).

%% ---------------------------------------------------------------------------------------------
%% The page and the guards

page_paths_test() ->
    with_app(fun(C, _) ->
        ?assertEqual(200, status(lyn_test:get(C, <<"/_lyn/studio/">>))),
        Post = lyn_test:post_json(C, <<"/_lyn/studio">>, #{}),
        ?assertEqual(405, status(Post)),
        ?assertEqual(<<"GET, HEAD">>, header(Post, <<"allow">>)),
        ?assertEqual(404, status(lyn_test:get(C, <<"/_lyn/studio/other">>))),
        %% A call and a frame from another origin
        ?assertEqual(403, status(sget(C, <<"ui/remote">>, ?STUDIO#{<<"host">> => <<"localhost">>, <<"origin">> => <<"http://evil.example">>}))),
        ?assertEqual(403, status(sget(C, <<"ui/remote/demo?file=a.lyne&demo=b.lyne">>,
                                      #{<<"sec-fetch-site">> => <<"same-origin">>, <<"host">> => <<"localhost">>, <<"origin">> => <<"http://evil.example">>}))),
        %% An Origin of "null" (a sandboxed frame, a file) is no other site's: the contract lets it through
        ?assertEqual(200, status(sget(C, <<"overview">>, #{<<"host">> => <<"localhost">>, <<"origin">> => <<"null">>})))
    end).

%% Headers that no browser sends: refused in the page and in every action, not guessed at, and never a crash
odd_guard_headers_test() ->
    with_app(fun(C, _) ->
        Local = #{<<"host">> => <<"localhost">>},
        Ask = fun(H) -> {status(lyn_test:get(C, <<"/_lyn/studio">>, #{headers => H})), status(sget(C, <<"overview">>, H)),
                         status(spost(C, <<"profiler/clear">>, #{}, maps:merge(?STUDIO, H)))} end,
        [?assertEqual({H, {403, 403, 403}}, {H, Ask(maps:merge(Local, H))}) || H <- [
            %% Sent twice (joined with a comma), and values that don't exist
            #{<<"sec-fetch-site">> => <<"same-origin, cross-site">>}, #{<<"sec-fetch-site">> => <<"cross-site, same-origin">>},
            #{<<"sec-fetch-site">> => <<"cross-site">>}, #{<<"sec-fetch-site">> => <<"CROSS-SITE">>}, #{<<"sec-fetch-site">> => <<"nowhere">>},
            #{<<"sec-fetch-site">> => <<"same-origin", 0>>}, #{<<"sec-fetch-site">> => <<"same-origin", 255>>},
            #{<<"origin">> => <<"http://localhost", 255>>}, #{<<"origin">> => <<"http://localhost:x">>}, #{<<"origin">> => <<"http://localhost:1:2">>},
            #{<<"origin">> => <<"http://evil.example">>}, #{<<"origin">> => <<"http://localhost.evil.example">>},
            #{<<"host">> => <<"localhost", 0>>}, #{<<"host">> => <<"localhost", 255>>}, #{<<"host">> => <<"evil.example">>},
            #{<<"host">> => <<"localhost.evil.example">>}, #{<<"host">> => <<"localhost@evil.example">>}, #{<<"host">> => <<"localhost, evil.example">>}
        ]],
        [?assertEqual({H, {200, 200, 200}}, {H, Ask(maps:merge(Local, H))}) || H <- [
            #{}, #{<<"sec-fetch-site">> => <<"same-origin">>}, #{<<"sec-fetch-site">> => <<" Same-Origin ">>}, #{<<"sec-fetch-site">> => <<"none">>},
            #{<<"origin">> => <<"http://localhost">>}, #{<<"origin">> => <<"http://localhost:">>}, #{<<"host">> => <<"LOCALHOST:8080">>}, #{<<"host">> => <<"shop.localhost">>}]],
        %% Sent, but empty: enough to look, not to change anything
        ?assertEqual({200, 200, 403}, Ask(Local#{<<"sec-fetch-site">> => <<>>}))
    end).

%% Each action that changes something, shows a secret or runs code from elsewhere: only POST (`405` otherwise), only with
%% X-Lyn-Studio, only from Studio's own page. The list is docs/studio-api.md's, so that a new action can't be left out
%% of it by the port's own table
every_call_is_guarded_test() ->
    with_app((app_files())#{".env" => <<"EDGE_GUARDED=left alone\n">>}, fun(C, Dir) ->
        connect(Dir),
        lyn_ui_kit:set_fetcher(fun(U) -> self() ! {?MODULE, fetched, U}, {404, <<>>} end),
        Mutations = [<<"impersonation/start">>, <<"impersonation/stop">>, <<"env/reveal">>, <<"db/query">>, <<"migrations/run">>,
                     <<"migrations/rollback">>, <<"queue/work">>, <<"queue/retry">>, <<"queue/forget">>, <<"cache/forget">>, <<"cache/flush">>,
                     <<"profiler/clear">>, <<"ui/remote/install">>, <<"ui/add">>, <<"ui/crud">>, <<"ui/export">>, <<"ui/install">>],
        Calls = [<<"ui/remote">>, <<"ui/remote/preview">>],
        Here = #{<<"host">> => <<"localhost:8080">>},
        Refused = [Here, Here#{<<"x-lyn-studio">> => <<>>}, Here#{<<"x-lyn-studio">> => <<"0">>}, Here#{<<"x-lyn-studio">> => <<"1, 1">>}
                   | [maps:merge(maps:merge(?STUDIO, Here), H) || H <- [
                       #{<<"sec-fetch-site">> => <<"cross-site">>}, #{<<"sec-fetch-site">> => <<"same-site">>}, #{<<"sec-fetch-site">> => <<>>},
                       #{<<"origin">> => <<"http://evil.example">>}, #{<<"origin">> => <<"http://localhost:8081">>},
                       #{<<"host">> => <<"evil.example">>}, #{<<"x-forwarded-for">> => <<"203.0.113.9">>}, #{<<"x-forwarded-host">> => <<"a.tunnel.example">>}]]],
        %% (what `reveal`, `add` and the SQL Runner would do with it if they ran)
        Body = #{<<"key">> => <<"EDGE_GUARDED">>, <<"name">> => <<"badge">>, <<"sql">> => <<"SELECT 1">>, <<"id">> => 1},
        [?assertMatch({A, H, 403, #{<<"error">> := _}}, {A, H, status(R), json(R)})
         || A <- Mutations, H <- Refused, R <- [spost(C, A, Body, H)]],
        [?assertEqual({A, 405, <<"POST">>}, {A, status(R), header(R, <<"allow">>)})
         || A <- Mutations, R <- [sget(C, A, maps:merge(?STUDIO, Here))]],
        [?assertMatch({A, H, 403, #{<<"error">> := _}}, {A, H, status(R), json(R)})
         || A <- Calls, H <- Refused, R <- [sget(C, A, H), spost(C, A, Body, H)]],
        %% The demo's page: only as a frame of Studio itself, also with the header
        [?assertEqual({H, 403}, {H, status(sget(C, <<"ui/remote/demo?file=a.lyne&demo=a.demo.lyne">>, maps:merge(Here, H)))})
         || H <- [#{}, ?STUDIO, #{<<"sec-fetch-site">> => <<"none">>}, #{<<"sec-fetch-site">> => <<"same-site">>}, #{<<"sec-fetch-site">> => <<"cross-site">>},
                  #{<<"sec-fetch-site">> => <<"same-origin, same-origin">>}, #{<<"sec-fetch-site">> => <<"same-origin">>, <<"x-real-ip">> => <<"203.0.113.9">>}]],
        %% None of them did anything
        ?assertEqual([], filelib:wildcard(filename:join(Dir, "ui/components/*"))),
        ?assertEqual(none, receive {?MODULE, fetched, U} -> U after 0 -> none end),
        %% And the same one with everything right does
        ?assertMatch(#{<<"value">> := <<"left alone">>}, json(spost(C, <<"env/reveal">>, Body, maps:merge(?STUDIO, Here))))
    end),
    lyn_ui_kit:set_fetcher(undefined).

production_has_no_studio_test() ->
    Files = (app_files())#{"lyn.json" => <<"{\"env\": \"production\", \"studio\": true, \"secret\": \"0123456789abcdef0123456789abcdef\"}">>},
    with_app(Files, fun(C, _) ->
        [?assertEqual({A, 403}, {A, status(sget(C, A))}) || A <- [<<"overview">>, <<"routes">>, <<"db/tables">>, <<"env/reveal">>]],
        ?assertEqual(403, status(lyn_test:get(C, <<"/_lyn/studio">>))),
        %% A guard alone doesn't open it in production, nor in_production without a guard
        lyn_studio:configure(#{guard => fun(_) -> true end}),
        ?assertEqual(403, status(sget(C, <<"overview">>))),
        lyn_studio:configure(#{in_production => true}),
        ?assertEqual(403, status(sget(C, <<"overview">>))),
        lyn_studio:configure(#{in_production => true, guard => fun(_) -> true end}),
        ?assertEqual(200, status(sget(C, <<"overview">>))),
        %% A guard that crashes lets nobody in
        lyn_studio:configure(#{in_production => true, guard => fun(_) -> error(boom) end}),
        ?assertEqual(403, status(sget(C, <<"overview">>)))
    end).

%% ---------------------------------------------------------------------------------------------
%% Bodies

bodies_test() ->
    with_app(fun(C, Dir) ->
        connect(Dir),
        %% Not JSON, empty, null, a list, wrong types: an answer that says what is missing, never a crash
        [begin
             R = sraw(C, Action, Raw),
             ?assertEqual({Action, Raw, Want}, {Action, Raw, status(R)}),
             ?assertMatch(#{<<"error">> := <<_/binary>>}, json(R))
         end || {Action, Raw, Want} <- [
             {<<"db/query">>, <<"{">>, 400}, {<<"db/query">>, <<>>, 400}, {<<"db/query">>, <<"null">>, 400},
             {<<"db/query">>, <<"[1,2]">>, 400}, {<<"db/query">>, <<"{\"sql\": [\"SELECT 1\"]}">>, 422}, {<<"db/query">>, <<"{\"sql\": \"  \"}">>, 400},
             {<<"db/query">>, <<"{\"sql\": \"DELETE FROM lyn_x\", \"allowWrite\": \"false\"}">>, 422},
             {<<"db/query">>, <<"{\"sql\": \"DELETE FROM lyn_x\", \"allowWrite\": \"true\"}">>, 422},
             {<<"db/query">>, <<"{\"sql\": \"DELETE FROM lyn_x\", \"allowWrite\": [1]}">>, 422},
             {<<"db/query">>, <<"{\"sql\": \"DELETE FROM lyn_x\", \"allowWrite\": 0}">>, 403},
             {<<"cache/forget">>, <<"{\"key\": null}">>, 422}, {<<"cache/forget">>, <<"{\"key\": {}}">>, 422}, {<<"cache/forget">>, <<"\"key\"">>, 400},
             {<<"env/reveal">>, <<"{\"key\": []}">>, 422}, {<<"env/reveal">>, <<"{}">>, 404}, {<<"env/reveal">>, <<"{\"key\": \"PATH\"}">>, 404},
             {<<"impersonation/start">>, <<"{\"id\": null}">>, 400}, {<<"impersonation/start">>, <<"{\"email\": [\"a\"]}">>, 422},
             {<<"impersonation/start">>, <<"{\"id\": {\"a\": 1}}">>, 422}, {<<"impersonation/start">>, <<"{\"id\": 1.5}">>, 422},
             {<<"queue/retry">>, <<"{\"id\": \"abc\"}">>, 422}, {<<"queue/forget">>, <<"{\"id\": -1}">>, 422}, {<<"queue/forget">>, <<"{}">>, 400},
             {<<"queue/forget">>, <<"{\"id\": [1]}">>, 422}, {<<"queue/retry">>, <<"{\"all\": \"yes\"}">>, 422},
             {<<"queue/retry">>, <<"{\"id\": 99999999999999999999}">>, 422}, {<<"queue/work">>, <<"{\"maxJobs\": \"many\"}">>, 422},
             {<<"queue/work">>, <<"{\"queue\": [\"a\"]}">>, 422}, {<<"queue/work">>, <<"[]">>, 400},
             {<<"ui/add">>, <<"{\"name\": \"Pagination\", \"force\": \"no\"}">>, 422}, {<<"ui/crud">>, <<"{\"model\": [\"x\"]}">>, 422},
             {<<"ui/crud">>, <<"{\"model\": \"x\", \"virtual\": {}}">>, 422}, {<<"ui/export">>, <<"{\"file\": 1, \"name\": {}}">>, 422},
             {<<"ui/install">>, <<"{\"bundle\": {\"schema\": \"lyn-ui/v1\"}}">>, 422}, {<<"ui/remote/install">>, <<"{\"file\": [\"a.lyne\"]}">>, 422},
             {<<"ui/remote/install">>, <<"{\"file\": \"a.lyne\", \"commit\": \"main\"}">>, 422}, {<<"ui/remote/install">>, <<"[">>, 400},
             {<<"env/reveal">>, <<"{\"key\": \"\\ud800\"}">>, 400}, {<<"env/reveal">>, <<255, 254>>, 400},
             {<<"ui/add">>, <<"{\"name\": \"\"}">>, 400}, {<<"ui/add">>, <<"{\"name\": \"NoSuchThing\"}">>, 400},
             {<<"ui/crud">>, <<"{}">>, 400}, {<<"ui/crud">>, <<"{\"model\": \"../etc\"}">>, 400},
             {<<"ui/export">>, <<"{}">>, 400}, {<<"ui/install">>, <<"{\"bundle\": \"\"}">>, 400},
             {<<"ui/install">>, <<"{\"bundle\": \"not json\"}">>, 400}, {<<"ui/install">>, <<"{\"bundle\": \"{\\\"schema\\\": \\\"other\\\"}\"}">>, 400},
             {<<"ui/remote/install">>, <<"{}">>, 400}]],
        %% A big body: the server's own limit (maxBodyBytes) refuses it before Studio sees it; Studio itself takes it
        Big = binary:copy(<<"x">>, 2000000),
        ?assertEqual(422, status(spost(C, <<"cache/forget">>, #{<<"other">> => Big})))
    end).

%% ---------------------------------------------------------------------------------------------
%% No database, empty and odd tables

no_database_test() ->
    with_app(fun(C, _) ->
        ?assertMatch(#{<<"connected">> := false, <<"tables">> := []}, json(sget(C, <<"db/tables">>))),
        ?assertEqual(400, status(sget(C, <<"db/rows?table=x">>))),
        ?assertMatch(#{<<"connected">> := false, <<"migrations">> := []}, json(sget(C, <<"migrations">>))),
        ?assertMatch(#{<<"connected">> := false, <<"initialized">> := false, <<"stats">> := null, <<"jobs">> := []}, json(sget(C, <<"queue">>))),
        [?assertEqual({A, 400}, {A, status(spost(C, A, #{<<"all">> => true}))}) || A <- [<<"queue/work">>, <<"queue/retry">>, <<"queue/forget">>, <<"migrations/rollback">>]],
        ?assertMatch(#{<<"dbConnected">> := false, <<"dbDriver">> := <<"sqlite">>, <<"tablesCount">> := 0}, json(sget(C, <<"overview">>))),
        ?assertMatch(#{<<"tables">> := []}, json(sget(C, <<"ui/catalog">>))),
        ?assertMatch(#{<<"accounts">> := []}, json(sget(C, <<"impersonation">>)))
    end).

%% No pages, no .env, nothing in the cache
empty_app_test() ->
    with_app(#{"lyn.json" => <<"{}">>}, fun(C, _) ->
        O = json(sget(C, <<"overview">>)),
        ?assertMatch(#{<<"pagesCount">> := 0, <<"componentsCount">> := 0, <<"env">> := _}, O),
        ?assertMatch(#{<<"pages">> := [], <<"endpoints">> := [], <<"serverFunctions">> := _}, json(sget(C, <<"routes">>))),
        ?assertMatch(#{<<"components">> := [], <<"problems">> := []}, json(sget(C, <<"graph">>))),
        lyn_cache:flush(),
        ?assertMatch(#{<<"listed">> := true, <<"entries">> := [], <<"error">> := null}, json(sget(C, <<"cache">>))),
        ?assertMatch(#{<<"files">> := 0, <<"problems">> := []}, json(sget(C, <<"diagnostics">>)))
    end).

odd_tables_test() ->
    with_app(fun(C, Dir) ->
        connect(Dir),
        %% Names with quotes, emoji, </script>, a newline; NULL and binary values; no primary key; numbers past 2^53
        Odd = <<"we\"ird 🎉</script>\nname"/utf8>>,
        Quoted = <<"\"", (binary:replace(Odd, <<"\"">>, <<"\"\"">>, [global]))/binary, "\"">>,
        ok = lyn_db:exec_raw(<<"CREATE TABLE ", Quoted/binary, " (", Quoted/binary, " TEXT, n INTEGER, b BLOB)">>),
        _ = lyn_db:execute(<<"INSERT INTO ", Quoted/binary, " VALUES (?, ?, ?)">>, [<<"\"quoted\" & <b>bold</b> ✓"/utf8>>, 9007199254740993, null]),
        _ = lyn_db:execute(<<"INSERT INTO ", Quoted/binary, " VALUES (NULL, NULL, x'00ff10')">>, []),
        ok = lyn_db:exec_raw(<<"CREATE TABLE empty_one (a TEXT)">>),
        Tables = maps:get(<<"tables">>, json(sget(C, <<"db/tables">>))),
        [T] = [T || #{<<"name">> := N} = T <- Tables, N =:= Odd],
        ?assertMatch(#{<<"rows">> := 2, <<"columns">> := [#{<<"name">> := Odd, <<"pk">> := false}, #{<<"name">> := <<"n">>}, #{<<"name">> := <<"b">>}]}, T),
        ?assertMatch([#{<<"rows">> := 0}], [E || #{<<"name">> := <<"empty_one">>} = E <- Tables]),
        Rows = sget(C, <<"db/rows?table=", (uri_string:quote(Odd))/binary>>),
        ?assertEqual(200, status(Rows)),
        %% A number that JavaScript would round is a text, with every digit
        ?assertNotEqual(nomatch, binary:match(maps:get(body, Rows), <<"\"n\":\"9007199254740993\"">>)),
        #{<<"items">> := [R1, R2], <<"total">> := 2} = json(Rows),
        ?assertEqual(<<"\"quoted\" & <b>bold</b> ✓"/utf8>>, maps:get(Odd, R1)),
        ?assertEqual(null, maps:get(Odd, R2)),
        ?assertEqual(<<"binary, 3 bytes: 0x00ff10">>, maps:get(<<"b">>, R2)),
        ?assertMatch(#{<<"items">> := [], <<"total">> := 0, <<"hasMore">> := false}, json(sget(C, <<"db/rows?table=empty_one">>))),
        %% Paging: page and perPage as text that isn't a number, past the end, too big
        ?assertMatch(#{<<"page">> := 1, <<"perPage">> := 25}, json(sget(C, <<"db/rows?table=empty_one&page=x&perPage=y">>))),
        ?assertMatch(#{<<"perPage">> := 100}, json(sget(C, <<"db/rows?table=empty_one&perPage=1000">>))),
        ?assertEqual(404, status(sget(C, <<"db/rows?table=nope%22">>))),
        %% SQL with the odd name
        ?assertMatch(#{<<"type">> := <<"select">>, <<"count">> := 2},
                     json(spost(C, <<"db/query">>, #{<<"sql">> => <<"SELECT * FROM ", Quoted/binary>>}))),
        %% An SQL mistake is the database's message, not a crash
        Bad = spost(C, <<"db/query">>, #{<<"sql">> => <<"SELECT * FROM no_such_table">>}),
        ?assertEqual(500, status(Bad)),
        ?assertMatch(<<"no such table", _/binary>>, err(Bad)),
        ?assertEqual(500, status(spost(C, <<"db/query">>, #{<<"sql">> => <<"DELETE FROM nothing_here">>, <<"allowWrite">> => true}))),
        %% NUL: kept in a value (\u0000 in the JSON); a table name with one is no table; SQL with one isn't run
        ok = lyn_db:exec_raw(<<"CREATE TABLE nul_values (v TEXT)">>),
        _ = lyn_db:execute(<<"INSERT INTO nul_values VALUES (?)">>, [<<"a", 0, "b">>]),
        NulRows = sget(C, <<"db/rows?table=nul_values">>),
        ?assertNotEqual(nomatch, binary:match(maps:get(body, NulRows), <<"a\\u0000b">>)),
        ?assertMatch(#{<<"items">> := [#{<<"v">> := <<"a", 0, "b">>}]}, json(NulRows)),
        ?assertEqual(404, status(sget(C, <<"db/rows?table=nul%00values">>))),
        NulSql = spost(C, <<"db/query">>, #{<<"sql">> => <<"SELECT 1", 0, "; DROP TABLE nul_values">>}),
        ?assertMatch({403, {_, _}}, {status(NulSql), binary:match(err(NulSql), <<"NUL">>)}),
        ?assert(lists:member(<<"nul_values">>, lyn_db:tables()))
    end).

more_than_200_rows_test() ->
    with_app(fun(C, Dir) ->
        connect(Dir),
        ok = lyn_db:exec_raw(<<"CREATE TABLE many (id INTEGER PRIMARY KEY, v TEXT)">>),
        lyn_db:transaction(fun() -> [lyn_db:execute(<<"INSERT INTO many (v) VALUES (?)">>, [integer_to_binary(I)]) || I <- lists:seq(1, 250)] end),
        Q = json(spost(C, <<"db/query">>, #{<<"sql">> => <<"SELECT * FROM many">>})),
        ?assertMatch(#{<<"count">> := 250}, Q),
        ?assertEqual(200, length(maps:get(<<"rows">>, Q))),
        Page = json(sget(C, <<"db/rows?table=many&page=3&perPage=100">>)),
        ?assertMatch(#{<<"total">> := 250, <<"page">> := 3, <<"lastPage">> := 3, <<"hasMore">> := false}, Page),
        ?assertEqual(50, length(maps:get(<<"items">>, Page))),
        ?assertMatch(#{<<"hasMore">> := true}, json(sget(C, <<"db/rows?table=many&page=1">>)))
    end).

%% ---------------------------------------------------------------------------------------------
%% The same action twice at once

%% A table that can't be read (a damaged page of the file) says so, and the others are still there
damaged_table_test() ->
    with_app(fun(C, Dir) ->
        connect(Dir),
        [ok = lyn_db:exec_raw(<<"CREATE TABLE ", N/binary, " (a TEXT)">>) || N <- [<<"fine">>, <<"gone">>, <<"later">>]],
        _ = lyn_db:execute(<<"INSERT INTO fine VALUES ('x')">>, []),
        #{<<"rootpage">> := Page} = lyn_db:query_one(<<"SELECT rootpage FROM sqlite_master WHERE name = 'gone'">>, []),
        #{<<"page_size">> := Size} = lyn_db:query_one(<<"PRAGMA page_size">>, []),
        lyn_db:close(),
        {ok, F} = file:open(filename:join(Dir, "database/app.sqlite"), [read, write, binary]),
        ok = file:pwrite(F, (Page - 1) * Size, binary:copy(<<255>>, Size)),
        ok = file:close(F),
        connect(Dir),
        #{<<"connected">> := true, <<"tables">> := Tables} = json(sget(C, <<"db/tables">>)),
        ?assertMatch([#{<<"name">> := <<"fine">>, <<"rows">> := 1}, #{<<"name">> := <<"gone">>, <<"rows">> := null, <<"columns">> := [], <<"error">> := <<_, _/binary>>},
                      #{<<"name">> := <<"later">>, <<"rows">> := 0}], Tables),
        ?assertEqual(200, status(sget(C, <<"db/rows?table=fine">>)))
    end).


twice_at_once_test() ->
    with_app(fun(C, Dir) ->
        connect(Dir),
        ok = filelib:ensure_dir(filename:join(Dir, "database/migrations/x")),
        ok = file:write_file(filename:join(Dir, "database/migrations/20260101000000_t.sql"), <<"CREATE TABLE t (id INTEGER);\n-- down\nDROP TABLE t;\n">>),
        %% Windows line endings, and a migration written in Erlang
        ok = file:write_file(filename:join(Dir, "database/migrations/20260102000000_crlf.sql"),
                             <<"CREATE TABLE crlf (id INTEGER);\r\n-- down\r\nDROP TABLE crlf;\r\n">>),
        ok = file:write_file(filename:join(Dir, "database/migrations/20260103000000_erl.erl"),
                             <<"-module(edge_mig_erl).\r\n-export([up/0]).\r\nup() -> lyn_db:exec_raw(<<\"CREATE TABLE from_erl (id INTEGER)\">>).\r\n">>),
        Self = self(),
        Run = fun(Action, Body) ->
            [spawn(fun() -> Self ! {done, status(spost(C, Action, Body))} end) || _ <- [1, 2]],
            [receive {done, S} -> S after 20000 -> timeout end || _ <- [1, 2]]
        end,
        [S1, S2] = Run(<<"migrations/run">>, #{}),
        ?assertEqual([200, 200], lists:sort([S1, S2])),
        %% Applied once
        ?assertMatch(#{<<"migrations">> := [#{<<"status">> := <<"ran">>, <<"batch">> := 1}, #{<<"status">> := <<"ran">>, <<"batch">> := 1},
                                            #{<<"migration">> := <<"20260103000000_erl.erl">>, <<"status">> := <<"ran">>, <<"batch">> := 1}]},
                     json(sget(C, <<"migrations">>))),
        ?assertEqual([<<"crlf">>, <<"from_erl">>, <<"t">>], lists:sort([T || T <- lyn_db:tables(), lists:member(T, [<<"crlf">>, <<"from_erl">>, <<"t">>])])),
        %% Rolled back: the CRLF migration's down part runs; the Erlang one has none
        ?assertEqual(200, status(spost(C, <<"migrations/rollback">>, #{}))),
        ?assertEqual([<<"from_erl">>], [T || T <- lyn_db:tables(), lists:member(T, [<<"crlf">>, <<"from_erl">>, <<"t">>])]),
        %% Run again, the Erlang migration fails (its table is still there): said, as a JSON error
        Again = spost(C, <<"migrations/run">>, #{}),
        ?assertMatch({500, _}, {status(Again), binary:match(err(Again), <<"from_erl already exists">>)}),
        ?assertNotEqual(nomatch, binary:match(err(Again), <<"from_erl already exists">>)),
        %% Adding the same kit component twice: one wins, the other is told the file is there
        [A1, A2] = Run(<<"ui/add">>, #{<<"name">> => <<"Pagination">>}),
        ?assertEqual([200, 400], lists:sort([A1, A2])),
        %% Retrying the same failed job twice: it goes back to the queue once
        lyn_queue:ensure_table(),
        lyn_queue:register_handler(<<"edge_twice">>, fun(_) -> error(on_purpose) end),
        lyn_queue:enqueue(<<"edge_twice">>, #{}, #{max_attempts => 1}),
        ?assertMatch(#{<<"processed">> := 1}, json(spost(C, <<"queue/work">>, #{}))),
        #{<<"failed">> := [#{<<"id">> := FailedId}]} = json(sget(C, <<"queue">>)),
        ?assertEqual([200, 404], lists:sort(Run(<<"queue/retry">>, #{<<"id">> => FailedId}))),
        ?assertMatch(#{<<"stats">> := #{<<"pending">> := 1, <<"failed">> := 0}}, json(sget(C, <<"queue">>)))
    end).

%% ---------------------------------------------------------------------------------------------
%% Queue and cache

queue_test() ->
    with_app(fun(C, Dir) ->
        connect(Dir),
        lyn_queue:ensure_table(),
        ?assertMatch(#{<<"connected">> := true, <<"initialized">> := true}, json(sget(C, <<"queue">>))),
        lyn_queue:register_handler(<<"edge_fails">>, fun(_) -> error(on_purpose) end),
        lyn_queue:register_handler(<<"edge_works">>, fun(_) -> ok end),
        lyn_queue:enqueue(<<"edge_fails">>, #{<<"n">> => 1}, #{max_attempts => 1}),
        lyn_queue:enqueue(<<"edge_works">>, #{<<"emoji">> => <<"🎉"/utf8>>}),
        Q = json(sget(C, <<"queue">>)),
        ?assertMatch(#{<<"stats">> := #{<<"pending">> := 2}}, Q),
        [keys([<<"id">>, <<"queue">>, <<"name">>, <<"payload">>, <<"attempts">>, <<"maxAttempts">>, <<"priority">>, <<"availableAt">>,
               <<"reservedAt">>, <<"reservedBy">>, <<"uniqueKey">>, <<"lastError">>, <<"createdAt">>], J) || J <- maps:get(<<"jobs">>, Q)],
        ?assertMatch(#{<<"processed">> := 2}, json(spost(C, <<"queue/work">>, #{<<"queue">> => <<" default , ">>, <<"maxJobs">> => <<"500">>}))),
        #{<<"failed">> := [#{<<"id">> := FailedId}]} = json(sget(C, <<"queue">>)),
        %% Retry it, twice: the second time it isn't failed any more
        ?assertMatch(#{<<"ok">> := true, <<"retried">> := 1, <<"jobId">> := _}, json(spost(C, <<"queue/retry">>, #{<<"id">> => FailedId}))),
        ?assertEqual(404, status(spost(C, <<"queue/retry">>, #{<<"id">> => integer_to_binary(FailedId)}))),
        ?assertMatch(#{<<"processed">> := 1}, json(spost(C, <<"queue/work">>, #{}))),
        #{<<"failed">> := [#{<<"id">> := F2}]} = json(sget(C, <<"queue">>)),
        ?assertMatch(#{<<"ok">> := true, <<"removed">> := 1}, json(spost(C, <<"queue/forget">>, #{<<"id">> => F2}))),
        Gone = spost(C, <<"queue/forget">>, #{<<"id">> => F2}),
        ?assertEqual({404, <<"There is no failed job ", (integer_to_binary(F2))/binary, ": it was retried or removed already">>}, {status(Gone), err(Gone)}),
        ?assertMatch(#{<<"ok">> := true, <<"removed">> := 0}, json(spost(C, <<"queue/forget">>, #{<<"all">> => true}))),
        %% At most maxJobs; a payload that someone wrote into the table by hand is shown as it is
        [lyn_queue:enqueue(<<"edge_works">>, #{<<"n">> => N}) || N <- [1, 2, 3]],
        ?assertMatch(#{<<"processed">> := 1}, json(spost(C, <<"queue/work">>, #{<<"maxJobs">> => 1}))),
        _ = lyn_db:execute(<<"UPDATE lyn_jobs SET payload = 'not json </script>' WHERE status = 'pending'">>, []),
        ?assertMatch([<<"not json </script>">>, <<"not json </script>">>],
                     [P || #{<<"payload">> := P} <- maps:get(<<"jobs">>, json(sget(C, <<"queue">>)))])
    end).

keys(Keys, Map) -> [?assertEqual({K, true}, {K, maps:is_key(K, Map)}) || K <- Keys], ok.

cache_test() ->
    with_app(fun(C, Dir) ->
        lyn_cache:flush(),
        lyn_cache:put(<<"user:1 \"quoted\"">>, <<"secret value">>, 60),
        lyn_cache:put(<<"plain 🎉"/utf8>>, 1),
        Cache = sget(C, <<"cache">>),
        ?assertMatch(#{<<"store">> := <<"EtsStore">>, <<"listed">> := true}, json(Cache)),
        ?assertEqual([<<"plain 🎉"/utf8>>, <<"user:1 \"quoted\"">>], lists:sort([K || #{<<"key">> := K} <- maps:get(<<"entries">>, json(Cache))])),
        %% Never the values
        ?assertEqual(nomatch, binary:match(maps:get(body, Cache), <<"secret value">>)),
        %% A file store lists its keys too
        lyn_cache:use_driver({file, filename:join(Dir, "cache")}),
        try
            lyn_cache:put(<<"on disk">>, 1, 60),
            ?assertMatch(#{<<"store">> := <<"FileStore">>, <<"entries">> := [#{<<"key">> := <<"on disk">>}]}, json(sget(C, <<"cache">>))),
            ?assertMatch(#{<<"ok">> := true}, json(spost(C, <<"cache/forget">>, #{<<"key">> => <<"on disk">>}))),
            %% What else a cache folder may hold: an entry from before keys were kept (read, not listed), an expired
            %% one, a file that isn't an entry, and one that can't be read
            CacheDir = filename:join(Dir, "cache"),
            lyn_cache:put(<<"old">>, 1, 60),
            [OldFile] = filelib:wildcard(filename:join(CacheDir, "*.cache")),
            ok = file:write_file(OldFile, term_to_binary({infinity, <<"legacy">>})),
            ?assertEqual(<<"legacy">>, lyn_cache:get(<<"old">>)),
            ok = file:write_file(filename:join(CacheDir, "expired.cache"), term_to_binary({1, v, <<"expired">>})),
            ok = file:write_file(filename:join(CacheDir, "junk.cache"), <<"not a term">>),
            ok = file:write_file(filename:join(CacheDir, "locked.cache"), term_to_binary({infinity, v, <<"locked">>})),
            ok = file:change_mode(filename:join(CacheDir, "locked.cache"), 8#000),
            lyn_cache:put(<<"listed ✓"/utf8>>, 2, 60),
            ?assertMatch(#{<<"listed">> := true, <<"entries">> := [#{<<"key">> := <<"listed ✓"/utf8>>}]}, json(sget(C, <<"cache">>)))
        after lyn_cache:use_driver(ets) end,
        lyn_cache:flush()
    end).

%% ---------------------------------------------------------------------------------------------
%% Routes, services, middlewares, impersonation, .env

routes_and_middlewares_test() ->
    with_app(fun(C0, _) ->
        #{project := P0} = C0,
        #{config := Cfg} = P0,
        Mw = fun(Req, Next) -> Next(Req) end,
        C = lyn_test:new(lyn_project:load(Cfg#lyn_config{middlewares = [Mw, {edge_mw, call}, edge_mw, "odd"]})),
        R = json(sget(C, <<"routes">>)),
        [Index] = [P || #{<<"path">> := <<"/">>} = P <- maps:get(<<"pages">>, R)],
        ?assertMatch(#{<<"layouts">> := [<<"edge_layout:layout">>], <<"attributes">> := [<<"-auth(true)">>, <<"-rate_limit({30, 60})">>]}, Index),
        ?assertMatch([#{<<"params">> := [#{<<"name">> := <<"path">>, <<"type">> := _, <<"optional">> := false}]}], [E || #{<<"path">> := <<"/files/*path">>} = E <- maps:get(<<"endpoints">>, R)]),
        ?assertMatch([#{<<"params">> := [#{<<"name">> := <<"id">>, <<"type">> := <<"int">>, <<"optional">> := false}], <<"attributes">> := [<<"-permission(<<\"items.read\">>)">>]}],
                     [E || #{<<"path">> := <<"/items/:id::int">>} = E <- maps:get(<<"endpoints">>, R)]),
        [Hello] = [F || #{<<"function">> := <<"edge_index:hello">>} = F <- maps:get(<<"serverFunctions">>, R)],
        ?assertMatch(#{<<"signature">> := <<"edge_index:hello(Name :: string)">>, <<"callers">> := [<<"ui/pages/index.lyne">>],
                       <<"params">> := [#{<<"name">> := <<"Name">>, <<"type">> := <<"string">>, <<"optional">> := false}],
                       <<"attributes">> := [<<"-middleware(edge_mw)">>]}, Hello),
        M = json(sget(C, <<"middlewares">>)),
        [G1, G2, G3, G4] = maps:get(<<"global">>, M),
        ?assertMatch(<<"fun ", _/binary>>, G1),
        ?assertEqual({<<"edge_mw:call/2">>, <<"edge_mw">>, <<"\"odd\"">>}, {G2, G3, G4}),
        ?assertMatch([#{<<"kind">> := <<"page">>, <<"protected">> := true}], [X || #{<<"target">> := <<"/">>} = X <- maps:get(<<"routes">>, M)]),
        ?assertMatch([#{<<"kind">> := <<"rpc">>, <<"protected">> := false}], [X || #{<<"symbol">> := <<"edge_index:hello">>} = X <- maps:get(<<"routes">>, M)])
    end).

services_test() ->
    with_app(fun(C, _) ->
        os:putenv("LYN_SERVICE_NAME", "shop"),
        S = try json(sget(C, <<"services">>)) after os:unsetenv("LYN_SERVICE_NAME") end,
        ?assertMatch(#{<<"self">> := <<"shop">>}, S),
        ?assertMatch([#{<<"name">> := <<"billing">>, <<"url">> := <<"http://127.0.0.1:9">>, <<"prefixes">> := [<<"edge_index:charge">>], <<"signed">> := true},
                      #{<<"name">> := <<"search">>, <<"url">> := <<"http://127.0.0.1:8">>, <<"prefixes">> := []}], maps:get(<<"services">>, S)),
        ?assertMatch(#{<<"self">> := <<"Edge">>}, json(sget(C, <<"services">>)))
    end).

impersonation_test() ->
    with_app(fun(C, Dir) ->
        connect(Dir),
        ok = lyn_db:exec_raw(<<"CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, password_hash TEXT, role TEXT)">>),
        _ = lyn_db:execute(<<"INSERT INTO users VALUES (1, 'Zoë 🎉', 'Zoe@Example.com', 'HASH', 'admin'), (9007199254740993, 'Big', 'big@example.com', 'HASH', 'member')">>, []),
        I = sget(C, <<"impersonation">>),
        ?assertEqual(nomatch, binary:match(maps:get(body, I), <<"HASH">>)),
        ?assertEqual(2, length(maps:get(<<"accounts">>, json(I)))),
        %% By email, whatever its case; by id as text; an id not in the table
        ?assertMatch(#{<<"ok">> := true, <<"isImpersonating">> := true, <<"currentUser">> := #{<<"id">> := 1}},
                     json(spost(C, <<"impersonation/start">>, #{<<"email">> => <<"zoe@example.com">>}))),
        ?assertMatch(#{<<"currentUser">> := #{<<"id">> := <<"9007199254740993">>}},
                     json(spost(C, <<"impersonation/start">>, #{<<"id">> => <<"9007199254740993">>}))),
        %% Nobody has this id or address: said, and the session stays as it was
        [begin
             Nobody = spost(C, <<"impersonation/start">>, Who),
             ?assertEqual({404, <<"No account with ", Said/binary>>}, {status(Nobody), err(Nobody)}),
             ?assertMatch(#{<<"isImpersonating">> := false, <<"currentUser">> := null}, json(sget(maps:get(client, Nobody), <<"impersonation">>)))
         end || {Who, Said} <- [{#{<<"id">> => 77}, <<"the id '77'">>}, {#{<<"id">> => <<"1x">>}, <<"the id '1x'">>}, {#{<<"id">> => 0}, <<"the id '0'">>},
                                {#{<<"id">> => <<"1 OR 1=1">>}, <<"the id '1 OR 1=1'">>}, {#{<<"email">> => <<"%@example.com">>}, <<"the email '%@example.com'">>},
                                {#{<<"id">> => 77, <<"email">> => <<"zoe@example.com">>}, <<"the id '77'">>}]],
        lyn_auth:set_user_loader(fun(#{<<"id">> := 78}) -> #{<<"id">> => 78, <<"name">> => <<"Loaded">>}; (_) -> undefined end),
        try
            ?assertMatch(#{<<"currentUser">> := #{<<"name">> := <<"Loaded">>}}, json(spost(C, <<"impersonation/start">>, #{<<"id">> => 78}))),
            ?assertEqual(404, status(spost(C, <<"impersonation/start">>, #{<<"id">> => 79})))
        after lyn_auth:set_user_loader(undefined) end,
        ?assertMatch(#{<<"ok">> := true, <<"isImpersonating">> := false}, json(spost(C, <<"impersonation/stop">>, #{}))),
        %% Signed in as someone: Studio says who started it, and stopping gives that account back
        Me = signed_in(C, #{<<"id">> => 1, <<"name">> => <<"Zoë"/utf8>>, <<"role">> => <<"admin">>}),
        Started = spost(Me, <<"impersonation/start">>, #{<<"id">> => <<"9007199254740993">>}),
        Me2 = maps:get(client, Started),
        ?assertMatch(#{<<"isImpersonating">> := true, <<"impersonatorId">> := 1}, json(sget(Me2, <<"impersonation">>))),
        ?assertMatch(#{<<"isImpersonating">> := false, <<"currentUser">> := #{<<"id">> := 1}}, json(spost(Me2, <<"impersonation/stop">>, #{}))),
        %% An accounts resolver that fails: an error answer, not a crash
        lyn_auth:set_accounts_resolver(fun(_) -> error(resolver_down) end),
        try
            Down = spost(C, <<"impersonation/start">>, #{<<"id">> => 1}),
            ?assertEqual(500, status(Down)),
            ?assertMatch(<<"resolver_down">>, err(Down)),
            %% (a stack has the arguments of the call that failed; the log gets how many there were)
            lyn_auth:set_accounts_resolver(fun(N) when N < 0 -> [] end),
            ok = logger:add_handler(?MODULE, ?MODULE, #{config => self()}),
            ?assertEqual(500, status(spost(C, <<"impersonation/start">>, #{<<"id">> => 1}))),
            Logged = receive {logged, L} -> L after 5000 -> none end,
            ?assertMatch({_, _}, binary:match(Logged, <<"Lyn Studio impersonation/start failed: ">>)),
            ?assertMatch({match, _}, re:run(Logged, <<"impersonation_test/0-fun-\\d+-',\\s*1,">>)),
            ?assertEqual(nomatch, binary:match(Logged, <<"1000000">>))
        after _ = logger:remove_handler(?MODULE), lyn_auth:set_accounts_resolver(undefined) end
    end).

%% A handler of Erlang's logger that gives each event to the test
log(#{msg := {Format, Args}}, #{config := Pid}) when is_list(Format) -> Pid ! {logged, unicode:characters_to_binary(io_lib:format(Format, Args))};
log(_, _) -> ok.

signed_in(Client, User) ->
    #{project := #{config := Cfg}} = Client,
    lyn_state:clear_req(),
    {Req, Meta} = lyn_auth:hydrate_request(lyn_request:new(#{method => <<"GET">>, path => <<"/">>}), Cfg),
    lyn_auth:login(User),
    #lyn_res{cookies = [Cookie | _]} = lyn_auth:persist_request_session(Req, lyn_response:text(<<>>), Meta, Cfg),
    [Pair | _] = binary:split(Cookie, <<";">>),
    [Name, Value] = binary:split(Pair, <<"=">>),
    lyn_state:clear_req(),
    Client#{cookies => maps:put(Name, Value, maps:get(cookies, Client))}.

env_test() ->
    with_app(fun(C, Dir) ->
        %% Windows line ends, quotes, a value with = and non-ASCII
        ok = file:write_file(filename:join(Dir, ".env"), <<"EDGE_ONE=first\r\nEDGE_TWO=\"quoted = value ✓\"\r\n"/utf8>>),
        Saved = [{N, os:getenv(N)} || N <- ["EDGE_ONE", "EDGE_TWO"]],
        try
            C2 = lyn_test:new(Dir),
            Env = maps:get(<<"env">>, json(sget(C2, <<"overview">>))),
            ?assertMatch([#{<<"value">> := <<"••••••••"/utf8>>, <<"masked">> := true}], [E || #{<<"key">> := <<"EDGE_ONE">>} = E <- Env]),
            ?assertMatch([#{<<"value">> := <<"quot••••••••ue ✓"/utf8>>}], [E || #{<<"key">> := <<"EDGE_TWO">>} = E <- Env]),
            ?assertEqual(#{<<"key">> => <<"EDGE_ONE">>, <<"value">> => <<"first">>}, json(spost(C2, <<"env/reveal">>, #{<<"key">> => <<"EDGE_ONE">>}))),
            ?assertEqual(<<"quoted = value ✓"/utf8>>, maps:get(<<"value">>, json(spost(C2, <<"env/reveal">>, #{<<"key">> => <<"EDGE_TWO">>})))),
            _ = C
        after [case V of false -> os:unsetenv(N); _ -> os:putenv(N, V) end || {N, V} <- Saved] end
    end).

%% ---------------------------------------------------------------------------------------------
%% The UI kit on the edges

ui_kit_paths_test() ->
    with_app(fun(C, Dir) ->
        %% Export: only project source files; not .., not absolute paths, not a link that leads out
        Outside = filename:join(filename:dirname(Dir), "outside.lyne"),
        ok = file:write_file(Outside, <<"-component.\nx() -> <p>x</p>.\n">>),
        ok = file:make_symlink(Outside, filename:join(Dir, "ui/linked.lyne")),
        try
            [?assertEqual({F, true}, {F, lists:member(status(spost(C, <<"ui/export">>, #{<<"file">> => F})), [400, 404])})
             || F <- [<<"../outside.lyne">>, list_to_binary(Outside), <<"ui/linked.lyne">>, <<"lyn.json">>, <<"ui/missing.lyne">>]]
        after file:delete(Outside) end,
        %% A bundle whose code doesn't compile isn't installed
        Broken = lyn_json:encode(#{<<"schema">> => <<"lyn-ui/v1">>, <<"name">> => <<"Broken">>, <<"file">> => <<"broken.lyne">>,
                                   <<"source">> => <<"-component.\nbroken() -> <div>.\n">>}),
        ?assertEqual(400, status(spost(C, <<"ui/install">>, #{<<"bundle">> => Broken}))),
        ?assertNot(filelib:is_file(filename:join(Dir, "ui/components/broken.lyne"))),
        %% A bundle that names a path out of the components folder
        Escaping = lyn_json:encode(#{<<"schema">> => <<"lyn-ui/v1">>, <<"name">> => <<"Esc">>, <<"file">> => <<"../../esc.lyne">>,
                                     <<"source">> => <<"-component.\nesc() -> <p>e</p>.\n">>}),
        R = spost(C, <<"ui/install">>, #{<<"bundle">> => Escaping}),
        ?assert(status(R) =:= 400 orelse filelib:is_file(filename:join(Dir, "ui/components/esc.lyne"))),
        ?assertNot(filelib:is_file(filename:join(filename:dirname(Dir), "esc.lyne"))),
        %% A read-only components folder: a message, not a crash
        ok = filelib:ensure_dir(filename:join(Dir, "ui/components/x")),
        ok = file:change_mode(filename:join(Dir, "ui/components"), 8#555),
        RO = spost(C, <<"ui/add">>, #{<<"name">> => <<"Pagination">>}),
        ?assertMatch({400, #{<<"error">> := <<"Could not write ui/components/pagination.lyne: permission denied">>}}, {status(RO), json(RO)})
    end).

fetched() -> receive {?MODULE, fetched, U} -> [U | fetched()] after 0 -> [] end.

%% GitHub unreachable, rate-limited, or answering junk
remote_failures_test() ->
    Cases = [
        {fun(_) -> {error, econnrefused} end, unreachable},
        {fun(_) -> error(nxdomain) end, crash},
        {fun(_) -> {403, <<"{\"message\": \"API rate limit exceeded\"}">>} end, rate_limited},
        {fun(_) -> {200, <<"<html>not json</html>">>} end, junk},
        {fun(U) -> case binary:match(iolist_to_binary(U), <<"/commits/">>) of nomatch -> {200, <<"[1, 2]">>}; _ -> {200, <<"{\"sha\": 5}">>} end end, odd_json}
    ],
    with_app(fun(C, Dir) ->
        try
            [begin
                 lyn_ui_kit:set_fetcher(F),
                 R = sget(C, <<"ui/remote?repo=someone/repo", (atom_to_binary(Name))/binary, "&branch=main&refresh=1">>, ?STUDIO),
                 ?assertEqual({Name, true}, {Name, lists:member(status(R), [200, 400, 502])}),
                 case status(R) of
                     200 -> ?assertMatch({Name, #{<<"items">> := []}}, {Name, json(R)});
                     _ -> ?assertMatch({Name, #{<<"error">> := <<_/binary>>}}, {Name, json(R)})
                 end,
                 P = sget(C, <<"ui/remote/preview?file=a.lyne&repo=someone/repo&branch=main">>, ?STUDIO),
                 ?assertEqual({Name, true}, {Name, lists:member(status(P), [400, 404, 502])}),
                 I = spost(C, <<"ui/remote/install">>, #{<<"file">> => <<"a.lyne">>, <<"repo">> => <<"someone/repo">>}),
                 ?assertEqual({Name, true}, {Name, lists:member(status(I), [400, 404, 502])}),
                 ?assertNot(filelib:is_file(filename:join(Dir, "ui/components/a.lyne")))
             end || {F, Name} <- Cases],
            %% Names a repository can't have
            lyn_ui_kit:set_fetcher(fun(_) -> {200, <<"{}">>} end),
            [?assertEqual({Q, 400}, {Q, status(sget(C, <<"ui/remote?", Q/binary>>, ?STUDIO))})
             || Q <- [<<"repo=../x">>, <<"repo=a/b/c">>, <<"repo=a&branch=..%2F..">>, <<"repo=a/b&branch=x%00y">>]],
            ?assertEqual(400, status(sget(C, <<"ui/remote/preview?file=">>, ?STUDIO))),
            ?assertEqual(400, status(sget(C, <<"ui/remote/demo?file=a.lyne">>, #{<<"sec-fetch-site">> => <<"same-origin">>}))),
            %% A commit that isn't 40 or 64 hex digits is refused, not used in a URL and not taken for "wherever main is"
            [begin
                 R = spost(C, <<"ui/remote/install">>, #{<<"file">> => <<"a.lyne">>, <<"repo">> => <<"someone/repo">>, <<"commit">> => Commit}),
                 ?assertEqual({Commit, 422, <<"\"commit\" must be a full commit id (40 or 64 hexadecimal digits)">>}, {Commit, status(R), err(R)})
             end || Commit <- [<<"../../etc">>, <<"main">>, binary:copy(<<"a">>, 39), <<(binary:copy(<<"a">>, 40))/binary, "\n">>, binary:copy(<<"A">>, 40)]],
            %% A demo GitHub doesn't hand out is told as text (it opens in a frame), not run and not a page
            Fetch = #{<<"sec-fetch-site">> => <<"same-origin">>},
            lyn_ui_kit:set_fetcher(fun(_) -> {404, <<"Not Found">>} end),
            Gone = sget(C, <<"ui/remote/demo?file=a.lyne&demo=a_demo.lyne&repo=someone/gone">>, Fetch),
            ?assertMatch({500, <<"text/plain", _/binary>>}, {status(Gone), header(Gone, <<"content-type">>)}),
            ?assertMatch(<<"sandbox", _/binary>>, header(Gone, <<"content-security-policy">>)),
            %% The commit that was looked at is the one installed, whatever the branch points to by now
            Seen = binary:copy(<<"b">>, 40),
            Me = self(),
            lyn_ui_kit:set_fetcher(fun(U0) ->
                U = iolist_to_binary(U0),
                Me ! {?MODULE, fetched, U},
                case binary:match(U, <<"/", Seen/binary, "/a.lyne">>) of
                    nomatch -> {404, <<"Not Found">>};
                    _ -> {200, <<"-module(a).\n-component.\na() -> <b>a</b>.\n">>}
                end
            end),
            ?assertMatch(#{<<"ok">> := true, <<"commit">> := Seen, <<"path">> := <<"ui/components/a.lyne">>},
                         json(spost(C, <<"ui/remote/install">>, #{<<"file">> => <<"a.lyne">>, <<"repo">> => <<"someone/repo">>, <<"commit">> => Seen}))),
            ?assertEqual([], [U || U <- fetched(), binary:match(U, Seen) =:= nomatch])
        after lyn_ui_kit:set_fetcher(undefined) end
    end).

%% ---------------------------------------------------------------------------------------------
%% Odds and ends

odds_and_ends_test() ->
    Files = (app_files())#{"ui/pages/open.lyne" => <<"-module(edge_open).\n-page(\"/open\").\n-auth(false).\nopen() -> <p>open</p>.\n">>,
                           "ui/pages/staff.lyne" => <<"-module(edge_staff).\n-page(\"/staff\").\n-permission(staff_area).\nstaff() -> <p>staff</p>.\n">>,
                           "ui/ledger.lyne" => <<"-module(edge_ledger).\n-service(#{name => ledger}).\npost_entry(X) -> X.\n">>,
                           "lyn.json" => <<"{\"name\": \"Edge\", \"components\": \"../shared components\","
                                           " \"services\": {\"ledger\": \"http://127.0.0.1:9/_lyn/rpc\"}}">>},
    with_app(Files, fun(C, Dir) ->
        connect(Dir),
        lyn_queue:ensure_table(),
        %% A call from a sibling site or with no Sec-Fetch-Site at all (a tool, not a browser)
        Same = sget(C, <<"ui/remote?repo=someone/x">>, ?STUDIO#{<<"sec-fetch-site">> => <<"same-site">>}),
        ?assertMatch({403, <<"Cross-site requests to Lyn Studio are not allowed">>}, {status(Same), err(Same)}),
        ?assertEqual(200, status(spost(C, <<"queue/forget">>, #{<<"all">> => true}, ?STUDIO#{<<"sec-fetch-site">> => <<"none">>}))),
        %% -auth(false) is no guard to show
        #{<<"pages">> := Pages} = json(sget(C, <<"routes">>)),
        ?assertMatch([#{<<"attributes">> := []}], [P || #{<<"path">> := <<"/open">>} = P <- Pages]),
        %% A service named by an atom
        ?assertMatch([#{<<"prefixes">> := [<<"edge_ledger:post_entry">>], <<"url">> := <<"http://127.0.0.1:9/_lyn/rpc">>}],
                     [Sv || #{<<"name">> := <<"ledger">>} = Sv <- maps:get(<<"services">>, json(sget(C, <<"services">>)))]),
        %% A permission named by an atom
        ?assertMatch([#{<<"attributes">> := [<<"-permission(<<\"staff_area\">>)">>]}], [P || #{<<"path">> := <<"/staff">>} = P <- Pages]),
        %% Export: details of another type are refused by name, a number too
        ?assertMatch(#{status := 422}, spost(C, <<"ui/export">>, #{<<"file">> => <<"ui/pages/open.lyne">>, <<"version">> => 1.5})),
        Exported = json(spost(C, <<"ui/export">>, #{<<"file">> => <<"ui/pages/open.lyne">>, <<"name">> => <<"Opened">>, <<"version">> => <<"1.5">>,
                                                       <<"author">> => <<"7">>, <<"description">> => null})),
        %% In other letters: found where the system finds it, under the name that it has
        Shouted = spost(C, <<"ui/export">>, #{<<"file">> => <<"UI/pages/OPEN.lyne">>}),
        case file:read_file_info(filename:join(Dir, "UI/pages/OPEN.lyne")) of
            {ok, _} -> ?assertMatch(#{<<"bundle">> := #{<<"source">> := _}}, json(Shouted));
            {error, enoent} -> ?assertEqual(404, status(Shouted))
        end,
        WrongAuthor = spost(C, <<"ui/export">>, #{<<"file">> => <<"ui/pages/open.lyne">>, <<"author">> => true}),
        ?assertEqual({422, <<"\"author\" must be text">>}, {status(WrongAuthor), err(WrongAuthor)}),
        ?assertMatch(#{<<"bundle">> := #{<<"name">> := <<"opened">>, <<"version">> := <<"1.5">>, <<"author">> := <<"7">>,
                                         <<"description">> := <<"Shareable Lyn UI component (opened)">>}}, Exported),
        %% Components kept outside the project: their folder from the project's, or as it is when it is absolute
        ?assertEqual(<<"../shared components">>, maps:get(<<"componentsDir">>, json(sget(C, <<"ui/catalog">>)))),
        Shared = filename:join(filename:dirname(Dir), "shared components"),
        ok = file:write_file(filename:join(Dir, "lyn.json"), lyn_json:encode(#{<<"name">> => <<"Edge">>, <<"components">> => list_to_binary(Shared)})),
        ?assertEqual(list_to_binary(Shared), maps:get(<<"componentsDir">>, json(sget(lyn_test:new(Dir), <<"ui/catalog">>)))),
        %% Ids that aren't whole numbers
        ?assertEqual(422, status(spost(C, <<"queue/forget">>, #{<<"id">> => 2.5}))),
        ?assertEqual(422, status(spost(C, <<"queue/forget">>, #{<<"id">> => true}))),
        %% Someone the app doesn't know (no users table, no loader): nobody is made up from the id
        ?assertEqual(404, status(spost(C, <<"impersonation/start">>, #{<<"id">> => 4242}))),
        ?assertMatch(#{<<"isImpersonating">> := false}, json(spost(C, <<"impersonation/stop">>, #{}))),
        %% Fields of the wrong type
        ?assertEqual(422, status(spost(C, <<"ui/remote/install">>, #{<<"file">> => <<"a.lyne">>, <<"repo">> => 5, <<"branch">> => true}))),
        ?assertEqual(400, status(spost(C, <<"ui/export">>, #{<<"file">> => null, <<"name">> => <<"1.5">>}))),
        %% A file that stopped compiling since the app loaded: its error, not a crash
        ok = file:write_file(filename:join(Dir, "ui/pages/open.lyne"), <<"-page(\"/open\").\nopen() -> <p>.\n">>),
        Broken = spost(C, <<"ui/export">>, #{<<"file">> => <<"ui/pages/open.lyne">>}),
        ?assertMatch({500, <<_/binary>>}, {status(Broken), err(Broken)}),
        %% Diagnostics name the file and the line
        #{<<"problems">> := Problems} = json(sget(C, <<"diagnostics">>)),
        ?assertMatch([#{<<"file">> := <<"ui/pages/open.lyne">>, <<"line">> := L, <<"message">> := <<_, _/binary>>} | _] when is_integer(L),
                     [Pr || #{<<"file">> := <<"ui/pages/open.lyne">>} = Pr <- Problems]),
        %% ...or that was deleted since: not found
        ok = file:delete(filename:join(Dir, "ui/pages/open.lyne")),
        Gone = spost(C, <<"ui/export">>, #{<<"file">> => <<"ui/pages/open.lyne">>}),
        ?assertMatch({404, <<"Only .lyne and .lerl files inside configured project sources can be exported">>}, {status(Gone), err(Gone)}),
        %% A store that can't be listed
        lyn_cache:use_driver({redis, <<"redis://127.0.0.1:1">>}),
        try ?assertMatch(#{<<"store">> := <<"RedisStore">>, <<"listed">> := false, <<"entries">> := []}, json(sget(C, <<"cache">>)))
        after lyn_cache:use_driver(ets) end
    end).
