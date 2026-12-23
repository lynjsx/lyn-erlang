-module(lyn_connections_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% The app's other database connections in Studio: each action on the one it was asked for, and never on the default one
%% in its place, nor the other way round.

-define(STUDIO, #{headers => #{<<"x-lyn-studio">> => <<"1">>}}).
-define(API, "/_lyn/studio/api/").

with_app(Migrations, Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    close_all(),
    lyn_studio:configure(#{}),
    Dir = lyn_test:tmp_dir("connections"),
    [begin
         File = filename:join(Dir, Name),
         ok = filelib:ensure_dir(File),
         ok = file:write_file(File, Text)
     end || {Name, Text} <- [{"lyn.json", <<"{\"database\": \"app.sqlite\"}">>}, {"ui/pages/index.lyne", <<"-page(\"/\").\nindex() -> <p>Hi</p>.\n">>} | Migrations]],
    C = lyn_test:new(Dir),
    {ok, _} = lyn_db:connect(filename:join(Dir, "app.sqlite")),
    {ok, _} = lyn_db:connect(reports, filename:join(Dir, "reports.sqlite")),
    ok = lyn_db:exec_raw(<<"CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT); INSERT INTO people VALUES (1, 'default')">>),
    ok = lyn_db:exec_raw(reports, <<"CREATE TABLE sales (year INTEGER, shop TEXT, sum REAL, PRIMARY KEY (year, shop)) WITHOUT ROWID; INSERT INTO sales VALUES (2026, 'A', 1.5), (2026, 'B', 2)">>),
    try Fun(C, Dir)
    after
        close_all(),
        file:del_dir_r(Dir)
    end.

close_all() -> [try lyn_db:close(N) catch _:_ -> ok end || N <- [default | lyn_db:connections()]].

get(C, Action) -> lyn_test:get(C, <<?API, Action/binary>>, ?STUDIO).
post(C, Action, Body) -> lyn_test:post_json(C, <<?API, Action/binary>>, Body, ?STUDIO).
json(#{json := J}) -> J.
refusal(#{status := S, json := #{<<"error">> := E}}) -> {S, E}.
%% Everything in a database
all(Conn) ->
    [{T, lyn_db:query(Conn, <<"SELECT * FROM \"", T/binary, "\"">>, [])} || #{<<"name">> := T} <- lyn_db:query(Conn, <<"SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name">>, [])].

-define(SQL, [{"database/migrations/001_a.sql", <<"CREATE TABLE a (id INTEGER);\n-- down\nDROP TABLE a;\n">>},
              {"database/migrations/002_b.sql", <<"CREATE TABLE b (id INTEGER);\n-- down\nDROP TABLE b;\n">>}]).

%% ---------------------------------------------------------------------------------------------

listed_test() ->
    with_app([], fun(C, Dir) ->
        ?assertEqual(#{<<"default">> => <<"default">>, <<"connections">> => [#{<<"name">> => <<"default">>, <<"driver">> => <<"sqlite">>},
                                                                             #{<<"name">> => <<"reports">>, <<"driver">> => <<"sqlite">>}]}, json(get(C, <<"db/connections">>))),
        %% Names of every kind, and one that was closed
        [{ok, _} = lyn_db:connect(N, filename:join(Dir, "x.sqlite")) || N <- [<<"b c">>, "list", {pair, 1}]],
        ?assertEqual([<<"default">>, <<"\"list\"">>, <<"b c">>, <<"reports">>, <<"{pair,1}">>], [N || #{<<"name">> := N} <- maps:get(<<"connections">>, json(get(C, <<"db/connections">>)))]),
        ?assertMatch(#{<<"connected">> := true, <<"tables">> := []}, json(get(C, <<"db/tables?connection=%7Bpair,1%7D">>))),
        [ok = lyn_db:close(N) || N <- [<<"b c">>, "list", {pair, 1}]],
        ok = lyn_db:close(),
        ok = file:delete(filename:join(Dir, "app.sqlite")),
        ?assertEqual(#{<<"default">> => null, <<"connections">> => [#{<<"name">> => <<"reports">>, <<"driver">> => <<"sqlite">>}]}, json(get(C, <<"db/connections">>))),
        ?assertMatch(#{<<"connected">> := false}, json(get(C, <<"db/tables">>))),
        ?assertMatch(#{<<"connected">> := false}, json(get(C, <<"migrations">>))),
        ?assertNot(filelib:is_regular(filename:join(Dir, "app.sqlite"))),
        ?assertMatch(#{<<"connected">> := true, <<"tables">> := [_]}, json(get(C, <<"db/tables?connection=reports">>)))
    end).

%% An unknown name, and one that isn't text, on all six actions; the names become no atoms
unknown_connection_test() ->
    with_app(?SQL, fun(C, _) ->
        Before = {all(default), all(reports)},
        Ask = fun(Name) ->
            Q = uri_string:quote(Name),
            [get(C, <<"db/tables?connection=", Q/binary>>), get(C, <<"db/rows?table=people&connection=", Q/binary>>), get(C, <<"migrations?connection=", Q/binary>>),
             post(C, <<"db/query">>, #{<<"sql">> => <<"SELECT 1">>, <<"connection">> => Name}), post(C, <<"migrations/run">>, #{<<"connection">> => Name}),
             post(C, <<"migrations/rollback">>, #{<<"connection">> => Name})]
        end,
        _ = Ask(<<"the first one loads modules">>),
        Atoms = erlang:system_info(atom_count),
        [[?assertEqual({404, <<"No connection is called \"", N/binary, "\"">>}, refusal(R)) || R <- Ask(N)] || N <- [<<"nobody_made_this_one">>, <<"Reports">>, <<"reports ">>, <<"../app">>]],
        Long = binary:copy(<<"n">>, 500),
        [?assertEqual({404, <<"No connection is called \"", (binary:part(Long, 0, 100))/binary, "…\""/utf8>>}, refusal(R)) || R <- Ask(Long)],
        ?assertEqual(Atoms, erlang:system_info(atom_count)),
        [?assertMatch({V, 422}, {V, maps:get(status, post(C, A, #{<<"sql">> => <<"SELECT 1">>, <<"connection">> => V}))})
         || A <- [<<"db/query">>, <<"migrations/run">>, <<"migrations/rollback">>], V <- [[<<"reports">>], #{}, true]],
        ?assertEqual(Before, {all(default), all(reports)}),
        %% Empty or null is the default one, and it has a name too
        [?assertMatch(#{<<"rows">> := [#{<<"name">> := <<"default">>}]}, json(post(C, <<"db/query">>, #{<<"sql">> => <<"SELECT name FROM people">>, <<"connection">> => V})))
         || V <- [null, <<>>, <<"default">>]]
    end).

tables_and_rows_test() ->
    with_app([], fun(C, _) ->
        %% No rows are counted there: they may be billions
        #{<<"tables">> := [#{<<"name">> := <<"sales">>, <<"rows">> := null, <<"columns">> := Columns}]} = json(get(C, <<"db/tables?connection=reports">>)),
        ?assertEqual([{<<"year">>, true}, {<<"shop">>, true}, {<<"sum">>, false}], [{N, Pk} || #{<<"name">> := N, <<"pk">> := Pk} <- Columns]),
        ?assertMatch(#{<<"tables">> := [#{<<"name">> := <<"people">>, <<"rows">> := 1}]}, json(get(C, <<"db/tables">>))),
        ?assertMatch(#{<<"total">> := 2, <<"items">> := [#{<<"shop">> := <<"A">>}, #{<<"shop">> := <<"B">>}]}, json(get(C, <<"db/rows?connection=reports&table=sales">>))),
        ?assertEqual({404, <<"Unknown table">>}, refusal(get(C, <<"db/rows?connection=reports&table=people">>))),
        ?assertEqual({404, <<"Unknown table">>}, refusal(get(C, <<"db/rows?table=sales">>))),
        %% Written only when that is asked for, and there
        ?assertMatch(#{<<"rows">> := [#{<<"n">> := 2}], <<"count">> := 1}, json(post(C, <<"db/query">>, #{<<"connection">> => <<"reports">>, <<"sql">> => <<"SELECT COUNT(*) AS n FROM sales">>}))),
        Delete = #{<<"connection">> => <<"reports">>, <<"sql">> => <<"DELETE FROM sales WHERE shop = 'A'">>},
        ?assertMatch({403, <<"Not run, because ", _/binary>>}, refusal(post(C, <<"db/query">>, Delete))),
        ?assertMatch({500, <<"no such table: people">>}, refusal(post(C, <<"db/query">>, #{<<"connection">> => <<"reports">>, <<"sql">> => <<"SELECT * FROM people">>}))),
        ?assertMatch([_, _], lyn_db:query(reports, <<"SELECT * FROM sales">>, [])),
        ?assertMatch(#{<<"affected">> := 1}, json(post(C, <<"db/query">>, Delete#{<<"allowWrite">> => true}))),
        ?assertMatch([#{<<"shop">> := <<"B">>}], lyn_db:query(reports, <<"SELECT shop FROM sales">>, [])),
        ?assertMatch([_], lyn_db:query(<<"SELECT * FROM people">>))
    end).

%% Migrations in SQL run where they are asked for, and the other database stays as it is, whichever is which
migrations_test() ->
    with_app(?SQL, fun(C, _) ->
        On = #{<<"connection">> => <<"reports">>},
        Default = all(default),
        #{<<"runnable">> := true, <<"migrations">> := Pending} = json(get(C, <<"migrations?connection=reports">>)),
        ?assertEqual([<<"pending">>, <<"pending">>], [S || #{<<"status">> := S} <- Pending]),
        ?assertEqual([<<"sales">>], [T || {T, _} <- all(reports)]),
        ?assertMatch(#{<<"applied">> := [<<"001_a.sql">>, <<"002_b.sql">>]}, json(post(C, <<"migrations/run">>, On))),
        ?assertMatch(#{<<"applied">> := []}, json(post(C, <<"migrations/run">>, On))),
        ?assertEqual(Default, all(default)),
        ?assertMatch(#{<<"migrations">> := [#{<<"status">> := <<"pending">>} | _]}, json(get(C, <<"migrations">>))),
        ?assertMatch(#{<<"migrations">> := [#{<<"status">> := <<"ran">>, <<"batch">> := 1} | _]}, json(get(C, <<"migrations?connection=reports">>))),
        %% The default one's own
        ?assertMatch(#{<<"applied">> := [_, _]}, json(post(C, <<"migrations/run">>, #{}))),
        Ran = all(default),
        ?assertMatch(#{<<"rolledBack">> := [<<"002_b.sql">>, <<"001_a.sql">>]}, json(post(C, <<"migrations/rollback">>, On))),
        ?assertEqual(Ran, all(default)),
        ?assertMatch(#{<<"rolledBack">> := []}, json(post(C, <<"migrations/rollback">>, On))),
        ?assertEqual([], [T || {T, _} <- all(reports), lists:member(T, [<<"a">>, <<"b">>])])
    end).

%% One that is written in Erlang calls lyn_db itself: nothing runs on another connection then
migrations_in_erlang_test() ->
    Files = [{"database/migrations/003_c.erl", <<"-module('003_c').\n-export([up/0, down/0]).\nup() -> lyn_db:exec_raw(<<\"CREATE TABLE c (id INTEGER)\">>).\ndown() -> lyn_db:exec_raw(<<\"DROP TABLE c\">>).\n">>} | ?SQL],
    with_app(Files, fun(C, Dir) ->
        Before = {all(default), all(reports)},
        ?assertMatch(#{<<"runnable">> := false, <<"migrations">> := [_, _, _]}, json(get(C, <<"migrations?connection=reports">>))),
        [?assertEqual({422, <<"This app's migrations run on the default connection only">>}, refusal(post(C, A, #{<<"connection">> => <<"reports">>})))
         || A <- [<<"migrations/run">>, <<"migrations/rollback">>]],
        ?assertError(default_connection_only, lyn_migrator:migrate(reports, filename:join(Dir, "database/migrations"))),
        ?assertError(default_connection_only, lyn_migrator:migrate(reports, [#{name => <<"x">>, up => fun() -> ok end}])),
        ?assertEqual(Before, {all(default), all(reports)}),
        ?assertMatch(#{<<"runnable">> := true}, json(get(C, <<"migrations">>))),
        ?assertMatch(#{<<"applied">> := [_, _, _]}, json(post(C, <<"migrations/run">>, #{}))),
        ?assertEqual(element(2, Before), all(reports))
    end).

%% Requests at once, each on its own connection: none sees the other's rows, or stays in the other's transaction
at_once_test() ->
    with_app(?SQL, fun(C, _) ->
        Ask = fun(N) ->
            {Conn, Table, Want} = case N rem 2 of 0 -> {<<"reports">>, <<"sales">>, 2}; 1 -> {<<"default">>, <<"people">>, 1} end,
            {Want, Want} = {Want, maps:get(<<"total">>, json(get(C, <<"db/rows?table=", Table/binary, "&connection=", Conn/binary>>)))}
        end,
        Holds = spawn_link(fun() -> lyn_db:transaction(reports, fun() -> receive go -> ok end end) end),
        timer:sleep(50),
        %% (the default connection doesn't wait for a transaction on the other one)
        ?assertMatch({1, 1}, Ask(1)),
        Holds ! go,
        Refs = [element(2, spawn_monitor(fun() -> _ = Ask(N) end)) || N <- lists:seq(1, 40)]
            ++ [element(2, spawn_monitor(fun() -> #{status := 200} = post(C, <<"migrations/run">>, #{<<"connection">> => X}) end)) || X <- [<<"reports">>, <<"default">>, <<"reports">>, <<"default">>]],
        [receive {'DOWN', R, _, _, Why} -> ?assertEqual(normal, Why) after 30000 -> error(timeout) end || R <- Refs],
        [?assertEqual([<<"001_a.sql">>, <<"002_b.sql">>], [N || #{<<"name">> := N} <- lyn_migrator:ran(X)]) || X <- [default, reports]],
        %% A process that dies in a transaction on it leaves neither the transaction nor the connection behind
        {Pid, Ref} = spawn_monitor(fun() -> lyn_db:transaction(reports, fun() -> lyn_db:execute(reports, <<"DELETE FROM sales">>, []), exit(self(), kill), timer:sleep(1000) end) end),
        receive {'DOWN', Ref, process, Pid, killed} -> ok end,
        ?assertMatch({2, 2}, Ask(2)),
        %% Its program ends, and many need it at the same moment: it is opened once (the second would close it under the first)
        [begin
             exit(lyn_db:connection(reports), kill),
             timer:sleep(20),
             Me = self(),
             [spawn_link(fun() -> Me ! {opened, lyn_db:connection(reports)} end) || _ <- lists:seq(1, 20)],
             ?assertMatch([_], lists:usort([receive {opened, P} -> P after 10000 -> error(timeout) end || _ <- lists:seq(1, 20)]))
         end || _ <- [1, 2, 3]],
        ?assertMatch({2, 2}, Ask(2))
    end).

%% One that is closed, or was never there, isn't the project's database under another name
closed_test() ->
    with_app([], fun(C, Dir) ->
        ok = lyn_db:close(reports),
        ?assertError({sql_error, 14, <<"No connection is called \"reports\": connect it first">>, _}, lyn_db:query(reports, <<"SELECT * FROM people">>, [])),
        ?assertError({sql_error, _, _, _}, lyn_db:execute(never, <<"DELETE FROM people">>, [])),
        ?assertMatch([_], lyn_db:query(<<"SELECT * FROM people">>)),
        ?assertEqual({404, <<"No connection is called \"reports\"">>}, refusal(get(C, <<"db/tables?connection=reports">>))),
        %% One whose program ended opens the same file again
        {ok, Pid} = lyn_db:connect(reports, filename:join(Dir, "reports.sqlite")),
        exit(Pid, kill),
        timer:sleep(50),
        ?assertMatch([_, _], lyn_db:query(reports, <<"SELECT * FROM sales">>, []))
    end).

%% A database that can't be read: the page says why, and no password
broken_test() ->
    with_app([], fun(C, Dir) ->
        File = filename:join(Dir, "broken.sqlite"),
        ok = file:write_file(File, binary:copy(<<"not a database ">>, 300)),
        {ok, _} = lyn_db:connect(broken, File),
        ?assertMatch({500, <<"file is not a database">>}, refusal(get(C, <<"db/tables?connection=broken">>))),
        ?assertMatch({500, _}, refusal(get(C, <<"db/rows?connection=broken&table=x">>))),
        ?assertMatch(#{status := 500}, post(C, <<"db/query">>, #{<<"connection">> => <<"broken">>, <<"sql">> => <<"SELECT * FROM x">>})),
        %% One table of many: the others are listed
        ok = lyn_db:exec_raw(<<"CREATE VIEW ok_view AS SELECT 1 AS n">>),
        ok = lyn_db:exec_raw(<<"CREATE TABLE gone (n INTEGER); CREATE VIEW of_gone AS SELECT n FROM gone; PRAGMA legacy_alter_table = ON; DROP TABLE gone">>),
        #{<<"tables">> := Tables} = json(get(C, <<"db/tables">>)),
        ?assertMatch([#{<<"rows">> := 1}], [T || #{<<"name">> := <<"people">>} = T <- Tables])
    end).

%% The app's own database can't be read: each action says so, or answers without it, and none looks as if nothing was there
broken_default_test() ->
    with_app([], fun(C, Dir) ->
        File = filename:join(Dir, "broken.sqlite"),
        ok = file:write_file(File, binary:copy(<<"not a database ">>, 300)),
        {ok, _} = lyn_db:connect(File),
        [?assertEqual({A, {500, <<"file is not a database">>}}, {A, refusal(get(C, A))}) || A <- [<<"db/tables">>, <<"db/rows?table=x">>, <<"migrations">>, <<"queue">>, <<"impersonation">>]],
        ?assertMatch(#{<<"dbConnected">> := false, <<"dbDriver">> := <<"sqlite">>, <<"tablesCount">> := 0}, json(get(C, <<"overview">>))),
        ?assertEqual({500, <<"file is not a database">>}, refusal(post(C, <<"db/query">>, #{<<"sql">> => <<"SELECT 1 FROM x">>}))),
        ?assertEqual({500, <<"file is not a database">>}, refusal(post(C, <<"impersonation/start">>, #{<<"id">> => 1}))),
        [?assertEqual({A, 200}, {A, maps:get(status, get(C, A))}) || A <- [<<"overview">>, <<"routes">>, <<"graph">>, <<"services">>, <<"middlewares">>, <<"cache">>, <<"live">>,
                                                                             <<"schedules">>, <<"mail">>, <<"profiler">>, <<"diagnostics">>, <<"ui/catalog">>, <<"db/connections">>]],
        [?assertMatch({A, #{status := 500}}, {A, post(C, A, #{<<"all">> => true})}) || A <- [<<"queue/work">>, <<"queue/retry">>, <<"queue/forget">>, <<"migrations/run">>, <<"migrations/rollback">>]],
        Admin = fun(A) -> lyn_test:get(C, <<"/_lyn/admin/api/", A/binary>>, #{headers => #{<<"x-lyn-admin">> => <<"1">>}}) end,
        %% (the console can't know who may use it: it stays closed, and says nothing of the database)
        [?assertMatch({A, #{status := 503}}, {A, Admin(A)}) || A <- [<<"schema">>, <<"docs">>, <<"rbac">>, <<"rbac/inspect?userId=1">>]],
        [?assertEqual({A, nomatch}, {A, binary:match(maps:get(body, Admin(A)), <<"file is not">>)}) || A <- [<<"schema">>, <<"rbac">>]]
    end).

%% An app that never chose a database: nothing makes one for it, and what needs one says so before it looks at the rest.
%% One that names it in lyn.json has one, although its file comes with the first query.
no_database_test() ->
    with_app([], fun(C, Dir) ->
        Needs = [{<<"db/query">>, #{}}, {<<"db/query">>, #{<<"sql">> => <<"SELECT 1">>}}, {<<"migrations/run">>, #{}}, {<<"migrations/rollback">>, #{}},
                 {<<"queue/work">>, #{}}, {<<"queue/retry">>, #{}}, {<<"queue/forget">>, #{}}],
        close_all(),
        ok = file:delete(filename:join(Dir, "app.sqlite")),
        ?assertMatch(#{status := 200}, post(C, <<"db/query">>, #{<<"sql">> => <<"SELECT 1">>})),
        ok = lyn_db:close(),
        ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{}">>),
        lyn_state:clear_req(),
        Bare = lyn_test:new(Dir),
        [?assertEqual({A, {400, <<"Database is not connected">>}}, {A, refusal(post(Bare, A, B))}) || {A, B} <- Needs],
        ?assertEqual({400, <<"Database is not connected">>}, refusal(get(Bare, <<"db/rows?table=x">>))),
        ?assertMatch(#{<<"dbConnected">> := false, <<"dbDriver">> := null, <<"tablesCount">> := 0}, json(get(Bare, <<"overview">>))),
        ?assertNot(filelib:is_file(filename:join([Dir, "database", "app.sqlite"])))
    end).

%% A page number that SQLite can't count to is a page behind the last one
page_number_test() ->
    with_app([], fun(C, _) ->
        [?assertMatch({P, #{<<"items">> := [], <<"total">> := 1, <<"hasMore">> := false}}, {P, json(get(C, <<"db/rows?table=people&page=", P/binary>>))})
         || P <- [<<"99999999999999999999">>, <<"9223372036854775807">>, <<"2">>]],
        ?assertMatch(#{<<"items">> := [_], <<"page">> := 1}, json(get(C, <<"db/rows?table=people&page=-5">>)))
    end).

%% A number isn't text
text_fields_test() ->
    with_app([], fun(C, _) ->
        [?assertMatch({A, #{status := 422, json := #{<<"error">> := <<"\"", _/binary>>}}}, {A, post(C, A, B)})
         || {A, B} <- [{<<"live/send">>, #{<<"channel">> => 5}}, {<<"live/send">>, #{<<"channel">> => <<"a">>, <<"payload">> => 5}}, {<<"schedules/run">>, #{<<"id">> => 5}},
                       {<<"cache/forget">>, #{<<"key">> => 1.5}}, {<<"impersonation/start">>, #{<<"email">> => 7}}, {<<"db/query">>, #{<<"sql">> => 1}}]]
    end).

%% Migrations given as functions: one without a way back is only forgotten
functions_test() ->
    with_app([], fun(_, _) ->
        ok = lyn_migrator:ensure_table(),
        List = [#{name => <<"1">>, up => fun() -> lyn_db:exec_raw(<<"CREATE TABLE one (n INTEGER)">>) end}],
        ?assertMatch(#{applied := [<<"1">>]}, lyn_migrator:migrate(List)),
        ?assertMatch(#{rolled_back := [<<"1">>]}, lyn_migrator:rollback(List)),
        ?assertMatch([#{ran := false}], lyn_migrator:status(List)),
        ?assertMatch(#{rows := [#{<<"n">> := 1}], count := 1}, lyn_db:read(<<"SELECT 1 AS n">>, 10, 1000))
    end).
