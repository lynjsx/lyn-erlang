-module(lyn_sql_columns_tests).
-include_lib("eunit/include/eunit.hrl").

%% Which columns the placeholders of a statement belong to: by the columns of an INSERT, by what a value is compared
%% with, inside brackets, and never slowly.

%% The columns of each placeholder, in order
columns(Sql) ->
    case lyn_sql_columns:of_placeholders(Sql) of
        unknown -> unknown;
        Found -> [C || {_, C} <- lists:sort(maps:to_list(Found))]
    end.

same(Cases) -> [?assertEqual({Sql, Columns}, {Sql, columns(Sql)}) || {Sql, Columns} <- Cases].

insert_test() ->
    same([
        {<<"INSERT INTO t (a, secret, b) VALUES (1, ?, ?)">>, [[<<"secret">>], [<<"b">>]]},
        {<<"insert\n into\tt(a,secret)values(1,?)">>, [[<<"secret">>]]},
        {<<"INSERT INTO t (a, secret, b) VALUES ('x, (?', ?, NULL), (?, 'it''s', ?)">>, [[<<"secret">>], [<<"a">>], [<<"b">>]]},
        {<<"INSERT INTO t (a, b, secret) VALUES (?, -1.5e3, ?),(?,?,?)">>, [[<<"a">>], [<<"secret">>], [<<"a">>], [<<"b">>], [<<"secret">>]]},
        {<<"INSERT INTO t (a, secret, b) VALUES (COALESCE(?, 1, 2), LOWER(?), ?)">>, [[<<"a">>], [<<"secret">>], [<<"b">>]]},
        {<<"INSERT INTO t (a, secret) VALUES (/* , ? */ 1, -- , ?\n ?)">>, [[<<"secret">>]]},
        {<<"INSERT INTO t (a, secret) VALUES (CASE WHEN ? THEN 1 ELSE 2 END, ?)">>, [[<<"a">>], [<<"secret">>]]},
        {<<"INSERT INTO \"my db\".\"my (t)\" (\"a, b\", \"secret\"\" (x)\") VALUES (1, ?)">>, [[<<"secret\" (x)">>]]},
        {<<"INSERT INTO `s`.`t` (`a`, `VALUES`, `secret`) VALUES (1, 2, ?)">>, [[<<"secret">>]]},
        {<<"INSERT INTO [my t] ([a], [secret (x)]) VALUES (1, ?)">>, [[<<"secret (x)">>]]},
        {<<"INSERT INTO t (\"ключ\", пароль) VALUES (1, ?)"/utf8>>, [[<<"пароль"/utf8>>]]},
        {<<"INSERT OR REPLACE INTO t AS x (a, secret) VALUES (1, ?)">>, [[<<"secret">>]]},
        {<<"REPLACE INTO t (a, secret) VALUES (1, ?)">>, [[<<"secret">>]]},
        {<<"INSERT INTO t (a, secret) VALUES (1, ?) ON CONFLICT (a) DO UPDATE SET b = ?, secret = excluded.secret, c = ? RETURNING id">>,
         [[<<"secret">>], [<<"b">>], [<<"c">>]]},
        {<<"INSERT INTO a (x, y) VALUES (?, ?); UPDATE b SET z = ?">>, [[<<"x">>], [<<"y">>], [<<"z">>]]},
        %% What it selects goes into the same columns, and what it is chosen by doesn't
        {<<"INSERT INTO t (a, secret, b) SELECT 1, ?, ? FROM u WHERE id = ? UNION ALL SELECT ?, ?, 3">>,
         [[<<"secret">>], [<<"b">>], [<<"id">>], [<<"a">>], [<<"secret">>]]},
        {<<"INSERT INTO t (a, secret) (SELECT 1, ? FROM u WHERE id = ?)">>, [[<<"secret">>], [<<"id">>]]},
        {<<"INSERT INTO t (a, secret) WITH u AS (SELECT 1 WHERE n = ?) SELECT 1, ? FROM u">>, [[<<"n">>], [<<"secret">>]]},
        {<<"WITH u AS (SELECT id FROM v WHERE n = ?) INSERT INTO t (a, secret) SELECT id, ? FROM u">>, [[<<"n">>], [<<"secret">>]]},
        %% Without the names of its columns, or with more values than names
        {<<"INSERT INTO t VALUES (1, ?, ?)">>, [[unknown], [unknown]]},
        {<<"INSERT INTO t (SELECT ?)">>, [[unknown]]},
        {<<"INSERT INTO t SELECT ?, ? FROM u WHERE id = ?">>, [[unknown], [unknown], [<<"id">>]]},
        {<<"INSERT INTO t (a) VALUES (?, ?)">>, [[<<"a">>], [unknown]]},
        {<<"SELECT * FROM (VALUES (?, ?)) v">>, [[unknown], [unknown]]},
        {<<"INSERT INTO t DEFAULT VALUES">>, []}, {<<"INSERT INTO t">>, []}, {<<"INSERT">>, []}, {<<"INSERT INTO t (a">>, []}, {<<>>, []},
        %% MySQL's VALUE, names with $, brackets where a name should be, and a CASE without its END
        {<<"INSERT INTO t (a, secret) VALUE (1, ?)">>, [[<<"secret">>]]}, {<<"INSERT INTO t (a, my$secret) VALUES (1, ?)">>, [[<<"my$secret">>]]},
        {<<"INSERT INTO t (a, = secret) VALUES (1, ?)">>, [[<<"secret">>]]},
        {<<"INSERT INTO t (a, secret) VALUES (CASE WHEN a THEN 1, ?)">>, [[<<"a">>]]}
    ]),
    %% A query inside a value belongs to both
    ?assertEqual([[<<"a">>], [<<"owner">>, <<"token">>]], columns(<<"INSERT INTO t (a, owner) VALUES (?, (SELECT id FROM u WHERE token = ?))">>)).

compared_test() ->
    same([
        {<<"SELECT * FROM t WHERE \"t\".\"secret\" = ? OR b <> ?">>, [[<<"secret">>, <<"t">>], [<<"b">>]]},
        {<<"SELECT * FROM t WHERE ? = secret AND ? <> b">>, [[<<"secret">>], [<<"b">>]]},
        {<<"SELECT * FROM t WHERE LOWER(?) = secret">>, [[<<"secret">>]]},
        {<<"SELECT * FROM t WHERE secret IN (?, ?) AND b NOT IN (?) AND c NOT LIKE ? AND ? < d">>, [[<<"secret">>], [<<"secret">>], [<<"b">>], [<<"c">>], [<<"d">>]]},
        {<<"SELECT * FROM t WHERE secret BETWEEN ? AND ? AND ? = b">>, [[<<"secret">>], [<<"secret">>], [<<"b">>]]},
        {<<"SELECT * FROM t WHERE (a, secret) = (?, ?)">>, [[<<"a">>], [<<"secret">>]]},
        {<<"SELECT * FROM t WHERE (a, secret) IN ((?, ?), (?, ?)) AND b = ?">>, [[<<"a">>], [<<"secret">>], [<<"a">>], [<<"secret">>], [<<"b">>]]},
        {<<"SELECT * FROM t WHERE (a, secret) IN (VALUES (?, ?))">>, [[unknown], [unknown]]},
        {<<"SELECT * FROM t WHERE data->>'token' = ?">>, [[<<"data">>, <<"token">>]]},
        {<<"SELECT * FROM t WHERE data->'token' = ?">>, [[<<"data">>, <<"token">>]]},
        {<<"UPDATE t SET a = a + ?, secret = COALESCE(?, secret) WHERE LOWER(d) = ?">>, [[<<"a">>], [<<"secret">>], [<<"d">>]]},
        {<<"UPDATE t SET a = REPLACE(a, ?, ?), secret = ?">>, [[<<"a">>], [<<"a">>], [<<"secret">>]]},
        {<<"SELECT * FROM t LIMIT ? OFFSET ?">>, [[], []]},
        {<<"SELECT '?', \"a?\" FROM t WHERE c = ? /* ? */ -- ?">>, [[<<"c">>]]},
        {<<"SELECT ? /* never ends">>, [[]]},
        %% Numbers and names: the same placeholder in two places belongs to both columns
        {<<"SELECT * FROM t WHERE token = ?2 AND name = ?1">>, [[<<"name">>], [<<"token">>]]},
        {<<"SELECT * FROM t WHERE name = :v OR token = :v OR a = @other OR b = $third">>, [[<<"name">>, <<"token">>], [<<"a">>], [<<"b">>]]}
    ]),
    %% The column of a cast is among them
    ?assert(lists:member(<<"secret">>, hd(columns(<<"SELECT * FROM t WHERE CAST(? AS TEXT) = secret">>)))),
    ?assert(lists:member(<<"secret">>, hd(columns(<<"SELECT * FROM t WHERE ?::text = secret">>)))),
    %% Both in a CASE: what it compares, and where its value goes
    [Which, Then] = columns(<<"UPDATE t SET secret = CASE WHEN c = ? THEN ? ELSE b END">>),
    ?assert(lists:member(<<"c">>, Which)),
    ?assertEqual([<<"secret">>], Then).

%% Brackets and quotes that don't fit, and long statements: an answer soon, or none
odd_test() ->
    same([{<<") ] END , ? (">>, [[]]}, {<<"? = [a, ?] CASE ? (">>, [[], [], []]}, {<<"SELECT :: @ $ ?">>, [[]]}, {<<"SELECT a[?], [ ? ]">>, [[], []]}]),
    [?assertEqual({S, unknown}, {S, columns(S)}) || S <- [<<"SELECT 'open ?">>, <<"SELECT \"open ?">>, <<"SELECT `open ?">>, <<"SELECT 'a''">>]],
    ?assertEqual(unknown, columns(binary:copy(<<"(">>, 5000))),
    ?assertEqual(unknown, columns(<<"INSERT INTO t (secret) VALUES ('", (binary:copy(<<"x">>, 5000000))/binary, "', ?)">>)),
    Soon = fun(Sql) ->
        {Micro, Found} = timer:tc(fun() -> lyn_sql_columns:of_placeholders(Sql) end),
        ?assert(Micro < 5000000),
        Found
    end,
    Many = Soon(<<"INSERT INTO t (a, secret) VALUES (?, ?)", (binary:copy(<<",(?,?)">>, 20000))/binary>>),
    ?assertEqual({40002, [<<"secret">>]}, {map_size(Many), maps:get(40002, Many)}),
    [Soon(binary:copy(Part, 190000 div byte_size(Part))) || Part <- [<<"a ">>, <<"a.">>, <<"[">>, <<"(?),">>, <<"''">>, <<"/*">>, <<"CASE ">>, <<"? = a OR ">>, <<"INSERT (">>, <<"a,">>]].

%% What the profiler makes of it: a statement it can't read hides every text, and keeps the start of a long one
long_statement_test() ->
    Hidden = lyn_redact:mask(),
    Long = <<"INSERT INTO t (note, token) VALUES (?, ?) /* ", (binary:copy(<<"x">>, 5000000))/binary, " */">>,
    ?assertEqual([Hidden, Hidden, 5, null], lyn_redact:bindings(Long, [<<"n">>, <<"t">>, 5, undefined], [])),
    ?assertEqual([<<"n">>, Hidden], lyn_redact:bindings(<<"INSERT INTO t (note, token) VALUES (?, ?)">>, [<<"n">>, <<"t">>], [])),
    ?assertEqual([Hidden, 5], lyn_redact:bindings(<<"INSERT INTO t VALUES (?, ?)">>, [<<"n">>, 5], [])),
    Kept = lyn_redact:statement(Long, []),
    ?assert(byte_size(Kept) < 70000),
    ?assertEqual(<<"INSERT INTO t (note, token)">>, binary:part(Kept, 0, 27)).
