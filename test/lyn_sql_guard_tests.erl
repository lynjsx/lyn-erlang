-module(lyn_sql_guard_tests).
-include_lib("eunit/include/eunit.hrl").

%% Studio's SQL Runner decides what is a single read; what it lets through runs with SQLite's query_only on.

problems_test() ->
    Reads = [<<"SELECT 1">>, <<"select * from t;;">>, <<"  WITH x AS (SELECT 1) SELECT * FROM x">>, <<"VALUES (1), (2)">>,
             <<"EXPLAIN QUERY PLAN SELECT 1">>, <<"SHOW TABLES">>, <<"DESCRIBE t">>, <<"DESC t">>,
             <<"PRAGMA table_info(users)">>, <<"PRAGMA main.table_info(\"users\")">>, <<"PRAGMA user_version">>, <<"pragma Foreign_Key_List('t')">>,
             <<"SELECT 'it''s; DROP TABLE x' AS a">>, <<"SELECT \"a\"\"b\" FROM [my table]">>, <<"SELECT `x` FROM t">>,
             <<"SELECT 1 -- a comment; DROP\n">>, <<"SELECT 1 -- ends the text">>, <<"SELECT /* note */ 1">>, <<"SELECT 1 -- windows\r\n FROM t">>,
             <<"SELECT 'é ünï 🎉 </script>'"/utf8>>, <<"SELECT 9007199254740993">>, <<"SELECT a.updated_at FROM t a">>,
             <<"SELECT \"insert\" FROM t">>, <<"SELECT max(id), count(*) FROM t">>],
    [?assertEqual({Sql, undefined}, {Sql, lyn_sql_guard:problem(Sql)}) || Sql <- Reads],
    Writes = [
        {<<"SELECT 1; SELECT 2">>, <<"only one statement at a time">>},
        {<<"UPDATE t SET a = 1">>, <<"a read starts with SELECT, WITH, VALUES, EXPLAIN, SHOW, DESCRIBE or PRAGMA">>},
        {<<>>, <<"a read starts with SELECT, WITH, VALUES, EXPLAIN, SHOW, DESCRIBE or PRAGMA">>},
        {<<" ;; ">>, <<"a read starts with SELECT, WITH, VALUES, EXPLAIN, SHOW, DESCRIBE or PRAGMA">>},
        {<<"'SELECT'">>, <<"a read starts with SELECT, WITH, VALUES, EXPLAIN, SHOW, DESCRIBE or PRAGMA">>},
        {<<"SELECT * INTO copy FROM t">>, <<"INTO is not for reading">>},
        {<<"SELECT 1.0INTO x">>, <<"INTO is not for reading">>},
        {<<"WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d">>, <<"DELETE is not for reading">>},
        {<<"SHOW x INTO y">>, <<"INTO is not for reading">>},
        {<<"EXPLAIN ANALYZE SELECT 1">>, <<"ANALYZE is not for reading">>},
        {<<"SELECT load_extension('evil')">>, <<"LOAD_EXTENSION() does more than read the database">>},
        {<<"SELECT \"writefile\"('x', 'y')">>, <<"WRITEFILE() does more than read the database">>},
        {<<"SELECT pg_sleep(10)">>, <<"PG_SLEEP() does more than read the database">>},
        {<<"PRAGMA user_version = 5">>, <<"PRAGMA user_version would set a value">>},
        {<<"PRAGMA journal_mode(WAL)">>, <<"PRAGMA journal_mode would set a value">>},
        {<<"PRAGMA table_info(.)">>, <<"PRAGMA table_info would set a value">>},
        {<<"PRAGMA writable_schema">>, <<"PRAGMA writable_schema is not one of those that only read">>},
        {<<"PRAGMA">>, <<"PRAGMA  is not one of those that only read">>},
        {<<"PRAGMA 'user_version'">>, <<"PRAGMA 'user_version' is not one of those that only read">>},
        {<<"SELECT 1", 0, "; DROP TABLE t">>, <<"it contains a NUL byte">>},
        {<<"SELECT 1 -- note\r; DROP TABLE t">>, <<"a comment contains a carriage return">>},
        {<<"SELECT /* a /* b */ 1">>, <<"a comment is nested, not closed, or one that the server runs (/*! */)">>},
        {<<"SELECT /*! DROP */ 1">>, <<"a comment is nested, not closed, or one that the server runs (/*! */)">>},
        {<<"SELECT /*+ hint */ 1">>, <<"a comment is nested, not closed, or one that the server runs (/*! */)">>},
        {<<"SELECT 1 /* open">>, <<"a comment is nested, not closed, or one that the server runs (/*! */)">>},
        {<<"SELECT ", 16#C2, "A">>, <<"it is not UTF-8 text">>},
        {<<"SELECT '", 16#FF, "'">>, <<"it is not UTF-8 text">>},
        {<<"SELECT 'open">>, <<"a quote is not closed">>},
        {<<"SELECT [open">>, <<"a quote is not closed">>},
        {<<"SELECT 1\x{a0}INTO x"/utf8>>, <<"it has a space outside quotes that is not an ordinary one">>},
        {<<"SELECT 1\x{2028}; DROP"/utf8>>, <<"it has a space outside quotes that is not an ordinary one">>}
    ],
    [?assertEqual({Sql, Want}, {Sql, lyn_sql_guard:problem(Sql)}) || {Sql, Want} <- Writes].

%% A write that got past the rules is refused by SQLite, and the connection writes again afterwards
select_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    try lyn_db:close() catch _:_ -> ok end,
    Dir = lyn_test:tmp_dir("sql guard"),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    {ok, _} = lyn_db:connect(filename:join(Dir, "app.sqlite")),
    try
        ok = lyn_db:exec_raw(<<"CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)">>),
        _ = lyn_db:execute(<<"INSERT INTO t (name) VALUES ('a')">>, []),
        ?assertEqual(#{rows => [#{<<"id">> => 1, <<"name">> => <<"a">>}], count => 1}, lyn_sql_guard:read(<<"SELECT * FROM t">>)),
        [?assertError(_, lyn_sql_guard:read(Sql)) || Sql <- [
            <<"INSERT INTO t (name) VALUES ('b') RETURNING id">>, <<"DELETE FROM t">>, <<"DROP TABLE t">>, <<"CREATE TABLE u (a)">>,
            <<"PRAGMA user_version = 7">>, <<"SELECT 1; DELETE FROM t">>, <<"SELECT 1; SELECT 2">>, <<"SELECT ?">>, <<>>, <<"SELEC 1">>]],
        ?assertMatch(#{changes := 1}, lyn_db:execute(<<"INSERT INTO t (name) VALUES ('c')">>, [])),
        ?assertEqual(2, length(lyn_db:query(<<"SELECT * FROM t">>, []))),
        ?assertEqual(0, maps:get(<<"user_version">>, lyn_db:query_one(<<"PRAGMA user_version">>, [])))
    after
        lyn_db:close(),
        file:del_dir_r(Dir)
    end.
