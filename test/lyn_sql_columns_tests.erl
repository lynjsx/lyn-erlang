-module(lyn_sql_columns_tests).
-include_lib("eunit/include/eunit.hrl").

%% Which columns the placeholders of a statement belong to: by the columns of an INSERT, by what a value is compared
%% with, inside brackets, and never slowly. The table of statements is the same as lyn-php's (tests/ProfilerTest.php).

%% The columns of each placeholder in order, those of one with + between them, `?` where the statement doesn't tell
columns(Sql) ->
    case lyn_sql_columns:of_placeholders(Sql) of
        unknown -> unknown;
        Found -> in_order(iolist_to_binary(lists:join($\s, [lists:join($+, [text(C) || C <- maps:get(N, Found, [unknown])])
                                                           || N <- lists:seq(1, lists:max([0 | maps:keys(Found)]))])))
    end.

text(unknown) -> <<"?">>;
text(Name) -> Name.

in_order(Text) -> [lists:sort(binary:split(P, <<"+">>, [global])) || P <- binary:split(Text, <<" ">>, [global])].

columns_test_() ->
    [{Sql, ?_assertEqual(in_order(Expected), columns(Sql))} || {Sql, Expected} <- [
        {<<"INSERT INTO t (a, secret, b) VALUES (1, ?, ?)">>, <<"secret b">>},
        {<<"INSERT INTO t (a, secret, b) VALUES ('x, (?', ?, NULL), (?, 'it''s', ?)">>, <<"secret a b">>},
        {<<"INSERT INTO t (a, secret, b) VALUES (COALESCE(?, 1, 2), LOWER(?), ?)">>, <<"a secret b">>},
        {<<"INSERT INTO t (a, b, secret) VALUES (?, -1.5e3, ?),(?,?,?)">>, <<"a secret a b secret">>},
        {<<"INSERT INTO t (a, secret) VALUES (/* , ? */ 1, -- , ?\n ?)">>, <<"secret">>},
        {<<"INSERT INTO t (a, tags, secret) VALUES (1, ARRAY[?, ?], ?)">>, <<"tags tags secret">>},
        {<<"INSERT INTO t (a, secret) VALUES (CASE WHEN ? THEN 1 ELSE 2 END, ?)">>, <<"a secret">>},
        {<<"INSERT INTO t (a, owner) VALUES (?, (SELECT id FROM u WHERE token = ?))">>, <<"a owner+token">>},
        {<<"INSERT INTO \"my db\".\"my (t)\" (\"a, b\", \"secret\"\" (x)\") VALUES (1, ?)">>, <<"secret\" (x)">>},
        {<<"INSERT INTO `s`.`t` (`a`, `VALUES`, `secret`) VALUES (1, 2, ?)">>, <<"secret">>},
        {<<"INSERT INTO [dbo].[my t] ([a], [secret (x)]) OUTPUT inserted.id VALUES (1, ?)">>, <<"secret (x)">>},
        {<<"insert\n into\tt(a,secret)values(1,?)">>, <<"secret">>},
        {<<"INSERT INTO t (\"ключ\", пароль) VALUES (1, ?)"/utf8>>, <<"пароль"/utf8>>},
        {<<"INSERT OR REPLACE INTO t (a, secret) VALUES (1, ?)">>, <<"secret">>},
        {<<"INSERT IGNORE INTO t (a, secret) VALUE (1, ?)">>, <<"secret">>},
        {<<"REPLACE INTO t (a, secret) VALUES (1, ?)">>, <<"secret">>},
        {<<"INSERT INTO t AS x (a, secret) OVERRIDING SYSTEM VALUE VALUES (1, ?)">>, <<"secret">>},
        {<<"INSERT INTO t (a, secret) VALUES (1, ?) ON CONFLICT (a) DO UPDATE SET b = ?, secret = excluded.secret, c = ? RETURNING id">>, <<"secret b c">>},
        {<<"INSERT INTO t (a, secret) VALUES (1, ?) ON DUPLICATE KEY UPDATE a = VALUES(a), secret = ?, b = ?">>, <<"secret secret b">>},
        {<<"INSERT INTO t SET a = ?, secret = ?">>, <<"a secret">>},
        {<<"INSERT INTO t (a, secret, b) SELECT 1, ?, ? FROM u WHERE id = ? UNION ALL SELECT ?, ?, 3">>, <<"secret b id a secret">>},
        {<<"INSERT INTO t (a, secret) (SELECT 1, ? FROM u WHERE id = ?)">>, <<"secret id">>},
        {<<"WITH u AS (SELECT id FROM v WHERE n = ?) INSERT INTO t (a, secret) SELECT id, ? FROM u">>, <<"n secret">>},
        {<<"INSERT INTO t (a, secret) WITH u AS (SELECT 1 WHERE n = ?) SELECT 1, ? FROM u">>, <<"n secret">>},
        {<<"INSERT INTO a (x, y) VALUES (?, ?); UPDATE b SET z = ?">>, <<"x y z">>},
        {<<"INSERT INTO t DEFAULT VALUES">>, <<"">>},
        {<<"INSERT INTO t VALUES (1, ?, ?)">>, <<"? ?">>},
        {<<"INSERT INTO t SELECT ?, ? FROM u WHERE id = ?">>, <<"? ? id">>},
        {<<"INSERT INTO t (a) VALUES (?, ?)">>, <<"a ?">>},
        {<<"INSERT INTO t">>, <<"">>},
        {<<"INSERT">>, <<"">>},
        {<<"MERGE INTO t USING (SELECT ? AS [a], ? AS [secret]) AS [s] ON (t.a = s.a) WHEN NOT MATCHED THEN INSERT ([a], [secret]) VALUES ([s].[a], ?);">>, <<"a secret secret">>},
        {<<"MERGE INTO t USING (VALUES (1, ?, ?), (?, ?, ?)) AS s (a, secret, b) ON t.a = s.a">>, <<"secret b a secret b">>},
        {<<"SELECT * FROM (VALUES (?, ?)) v">>, <<"? ?">>},
        {<<"SELECT * FROM (VALUES ROW(?, 1), ROW(2, ?)) AS v (a, secret)">>, <<"a+? secret+?">>},
        {<<"SELECT * FROM t WHERE a = 1 AND \"t\".\"secret\" = ? OR b <> ? LIMIT ? OFFSET ?">>, <<"secret b  ">>},
        {<<"SELECT * FROM t WHERE secret IN (?, ?) AND b NOT IN (?) AND c NOT LIKE ? AND ? < d">>, <<"secret secret b c d">>},
        {<<"SELECT * FROM t WHERE secret BETWEEN ? AND ? AND ? = b">>, <<"secret secret b">>},
        {<<"UPDATE t SET a = a + ?, secret = COALESCE(?, secret), b = CASE WHEN c = ? THEN ? ELSE b END WHERE LOWER(d) = ?">>, <<"a secret b+c b d">>},
        {<<"UPDATE t SET a = REPLACE(a, ?, ?), b = INSERT(b, 1, 2, ?), secret = ?">>, <<"a a b secret">>},
        {<<"SELECT * FROM t WHERE LOWER(?) = secret">>, <<"secret">>},
        {<<"SELECT * FROM t WHERE CAST(? AS TEXT) = secret">>, <<"secret+TEXT">>},
        {<<"SELECT ?, secret FROM t WHERE x->>'a' = ? AND data ?? 'k' AND e = ?">>, <<" x e">>},
        {<<"SELECT '?', \"a?\", `b?` FROM t WHERE a = $$ ? $$ AND b = $x$ ? $$ $x$ AND c = ? /* ? */ -- ?">>, <<"c">>},
        {<<"SELECT * FROM t WHERE (secret, a) = (?, ?) AND b = ?">>, <<"secret+a secret+a b">>},
        {<<"SELECT * FROM t WHERE (a, secret) IN ((?, ?), (?, ?))">>, <<"a+secret a+secret a+secret a+secret">>},
        {<<"UPDATE t SET (secret, a) = ROW(?, ?), b = ?">>, <<"secret+a secret+a b">>},
        {<<"SELECT * FROM t WHERE COALESCE(secret, '') = ? AND ? = COALESCE(b, secret, 'x')">>, <<"secret b+secret">>},
        {<<"SELECT * FROM t WHERE ? = LOWER(t.secret) OR ? = b">>, <<"secret b">>},
        {<<"SELECT * FROM t WHERE secret || a = ? AND ? IN (b, secret)">>, <<"secret+a b+secret">>},
        {<<"SELECT * FROM t WHERE (a = ? OR secret = ?) AND NOT (secret = 1 AND a = 2) AND b = ?">>, <<"a secret b">>},
        {<<"SELECT * FROM t WHERE secret IS NOT DISTINCT FROM ? AND SUBSTRING(secret FROM ? FOR 2) = b">>, <<"secret b+secret">>},
        {<<"SELECT * FROM t WHERE ? = (SELECT secret FROM u WHERE id = ? LIMIT 1) AND a = ?::text">>, <<"secret id a">>},
        {<<"SELECT ARRAY[?], b FROM t WHERE secret && ARRAY[?] AND ARRAY[?, 1] = a AND secret = ANY(ARRAY[?])">>, <<" secret a secret">>},
        {<<"UPDATE t SET a = ARRAY[?], secret = ARRAY[b, ?]">>, <<"a secret+b">>},
        {<<"SELECT * FROM t WHERE CASE secret WHEN ? THEN 1 WHEN ? THEN ? ELSE ? END = b">>, <<"b+secret b+secret b b">>},
        {<<"SELECT * FROM t WHERE CASE ? WHEN 1 THEN 2 WHEN secret THEN a END = b">>, <<"b+secret">>},
        {<<"SELECT CASE WHEN secret = ? AND c = ? THEN b WHEN c = ? THEN ? END, CASE a WHEN 1 THEN 2 WHEN ? END FROM t">>, <<"secret c c  a">>},
        {<<"SELECT 1 WHERE c1 || c2 || c3 || c4 || c5 || c6 || c7 || c8 || c9 || c10 || c11 || c12 || c13 || c14 || c15 || c16 || c17 || c18 || c19 || c20 || c21 || c22 || c23 || c24 || c25 || c26 || c27 || c28 || c29 || c30 || c31 || c32 || c33 || c34 || c35 || c36 || c37 || c38 || c39 || c40 || c41 || c42 || c43 || c44 || c45 || c46 || c47 || c48 || c49 || c50 || c51 || c52 || c53 || c54 || c55 || c56 || c57 || c58 || c59 || c60 = ?">>, <<"c1+c2+c3+c4+c5+c6+c7+c8+c9+c10+c11+c12+c13+c14+c15+c16+c17+c18+c19+c20+c21+c22+c23+c24+c25+c26+c27+c28+c29+c30+c31+c32+c33+c34+c35+c36+c37+c38+c39+c40+c41+c42+c43+c44+c45+c46+c47+c48+c49+c50+?">>},
        {<<"INSERT INTO t (a, secret) SELECT ?, ? UNION SELECT ?, ? INTERSECT SELECT ?, ?">>, <<"a secret a secret a secret">>},
        {<<"INSERT INTO t (a, secret) (SELECT ?, ?) UNION ALL ((SELECT ?, ?)) ORDER BY 1 LIMIT ?">>, <<"a secret a secret ">>},
        {<<"INSERT INTO t (a, secret) SELECT u.*, ? FROM u">>, <<"?">>},
        {<<"INSERT INTO t (a, secret) SELECT 1, 2 * ? FROM u ON CONFLICT (a) DO UPDATE SET b = ?">>, <<"secret b">>},
        {<<"INSERT INTO t (a, secret) (VALUES (?, ?))">>, <<"a secret">>},
        {<<"INSERT INTO t (a, secret) WITH u AS (SELECT ? AS x, ? AS y WHERE n = ?), v AS (SELECT 1) SELECT x, ? FROM u">>, <<"?+x ?+y n secret">>},
        {<<"INSERT INTO t (a, secret) WITH u (x, secret) AS (VALUES (?, 1)) VALUES (?, ?)">>, <<"x+secret+? a secret">>},
        {<<"UPDATE t SET secret = v.x FROM (SELECT ? AS x FROM w WHERE n = ?) v WHERE t.id = ?">>, <<"?+x n id">>},
        {<<"SELECT COUNT(*) FROM (SELECT * FROM t WHERE a = ? AND secret = ?) AS s JOIN unnest(?) AS token ON b = ?">>, <<"a secret token+? b">>},
        {<<"WITH secrets AS (INSERT INTO t (a, secret) VALUES (?, ?) RETURNING id), d AS (UPDATE t SET a = ?, secret = ? WHERE b = ?) SELECT 1">>, <<"a secret a secret b">>},
        {<<"MERGE INTO t USING (SELECT 1 AS b, ?) AS s ON (t.a = s.a) WHEN MATCHED THEN UPDATE SET c = ?">>, <<"? c">>},
        {<<"SELECT * FROM t WHERE data->>'secret' = ? AND data->>'a' = ? AND b = 'secret'">>, <<"data+secret data">>},
        {<<"UPDATE t SET data = json_set(data, '$.secret', ?), b = ? WHERE kind = 'secret' AND c = ?">>, <<"data+$.secret b c">>},
        {<<"SELECT set_secret(?, ?), LOWER(?)">>, <<"set_secret set_secret ">>},
        {<<"SELECT 'secretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecret' || ?">>, <<"">>},
        {<<"WITH u AS (SELECT LOWER(secret) AS s, b AS c FROM t AS b) SELECT * FROM u WHERE s = ? AND C = ?">>, <<"s+secret C+b">>},
        {<<"SELECT x AS y, CAST(b AS y) FROM (SELECT secret AS X FROM t) AS u WHERE y = ? AND b = ?">>, <<"y+x+secret b">>},
        {<<"SELECT 1 FROM t WHERE (SELECT * FROM u) = ? AND a = ?">>, <<"? a">>},
        {<<"SELECT 1 FROM t WHERE ? IN (SELECT u.* FROM u) AND ? = (SELECT COUNT(*) FROM u)">>, <<"? ">>},
        {<<"SELECT 1 FROM t WHERE ? IN (SELECT a, * FROM u) OR ? IN (SELECT DISTINCT * FROM u) OR ? IN (TABLE u) OR 2 * ? = b">>, <<"a+? ? ?+TABLE+u b">>},
        {<<"INSERT INTO t (a, secret, b, c) VALUES (?3, ?1, ?, ?1)">>, <<"secret+c ? a b">>},
        {<<"SELECT 1 WHERE a = ?3">>, <<"? ? a">>},
        {<<"UPDATE t SET secret = u.s FROM unnest(?, ?) AS u (id, s) WHERE t.id = u.id AND b = ?">>, <<"id+s+? id+s+? b">>},
        {<<"SELECT * FROM login(?, LOWER(?)) WHERE a = ?">>, <<"? ? a">>},
        %% Named ones: the same value in two places belongs to both columns
        {<<"INSERT INTO t (a, secret) VALUES (1, :v) ON CONFLICT DO UPDATE SET n = :n::int">>, <<"secret n">>},
        {<<"SELECT * FROM t WHERE name = :v OR token = :v OR a = @other OR b = $third">>, <<"name+token a b">>},
        {<<"SELECT * FROM t WHERE token = ?2 AND name = ?1 AND c = ?">>, <<"name token c">>},
        %% Signs and words that mean nothing there
        {<<"SELECT a $ : @ b WHERE c = ?">>, <<"c">>}, {<<"SELECT VALUES WHERE c = ?">>, <<"c">>}, {<<"SELECT ?; INSERT INTO t (a, b">>, <<>>}
    ]].

%% Words and brackets where they can't be, texts that don't end, another number of values: nothing is said
unknown_test_() ->
    [{Sql, ?_assertEqual(unknown, lyn_sql_columns:of_placeholders(Sql, Values))} || {Sql, Values} <- [
        {<<"SELECT 1 WHERE a = ?">>, 3}, {<<"SELECT 1 WHERE a = ?">>, 0}, {<<")) ] END , ? (">>, 1},
        {<<"SELECT CASE a ? THEN 1 SELECT ? ; ELSE 3 END">>, 2}, {<<"CASE 0 ? ELSE UPDATE THEN USING (THEN">>, 1},
        {<<"SELECT CASE a WHEN 1 THEN ? SELECT ? END">>, 2}, {<<"SELECT CASE a WHEN ? THEN 1 FROM t">>, 1},
        {<<"CASE [ ? ] THEN INSERT INSERT t (a) THEN">>, 1}, {<<"SELECT 1 WHERE a = ?) OR b = ?">>, 2},
        {<<"SELECT 1 WHERE a = (? ; b = ?">>, 2}, {<<"INSERT INTO t (a, b) VALUES (?, ?">>, 2},
        {<<"INSERT INTO t (a, b) VALUES (? ; ?)">>, 2}, {<<"SELECT (CASE WHEN a = ?) FROM t">>, 1},
        {<<"SELECT 1 WHERE a = ?300000000">>, 1}, {<<"SELECT 1 WHERE a = ?300000000">>, any},
        {<<"SELECT 1 # it's\n WHERE a = ?">>, 1}, {<<"SELECT 1 WHERE $x$ = $y$ AND a = ?">>, 1},
        {<<"UPDATE t SET b = \"x, a = ?">>, 1}, {<<"UPDATE t SET `b = 1, a = ?">>, 1}, {<<"SELECT 'a''">>, 0}
    ]].

%% More columns than are kept: the rest are unknown
many_names_test() ->
    Listed = fun(End, F) -> lists:join(" || ", [F(I) || I <- lists:seq(1, End)]) end,
    #{1 := Names} = lyn_sql_columns:of_placeholders(iolist_to_binary(["SELECT 1 WHERE ", Listed(60, fun(I) -> ["c", integer_to_list(I)] end), " = ?"])),
    ?assertEqual({51, true, true, false}, {length(Names), lists:member(unknown, Names), lists:member(<<"c50">>, Names), lists:member(<<"c51">>, Names)}).

%% Long statements: an answer soon, since the request waits for it, or none
soon(Sql) -> soon(Sql, any).
soon(Sql, Values) ->
    {_, Before} = process_info(self(), reductions),
    {Micro, Found} = timer:tc(fun() -> lyn_sql_columns:of_placeholders(Sql, Values) end),
    {_, After} = process_info(self(), reductions),
    %% (the work it did, since the clock depends on what else the computer does; about 40 million are done in a second)
    ?assert(After - Before < 60000000, {binary:part(Sql, 0, min(40, byte_size(Sql))), Micro div 1000, After - Before}),
    Found.

long_test_() ->
    {timeout, 120, fun() ->
        Copies = fun(Part) -> binary:copy(Part, 190000 div byte_size(Part)) end,
        Listed = fun(By, End, F) -> iolist_to_binary(lists:join(By, [F(integer_to_binary(I)) || I <- lists:seq(1, End)])) end,
        Many = soon(<<"INSERT INTO t (a, secret) VALUES (?, ?)", (binary:copy(<<",(?,?)">>, 20000))/binary>>),
        ?assertEqual({40002, [<<"secret">>]}, {map_size(Many), maps:get(40002, Many)}),
        [?assertEqual(#{1 => [<<"secret">>]}, soon(<<"UPDATE t SET a = '", (binary:copy(<<"it''s ">>, 30000))/binary, "', secret = ?">>)) || _ <- [1]],
        ?assertEqual(unknown, soon(<<"INSERT INTO t (secret) VALUES ('", (binary:copy(<<"x">>, 5000000))/binary, "', ?)">>)),
        [?assertEqual(unknown, soon(<<Start/binary, (Copies(Part))/binary, " ?">>))
         || {Start, Part} <- [{<<"(">>, <<"(">>}, {<<"VALUES (">>, <<"(">>}, {<<"CASE ">>, <<"CASE ">>}, {<<"x">>, <<"[x">>}]],
        [soon(<<Start/binary, (Copies(Part))/binary>>)
         || {Part, Start} <- [{P, <<>>} || P <- [<<"? ">>, <<"? a ">>, <<":a">>, <<"INSERT(">>, <<"INSERT(a ">>, <<"REPLACE(a,">>, <<"INSERT INTO t OUTPUT a ">>,
                 <<"$a ">>, <<"$">>, <<"(?)">>, <<"a=?1 OR ">>, <<"VALUES (?),">>, <<"(VALUES (?)) AS s (a) ">>, <<"CASE a WHEN ? END ">>, <<"a ">>, <<"a.">>,
                 <<"''">>, <<"/*">>, <<"? = a OR ">>, <<"INSERT (">>, <<"a,">>, <<"INSERT ">>, <<"[">>, <<"\"">>]]
             ++ [{<<"UNION SELECT ?, ? ">>, <<"INSERT INTO t (a, b) SELECT 1, 2 ">>}, {<<"?,">>, binary:copy(<<"a = (">>, 490)}, {<<"b">>, binary:copy(<<"? ">>, 40000)}]],
        soon(<<(Listed("", 490, fun(I) -> ["a", I, " = ("] end))/binary, (Listed(",", 20000, fun(I) -> ["b", I, "=?"] end))/binary>>),
        soon(Listed(" ", 20000, fun(I) -> ["$a", I, "$"] end)),
        %% Fifty names that stand for fifty others each, in thousands of brackets
        Names = Listed(", ", 50, fun(K) -> [Listed("+", 50, fun(C) -> ["c", K, "x", C] end), " AS k", K] end),
        Found = soon(<<"SELECT ", Names/binary, " WHERE ", (Listed("+", 50, fun(K) -> ["k", K] end))/binary, " = ",
                       (Listed("+", 3000, fun(I) -> ["(b", I, " = ?)"] end))/binary>>, 3000),
        ?assertEqual({3000, true}, {map_size(Found), lists:member(unknown, maps:get(3000, Found))})
    end}.

%% The tables that a statement reads or changes
tables_test_() ->
    [{Sql, ?_assertEqual({Read, Write}, {lyn_sql_columns:tables(Sql, read), lyn_sql_columns:tables(Sql, write)})} || {Sql, Read, Write} <- [
        {<<"SELECT * FROM Users WHERE id = 1">>, [<<"users">>], []},
        {<<"select a from \"My Table\" as x, [b c] y, main.`d` left join e on 1 = 1">>, [<<"b c">>, <<"d">>, <<"e">>, <<"my table">>], []},
        {<<"SELECT * FROM (SELECT 1 FROM a) JOIN b">>, [<<"a">>, <<"b">>], []}, {<<"SELECT * FROM a, b, main.c">>, [<<"a">>, <<"b">>, <<"c">>], []},
        {<<"INSERT INTO notes (a) VALUES ('UPDATE users SET x FROM y')">>, [], [<<"notes">>]},
        {<<"INSERT INTO notes SELECT * FROM old">>, [<<"old">>], [<<"notes">>]},
        {<<"insert or replace into \"main\".\"Notes\" values (1) on conflict do update set a = 1">>, [], [<<"notes">>]},
        {<<"/* DELETE FROM x */ UPDATE OR IGNORE main.notes SET a = 1 -- INTO y">>, [], [<<"notes">>]},
        {<<"DELETE FROM a; DELETE FROM b">>, [<<"a">>, <<"b">>], [<<"a">>, <<"b">>]},
        {<<"CREATE TABLE IF NOT EXISTS t (a REFERENCES u ON UPDATE CASCADE ON DELETE CASCADE)">>, [], [<<"t">>]},
        {<<"DROP TABLE IF EXISTS t">>, [], [<<"t">>]}, {<<"ALTER TABLE t ADD COLUMN b">>, [], [<<"t">>]},
        {<<"WITH u AS (SELECT 1 FROM v) UPDATE t SET a = 1">>, [<<"v">>], [<<"t">>]},
        {<<"SELECT 'never ends FROM t">>, [], []}, {<<"FROM">>, [], []}, {<<"INSERT INTO">>, [], []}, {<<"UPDATE">>, [], []}, {<<>>, [], []},
        {<<"INSERT INTO files (data) VALUES ('", (binary:copy(<<"x">>, 300000))/binary, "')">>, [], [<<"files">>]}
    ]].

%% What the profiler makes of it: a statement it can't read hides every text, and keeps the start of a long one
long_statement_test() ->
    Hidden = lyn_redact:mask(),
    Long = <<"INSERT INTO t (note, token) VALUES (?, ?) /* ", (binary:copy(<<"x">>, 5000000))/binary, " */">>,
    ?assertEqual([Hidden, Hidden, 5, null], lyn_redact:bindings(Long, [<<"n">>, <<"t">>, 5, undefined], [])),
    ?assertEqual([<<"n">>, Hidden], lyn_redact:bindings(<<"INSERT INTO t (note, token) VALUES (?, ?)">>, [<<"n">>, <<"t">>], [])),
    ?assertEqual([Hidden, 5], lyn_redact:bindings(<<"INSERT INTO t VALUES (?, ?)">>, [<<"n">>, 5], [])),
    Kept = lyn_redact:statement(Long, []),
    ?assertEqual(<<(binary:part(Long, 0, 100000))/binary, "… (cut at 100,000 characters)"/utf8>>, Kept),
    %% Characters, not bytes; a statement of just as many is whole
    Wide = unicode:characters_to_binary(lists:duplicate(100000, 16#1F600)),
    ?assertEqual(Wide, lyn_redact:statement(Wide, [])),
    ?assertEqual(<<Wide/binary, "… (cut at 100,000 characters)"/utf8>>, lyn_redact:statement(<<Wide/binary, "x">>, [])),
    %% (what the masking makes shorter was cut all the same)
    Secret = binary:copy(<<"s3">>, 210000),
    ?assertEqual(<<Hidden/binary, "… (cut at 100,000 characters)"/utf8>>, lyn_redact:statement(Secret, [binary:part(Secret, 0, 404096)])).
