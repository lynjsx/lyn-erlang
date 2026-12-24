-module(lyn_sqlite_port_tests).
-include_lib("eunit/include/eunit.hrl").

%% The app's one connection to SQLite: a query that is stopped, or whose caller is gone, changes nothing for the
%% next one. Its answer never goes to another query, and a read never leaves the connection read-only.

%% Never ends by itself
-define(ENDLESS, <<"WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT COUNT(*) AS c FROM n">>).

with_port(Fun) -> with_port(#{}, Fun).
with_port(Opts, Fun) ->
    {ok, Pid} = lyn_sqlite_port:start_link(Opts#{path => <<":memory:">>}),
    {ok, _} = lyn_sqlite_port:exec_raw(Pid, <<"CREATE TABLE t (id INTEGER PRIMARY KEY, v)">>),
    try Fun(Pid) after unlink(Pid), lyn_sqlite_port:close(Pid) end.

rows(Pid, Sql) -> rows(Pid, Sql, []).
rows(Pid, Sql, Values) -> {ok, #{rows := Rows}} = lyn_sqlite_port:query(Pid, Sql, Values), Rows.

a_query_that_takes_too_long_test() ->
    with_port(#{query_ms => 100}, fun(Pid) ->
        ?assertMatch({error, {_, <<_/binary>>}}, lyn_sqlite_port:query(Pid, ?ENDLESS)),
        %% The next ones get their own answers
        ?assertEqual([#{<<"mine">> => 1}], rows(Pid, <<"SELECT 1 AS mine">>)),
        ?assertEqual([#{<<"mine">> => 2}], rows(Pid, <<"SELECT 2 AS mine">>)),
        [] = rows(Pid, <<"INSERT INTO t (v) VALUES (1)">>),
        ?assertEqual([#{<<"n">> => 1}], rows(Pid, <<"SELECT COUNT(*) AS n FROM t">>))
    end).

%% Longer than gen_server's usual 5 seconds: the caller waits for its answer, and nobody else gets it
a_long_query_keeps_its_answer_test_() ->
    {timeout, 60, fun() ->
        with_port(fun(Pid) ->
            Self = self(),
            Slow = <<"WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 60000000) SELECT COUNT(*) AS slow FROM n">>,
            spawn_link(fun() -> Self ! {slow, erlang:monotonic_time(millisecond), rows(Pid, Slow), erlang:monotonic_time(millisecond)} end),
            timer:sleep(50),
            ?assertEqual([#{<<"other">> => <<"b">>}], rows(Pid, <<"SELECT 'b' AS other">>)),
            receive {slow, T0, Rows, T1} ->
                ?assertEqual([#{<<"slow">> => 60000000}], Rows),
                io:format(user, "~n(the long query took ~p ms)~n", [T1 - T0])
            end
        end)
    end}.

a_read_that_is_stopped_test() ->
    with_port(fun(Pid) ->
        ?assertMatch({error, {_, <<_/binary>>}}, lyn_sqlite_port:read(Pid, ?ENDLESS, 200, 100)),
        ?assertMatch({ok, #{changes := 1}}, lyn_sqlite_port:query(Pid, <<"INSERT INTO t (v) VALUES (1)">>)),
        %% The request that asked was closed: its process is gone while the read runs
        Asks = spawn(fun() -> lyn_sqlite_port:read(Pid, ?ENDLESS, 200, 300) end),
        timer:sleep(50),
        exit(Asks, kill),
        ?assertMatch({ok, #{changes := 1}}, lyn_sqlite_port:query(Pid, <<"INSERT INTO t (v) VALUES (2)">>)),
        ?assertEqual([#{<<"v">> => 1}, #{<<"v">> => 2}], rows(Pid, <<"SELECT v FROM t ORDER BY id">>))
    end).

%% SQLite itself refuses to write in a read, whatever the statement looks like; a read that fails leaves no trace either
a_read_only_reads_test() ->
    with_port(fun(Pid) ->
        [?assertMatch({Sql, {error, {_, <<_/binary>>}}}, {Sql, lyn_sqlite_port:read(Pid, Sql, 200, 1000)})
         || Sql <- [<<"INSERT INTO t (v) VALUES (1)">>, <<"WITH x AS (SELECT 1) DELETE FROM t">>, <<"CREATE TABLE u (a)">>, <<"DROP TABLE t">>,
                    <<"SELECT * FROM nothing_here">>, <<"SELEC 1">>, <<"SELECT 1; INSERT INTO t (v) VALUES (1)">>]],
        ?assertEqual([#{<<"n">> => 0}], rows(Pid, <<"SELECT COUNT(*) AS n FROM t">>)),
        [] = rows(Pid, <<"INSERT INTO t (v) VALUES (1)">>),
        %% The first rows, and how many there are
        Many = <<"WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000) SELECT i FROM n">>,
        ?assertMatch({ok, #{rows := [#{<<"i">> := 1}, #{<<"i">> := 2}], changes := 1000}}, lyn_sqlite_port:read(Pid, Many, 2, 5000))
    end).

values_test() ->
    with_port(fun(Pid) ->
        Back = fun(V) -> [#{<<"v">> := Got}] = rows(Pid, <<"SELECT ? AS v">>, [V]), Got end,
        [?assertEqual(V, Back(V)) || V <- [0, -1, 9223372036854775807, -9223372036854775808, 1.5, <<>>, <<"a", 0, "b">>, <<"é ☕"/utf8>>, <<0, 255>>, undefined]],
        ?assertEqual([undefined, undefined, 1, 0, <<"word">>, <<"é"/utf8>>, <<255, 0>>], [Back(V) || V <- [null, nil, true, false, word, [233], {blob, <<255, 0>>}]]),
        %% More than 64 bits: every digit, and no other row's id
        [] = rows(Pid, <<"INSERT INTO t (id, v) VALUES (1, 'one')">>),
        ?assertEqual(<<"18446744073709551617">>, Back(18446744073709551617)),
        ?assertEqual([], rows(Pid, <<"SELECT * FROM t WHERE id = ?">>, [18446744073709551617])),
        %% What SQLite has no type for is the caller's mistake: the connection lives on
        ?assertError(_, lyn_sqlite_port:query(Pid, <<"SELECT ?">>, [#{}])),
        ?assertError(_, lyn_sqlite_port:query(Pid, <<"SELECT ?">>, [{a, b}])),
        ?assertEqual([<<"Infinity">>, <<"-Infinity">>], [maps:get(<<"v">>, hd(rows(Pid, <<"SELECT ", S/binary, "9e999 AS v">>))) || S <- [<<>>, <<"-">>]]),
        ?assertEqual([#{<<"one">> => 1}], rows(Pid, <<"SELECT 1 AS one">>)),
        ?assertMatch({error, {_, <<_/binary>>}}, lyn_sqlite_port:query(Pid, <<"SELECT ?, ?">>, [1]))
    end).

%% A transaction whose process dies is rolled back, and those who waited go on
a_transaction_whose_owner_dies_test() ->
    with_port(fun(Pid) ->
        Self = self(),
        Owner = spawn(fun() ->
            {ok, _} = lyn_sqlite_port:begin_tx(Pid, <<"BEGIN IMMEDIATE">>),
            {ok, _} = lyn_sqlite_port:query(Pid, <<"INSERT INTO t (v) VALUES ('lost')">>),
            Self ! begun,
            receive never -> ok end
        end),
        receive begun -> ok end,
        spawn_link(fun() -> Self ! {waited, rows(Pid, <<"SELECT COUNT(*) AS n FROM t">>)} end),
        receive {waited, _} = Early -> ?assertEqual(waits, Early) after 100 -> ok end,
        exit(Owner, kill),
        ?assertEqual([#{<<"n">> => 0}], receive {waited, R} -> R after 5000 -> timeout end)
    end).

a_file_that_cannot_be_opened_test() ->
    Dir = lyn_test:tmp_dir("sqlite"),
    ok = filelib:ensure_path(Dir),
    ok = file:write_file(filename:join(Dir, "text.sqlite"), binary:copy(<<"not a database ">>, 100)),
    process_flag(trap_exit, true),
    try
        %% SQLite looks at the file when it is first used: each query says what is wrong with it
        {ok, Pid} = lyn_sqlite_port:start_link(#{path => filename:join(Dir, "text.sqlite")}),
        ?assertMatch({error, {_, <<"file is not a database">>}}, lyn_sqlite_port:query(Pid, <<"SELECT * FROM sqlite_master">>)),
        ?assertMatch({error, {_, <<"file is not a database">>}}, lyn_sqlite_port:read(Pid, <<"SELECT * FROM sqlite_master">>, 1, 100)),
        ok = lyn_sqlite_port:close(Pid),
        ok = lyn_sqlite_port:close(Pid)
    after
        process_flag(trap_exit, false),
        file:del_dir_r(Dir)
    end.

%% A program that isn't Lyn's side of the protocol, or garbage: an error, not a crash
frames_test() ->
    {ok, Bin} = lyn_package:file(["priv", "lyn_sqlite_port"]),
    Port = open_port({spawn_executable, Bin}, [binary, {packet, 4}, exit_status, use_stdio]),
    try
        [begin
             port_command(Port, F),
             ?assertMatch({F, <<1, _/binary>>}, {F, receive {Port, {data, D}} -> D; {Port, {exit_status, S}} -> {stopped, S} after 5000 -> timeout end})
         end || F <- [<<99>>, <<1>>, <<1, 0, 0, 1, 0, "x">>, <<2>>, <<2, 0, 0, 0, 9, "x">>, <<3>>, <<3, 0:32, 5:32, "x">>, <<5>>, <<5, 0:96>>, <<5, 1:32, 1:32, 99:32, "x">>]]
    after port_close(Port)
    end.
