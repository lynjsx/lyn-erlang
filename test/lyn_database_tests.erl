-module(lyn_database_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% Tables, queries, models, jobs and tasks on a database in memory: what is asked is bound, never put in the SQL, and
%% names that aren't names are refused.

with_db(Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    {ok, _} = lyn_db:connect(<<":memory:">>),
    try Fun() after lyn_db:close(), lyn_state:clear_req() end.

column(Table, Name) ->
    [C] = [C || #{<<"name">> := N} = C <- lyn_db:query(<<"PRAGMA table_info(", Table/binary, ")">>), N =:= Name],
    {maps:get(<<"type">>, C), maps:get(<<"notnull">>, C), maps:get(<<"dflt_value">>, C)}.

schema_test() ->
    with_db(fun() ->
        ok = lyn_schema:create_table(people, fun(T) -> lyn_schema:id(T, person_id) end),
        ok = lyn_schema:create_table(<<"things">>, fun(T0) ->
            lists:foldl(fun(F, T) -> F(T) end, T0, [
                fun(T) -> lyn_schema:id(T) end,
                fun(T) -> lyn_schema:string(T, <<"name">>, #{unique => true}) end,
                fun(T) -> lyn_schema:text(T, "note", #{default => <<"it's">>}) end,
                fun(T) -> lyn_schema:text(T, body) end,
                fun(T) -> lyn_schema:bigint(T, <<"big">>) end,
                fun(T) -> lyn_schema:float_col(T, <<"price">>, #{default => 1.5}) end,
                fun(T) -> lyn_schema:float_col(T, <<"weight">>) end,
                fun(T) -> lyn_schema:boolean(T, <<"open">>, #{default => true}) end,
                fun(T) -> lyn_schema:boolean(T, <<"shut">>, #{default => false}) end,
                fun(T) -> lyn_schema:boolean(T, <<"seen">>) end,
                fun(T) -> lyn_schema:datetime(T, <<"at">>, #{nullable => true, default => undefined}) end,
                fun(T) -> lyn_schema:datetime(T, <<"day">>) end,
                fun(T) -> lyn_schema:json_col(T, <<"data">>) end,
                fun(T) -> lyn_schema:integer(T, <<"person">>) end,
                fun(T) -> lyn_schema:foreign_key(T, <<"person">>, people, person_id) end,
                fun(T) -> lyn_schema:index(T, body) end,
                fun(T) -> lyn_schema:index(T, [name, big]) end,
                fun(T) -> lyn_schema:unique_index(T, big) end,
                fun(T) -> lyn_schema:unique_index(T, [name, body]) end
            ])
        end),
        ?assertEqual([{<<"TEXT">>, 1, undefined}, {<<"TEXT">>, 1, <<"'it''s'">>}, {<<"INTEGER">>, 1, undefined}, {<<"REAL">>, 1, <<"1.5">>}, {<<"INTEGER">>, 1, <<"1">>}, {<<"INTEGER">>, 1, <<"0">>}, {<<"TEXT">>, 0, <<"NULL">>}],
                     [column(<<"things">>, C) || C <- [<<"name">>, <<"note">>, <<"big">>, <<"price">>, <<"open">>, <<"shut">>, <<"at">>]]),
        ?assertMatch([#{<<"table">> := <<"people">>, <<"from">> := <<"person">>, <<"on_delete">> := <<"CASCADE">>}], lyn_db:query(<<"PRAGMA foreign_key_list(things)">>)),
        Indexes = maps:from_list([{N, U} || #{<<"name">> := N, <<"unique">> := U} <- lyn_db:query(<<"PRAGMA index_list(things)">>)]),
        ?assertMatch(#{<<"idx_things_body">> := 0, <<"idx_things_name_big">> := 0, <<"idx_things_big">> := 1, <<"idx_things_name_body">> := 1}, Indexes),
        ok = lyn_schema:alter_table(<<"people">>, fun(T) -> lyn_schema:soft_deletes(lyn_schema:string(T, <<"name">>, #{default => <<"?">>})) end),
        ?assertEqual({<<"TEXT">>, 0, undefined}, column(<<"people">>, <<"deleted_at">>)),
        ok = lyn_schema:drop_table(<<"things">>),
        ok = lyn_schema:drop_table_if_exists("things"),
        ?assertError(_, lyn_schema:drop_table(<<"things">>)),
        ?assertEqual([<<"people">>], lyn_db:tables()),
        [?assertError({invalid_identifier, N}, lyn_schema:drop_table(N)) || N <- [<<"a; DROP TABLE people">>, <<"a b">>, <<>>, <<"a\n">>, <<"1a">>]],
        ?assertError({invalid_identifier, _}, lyn_schema:create_table(<<"t">>, fun(T) -> lyn_schema:string(T, <<"a TEXT); --">>) end))
    end).

query_test() ->
    with_db(fun() ->
        ok = lyn_db:exec_raw(<<"CREATE TABLE a (id INTEGER PRIMARY KEY, name TEXT UNIQUE, n INTEGER); CREATE TABLE b (id INTEGER PRIMARY KEY, a_id INTEGER, t TEXT);">>),
        A = lyn_query:from(a),
        [lyn_query:insert(A, #{<<"name">> => N, <<"n">> => V}) || {N, V} <- [{<<"x">>, 1}, {<<"y">>, 2}, {<<"z">>, undefined}, {<<"x' OR 1=1 --">>, 3}]],
        lyn_query:insert(lyn_query:from("b"), #{a_id => 1, t => <<"one">>}),
        Names = fun(Q) -> lyn_query:pluck(lyn_query:order_by(Q, id), name) end,
        ?assertEqual([<<"x">>], Names(lyn_query:where(A, name, <<"x">>))),
        ?assertEqual([<<"x' OR 1=1 --">>], Names(lyn_query:where(A, <<"name">>, <<"like">>, <<"%OR%">>))),
        ?assertEqual([<<"x">>, <<"y">>], Names(lyn_query:or_where(lyn_query:where(A, name, <<"x">>), n, '>=', 2)) -- [<<"x' OR 1=1 --">>]),
        ?assertEqual([<<"x">>, <<"z">>], Names(lyn_query:or_where(lyn_query:where(A, name, <<"x">>), name, <<"z">>))),
        ?assertEqual({[<<"x">>, <<"y">>], []}, {Names(lyn_query:where_in(A, n, [1, 2])), Names(lyn_query:where_in(A, n, []))}),
        ?assertEqual({[<<"z">>], 3}, {Names(lyn_query:where_null(A, n)), lyn_query:count(lyn_query:where_not_null(A, n))}),
        ?assertEqual([<<"y">>], Names(lyn_query:where_group(lyn_query:where(A, n, <<">">>, 0), fun(Q) -> lyn_query:or_where(lyn_query:where(Q, name, <<"y">>), name, <<"z">>) end))),
        ?assertMatch([#{<<"name">> := <<"x">>, <<"t">> := <<"one">>}], lyn_query:get(lyn_query:select(lyn_query:join(A, b, <<"a.id">>, <<"b.a_id">>), [<<"a.name">>, <<"b.t">>]))),
        ?assertEqual(4, length(lyn_query:get(lyn_query:left_join(A, b, <<"a.id">>, <<"b.a_id">>)))),
        ?assertMatch([#{<<"n">> := 3}], lyn_query:get(lyn_query:having(lyn_query:group_by(lyn_query:group_by(lyn_query:select(A, n), n), [name]), n, <<">">>, 2))),
        ?assertEqual([undefined, 1, 2, 3], [maps:get(<<"n">>, R) || R <- lyn_query:get(lyn_query:order_by(lyn_query:distinct(lyn_query:select(A, n)), n))]),
        ?assertEqual([3, 2], lyn_query:pluck(lyn_query:limit(lyn_query:order_by(A, n, desc), 2), <<"a.n">>)),
        ?assertEqual({6, 2.0, 1, 3}, {lyn_query:sum(A, n), lyn_query:avg(A, n), lyn_query:min(A, n), lyn_query:max(A, n)}),
        None = lyn_query:where(A, id, 99),
        ?assertEqual({0, 0.0, undefined, undefined, false, undefined}, {lyn_query:sum(None, n), lyn_query:avg(None, n), lyn_query:min(None, n), lyn_query:max(None, n), lyn_query:exists(None), lyn_query:first(None)}),
        lyn_query:upsert(A, #{name => <<"y">>, n => 20}, [name], [n]),
        ?assertEqual({4, [20]}, {lyn_query:count(A), lyn_query:pluck(lyn_query:where(A, name, <<"y">>), n)}),
        ?assertMatch(#{<<"total">> := 4, <<"page">> := 2, <<"per_page">> := 3, <<"last_page">> := 2, <<"data">> := [_]}, lyn_query:paginate(A, 2, 3)),
        ?assertMatch(#{<<"page">> := 1, <<"per_page">> := 200, <<"last_page">> := 1, <<"data">> := []}, lyn_query:paginate(None, -5, 100000)),
        lyn_query:delete(lyn_query:where(A, name, <<"z">>)),
        ?assertEqual(3, lyn_query:count(A)),
        %% Names and operators never come from outside unchecked
        [?assertError({invalid_sql_column, _}, lyn_query:where(A, C, 1)) || C <- [<<"id = 1 --">>, <<"a.b.c">>, <<"(SELECT 1)">>, <<"id\n">>, <<>>]],
        [?assertError({invalid_sql_identifier, _}, F()) || F <- [fun() -> lyn_query:from(<<"a, b">>) end, fun() -> lyn_query:insert(A, #{<<"n) --">> => 1}) end, fun() -> lyn_query:update(A, #{<<"n = 1, id">> => 1}) end]],
        [?assertError({invalid_sql_operator, _}, lyn_query:where(A, id, Op, 1)) || Op <- [<<"= 1 OR">>, <<"; --">>, <<>>]]
    end).

%% What an UPDATE or DELETE would leave out is refused: with a limit left out it would change every row that matches
left_out_test() ->
    with_db(fun() ->
        ok = lyn_db:exec_raw(<<"CREATE TABLE a (id INTEGER PRIMARY KEY, kind TEXT, n INTEGER)">>),
        [lyn_query:insert(lyn_query:from(a), #{kind => K, n => 1}) || K <- [<<"x">>, <<"x">>, <<"x">>, <<"y">>]],
        X = lyn_query:where(lyn_query:from(a), kind, <<"x">>),
        Parts = [{limit, fun(Q) -> lyn_query:limit(Q, 1) end}, {offset, fun(Q) -> lyn_query:offset(Q, 1) end},
                 {join, fun(Q) -> lyn_query:join(Q, a, <<"a.id">>, <<"a.id">>) end}, {join, fun(Q) -> lyn_query:left_join(Q, a, <<"a.id">>, <<"a.id">>) end},
                 {group_by, fun(Q) -> lyn_query:group_by(Q, kind) end}, {having, fun(Q) -> lyn_query:having(Q, n, '=', 1) end}],
        [begin
            ?assertError({query_part_left_out, Part, <<_/binary>>}, Write(Add(X))),
            ?assertEqual([1, 1, 1], lyn_query:pluck(X, n))
         end || {Part, Add} <- Parts, Write <- [fun(Q) -> lyn_query:update(Q, #{n => 9}) end, fun lyn_query:delete/1]],
        %% The way the error names, and an order alone
        Ids = lyn_query:pluck(lyn_query:limit(lyn_query:order_by(X, id), 1), id),
        ?assertMatch(#{changes := 1}, lyn_query:delete(lyn_query:where_in(lyn_query:from(a), id, Ids))),
        ?assertMatch(#{changes := 2}, lyn_query:update(lyn_query:order_by(X, id), #{n => 5})),
        ?assertMatch(#{changes := 2}, lyn_query:delete(X)),
        ?assertEqual(1, lyn_query:count(lyn_query:from(a)))
    end).

%% A row in the trash doesn't come back as another model's relation
trashed_relations_test() ->
    with_db(fun() ->
        ok = lyn_db:exec_raw(<<"CREATE TABLE p (id INTEGER PRIMARY KEY, c_id INTEGER); CREATE TABLE c (id INTEGER PRIMARY KEY, p_id INTEGER, deleted_at TEXT); CREATE TABLE cp (p_id INTEGER, c_id INTEGER);"
                               "INSERT INTO p VALUES (1, 1), (2, 2); INSERT INTO c VALUES (1, 1, '2026-01-01'), (2, 1, NULL); INSERT INTO cp VALUES (1, 1), (1, 2)">>),
        C = lyn_model:define(#{table => c, soft_deletes => true}),
        P = lyn_model:define(#{table => p, relations => #{all => {has_many, C, p_id}, one => {has_one, C, p_id}, own => {belongs_to, C, c_id}, tags => {belongs_to_many, C, cp, p_id, c_id}}}),
        [#{<<"all">> := All, <<"one">> := One, <<"own">> := Own, <<"tags">> := Tags}, #{<<"own">> := Own2}] = lyn_model:all(P, #{with => [all, one, own, tags]}),
        ?assertMatch({[#{<<"id">> := 2}], #{<<"id">> := 2}, undefined, [#{<<"id">> := 2}], #{<<"id">> := 2}}, {All, One, Own, Tags, Own2})
    end).

models_test() ->
    with_db(fun() ->
        ok = lyn_db:exec_raw(<<"CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, admin INTEGER DEFAULT 0, settings TEXT, code TEXT, password TEXT, created_at TEXT, updated_at TEXT);"
                               "CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id INTEGER, title TEXT); CREATE TABLE tags (id INTEGER PRIMARY KEY, name TEXT);"
                               "CREATE TABLE post_tags (post_id INTEGER, tag_id INTEGER);">>),
        Tags = lyn_model:define(#{table => tags, fillable => all}),
        Users0 = lyn_model:define(#{table => "users", fillable => [name, <<"settings">>, code], hidden => [password], timestamps => true, casts => #{admin => boolean, settings => json, code => integer}}),
        Posts = lyn_model:define(#{table => posts, fillable => [user_id, title], relations => #{user => {belongs_to, Users0, user_id}, tags => {belongs_to_many, Tags, post_tags, post_id, tag_id}}}),
        Users = Users0#{relations := #{posts => {has_many, Posts, user_id}, first => {has_one, Posts, user_id}}},
        %% Only the columns that the model names: nobody makes themselves an admin with a form
        Ann = lyn_model:create(Users, #{<<"name">> => <<"Ann">>, <<"admin">> => 1, <<"id">> => 77, <<"settings">> => <<"{\"a\":1}">>, <<"code">> => <<"12">>}),
        ?assertMatch(#{<<"id">> := 1, <<"admin">> := false, <<"settings">> := #{<<"a">> := 1}, <<"code">> := 12, <<"created_at">> := <<_:19/binary, "Z">>}, Ann),
        lyn_db:execute(<<"UPDATE users SET password = 'x', code = 'abc', settings = '{'">>, []),
        Read = lyn_model:find(Users, 1),
        ?assertMatch(#{<<"code">> := 0, <<"settings">> := undefined}, Read),
        ?assertEqual({false, false}, {maps:is_key(<<"password">>, lyn_model:to_public(Users, Read)), maps:is_key(<<"__original">>, lyn_model:to_public(Users, Read))}),
        %% Only what changed is written
        ?assertEqual(false, lyn_model:is_dirty(Users, Read)),
        Changed = Read#{<<"name">> => <<"Anna">>},
        ?assertEqual({true, #{<<"name">> => <<"Anna">>}}, {lyn_model:is_dirty(Users, Changed), lyn_model:changed_fields(Users, Changed)}),
        ?assertEqual(Read, lyn_model:save(Users, Read)),
        ?assertMatch(#{<<"name">> := <<"Anna">>, <<"password">> := <<"x">>}, lyn_model:save(Users, Changed)),
        #{<<"id">> := 2} = lyn_model:save(Users, #{<<"name">> => <<"Bob">>}),
        [lyn_model:create(Posts, #{user_id => U, title => T}) || {U, T} <- [{1, <<"p1">>}, {1, <<"p2">>}, {undefined, <<"p3">>}]],
        [lyn_model:create(Tags, #{name => T}) || T <- [<<"red">>, <<"blue">>]],
        lyn_db:exec_raw(<<"INSERT INTO post_tags VALUES (1, 1), (1, 2), (2, 2);">>),
        [#{<<"posts">> := P1, <<"first">> := F1}, #{<<"posts">> := [], <<"first">> := undefined}] = lyn_model:all(Users, #{order_by => {id, asc}, with => [posts, <<"first">>, nothing]}),
        ?assertMatch({[#{<<"title">> := <<"p1">>}, #{<<"title">> := <<"p2">>}], #{<<"title">> := <<"p1">>}}, {P1, F1}),
        [#{<<"user">> := #{<<"name">> := <<"Anna">>}, <<"tags">> := T1}, #{<<"tags">> := T2}, #{<<"user">> := undefined, <<"tags">> := []}] = lyn_model:with(Posts, lyn_model:all(Posts), [user, tags]),
        ?assertEqual({[<<"blue">>, <<"red">>], [<<"blue">>]}, {lists:sort([N || #{<<"name">> := N} <- T1]), [N || #{<<"name">> := N} <- T2]}),
        ?assertEqual([], lyn_model:with(Posts, [], user)),
        ?assertMatch([#{<<"title">> := <<"p2">>}], lyn_model:where(Posts, title, <<"p2">>)),
        lyn_model:delete(Posts, 1),
        lyn_model:force_delete(Posts, 2),
        ?assertMatch([#{<<"title">> := <<"p3">>}], lyn_model:all(Posts)),
        ?assertError({model_needs_fillable, <<"posts">>}, lyn_model:create(lyn_model:define(#{table => posts}), #{title => <<"x">>}))
    end).

%% A task that fails or is still running doesn't keep the others from running
tasks_test() ->
    with_db(fun() ->
        Saved = lyn_schedule:tasks(),
        lyn_schedule:clear(),
        Me = self(),
        Ref = make_ref(),
        try
            ok = lyn_schedule:register(fails, "* * * * *", fun() -> error(oops) end),
            ok = lyn_schedule:register("fails too", <<"@every_minute">>, fun() -> throw(oops) end, #{without_overlapping => false}),
            ok = lyn_schedule:register(<<"works">>, <<"* * * * *">>, fun() -> Me ! {Ref, ran} end, #{without_overlapping => false}),
            ok = lyn_schedule:register(<<"later">>, <<"0 0 1 1 *">>, fun() -> Me ! {Ref, never} end),
            Now = {{2026, 12, 23}, {10, 30, 0}},
            ?assertEqual([{ok, <<"works">>}, {error, <<"fails">>, {error, oops}}, {error, <<"fails too">>, {throw, oops}}], lists:sort(lyn_schedule:run_due(Now))),
            ?assertEqual({ran, none}, {receive {Ref, X} -> X after 0 -> none end, receive {Ref, Y} -> Y after 0 -> none end}),
            %% Running in another process
            lyn_db:execute(<<"INSERT INTO lyn_schedule_locks (name, expires_at) VALUES ('fails', ?)">>, [erlang:system_time(second) + 60]),
            ?assertEqual([<<"fails too">>, <<"works">>], lists:sort([element(2, R) || R <- lyn_schedule:run_due(Now)])),
            %% ...which stopped without a word: its lock runs out
            lyn_db:execute(<<"UPDATE lyn_schedule_locks SET expires_at = 1">>, []),
            ?assertEqual(3, length(lyn_schedule:run_due(Now))),
            ?assertEqual([], lyn_db:query(<<"SELECT * FROM lyn_schedule_locks">>))
        after
            lyn_schedule:clear(),
            [lyn_state:put_global(schedule_tasks, N, T) || #{name := N} = T <- Saved]
        end
    end).

cron_test() ->
    At = {{2026, 12, 20}, {0, 0, 0}},  %% a Sunday
    Matches = fun(E) -> lyn_schedule:matches_cron(E, At) end,
    ?assertEqual([], [E || E <- ["@weekly", <<"@daily">>, <<"@hourly">>, <<"@every_minute">>, <<"0 0 20 12 0">>, <<" 0  0 * * * ">>, <<"0-5 */6 1,20 10-12 *">>, <<"0/15 0 * * *">>], not Matches(E)]),
    ?assertEqual([], [E || E <- [<<"@monthly">>, <<"@yearly">>, <<"@annually">>, <<"1 0 * * *">>, <<"* * * * 1-5">>, <<"5-10 * * * *">>, <<"* *">>, <<>>, <<"a * * * *">>, <<"a/5 * * * *">>, <<"1-b * * * *">>], Matches(E)]).

jobs_test() ->
    with_db(fun() ->
        Me = self(),
        ok = lyn_queue:register_handler(db_ok, fun(P) -> Me ! {did, P}, done end),
        ok = lyn_queue:register_handler(db_bad, fun(_, _) -> error(<<"no">>) end),
        ok = lyn_queue:register_handler(db_slow, fun(_, Id) -> lyn_queue:progress(Id, 150, "nearly é") end),
        try
            ?assertEqual({empty, undefined, []}, {lyn_queue:run_next(), lyn_queue:status(1), lyn_queue:list()}),
            One = lyn_queue:enqueue(db_ok, #{<<"a">> => <<"é"/utf8>>}),
            ?assertEqual({ok, One, done}, lyn_queue:run_next()),
            ?assertEqual(#{<<"a">> => <<"é"/utf8>>}, receive {did, P} -> P after 0 -> none end),
            ?assertMatch(#{<<"status">> := <<"completed">>, <<"progress">> := 100}, lyn_queue:status(One)),
            %% Tried again later, then given up; the app sees why, not where
            Two = lyn_queue:enqueue(db_bad, #{}, #{max_attempts => 2, queue => other}),
            ?assertMatch({retrying, Two, _}, lyn_queue:run_next(other)),
            ?assertEqual(empty, lyn_queue:run_next(<<"other">>)),
            lyn_db:execute(<<"UPDATE lyn_jobs SET available_at = 0 WHERE id = ?">>, [Two]),
            ?assertMatch({failed, Two, _}, lyn_queue:run_next("other")),
            ?assertMatch(#{<<"status">> := <<"failed">>, <<"attempts">> := 2}, lyn_queue:status(Two)),
            ?assertNot(maps:is_key(<<"last_trace">>, lyn_queue:status(Two))),
            %% The same job isn't added twice while it waits
            U = lyn_queue:enqueue_unique(db_ok, <<"key">>, #{}),
            ?assertEqual(U, lyn_queue:enqueue_unique(db_ok, "key", #{<<"other">> => 1})),
            %% A worker that died: the job runs again, and one that kills every worker is given up
            lyn_db:execute(<<"UPDATE lyn_jobs SET status = 'running', attempts = 3, leased_until = 1 WHERE id = ?">>, [U]),
            ?assertMatch({failed, U, <<"The worker stopped while running this job">>}, lyn_queue:run_next()),
            ?assertNotEqual(U, lyn_queue:enqueue_unique(db_ok, <<"key">>, #{})),
            Slow = lyn_queue:enqueue(db_slow, null),
            Unknown = lyn_queue:enqueue(db_unknown, #{}, #{max_attempts => 1}),
            Later = lyn_queue:enqueue(db_ok, #{}, #{delay => 100}),
            ?assertEqual(3, lyn_queue:drain()),
            ?assertMatch([#{<<"status">> := <<"completed">>, <<"progress_msg">> := <<"nearly é"/utf8>>}, #{<<"status">> := <<"failed">>, <<"last_error">> := <<"The job failed">>}, #{<<"status">> := <<"pending">>}],
                         [lyn_queue:status(J) || J <- [Slow, Unknown, Later]]),
            %% From outside a job: any job's progress, never below 0
            ok = lyn_queue:progress(Later, -5, <<"x">>),
            ?assertMatch(#{<<"progress">> := 0, <<"status">> := <<"pending">>}, lyn_queue:status(Later)),
            ?assertEqual([Later], [I || #{<<"id">> := I} <- lyn_queue:list(1)]),
            ?assertMatch([#{<<"error_message">> := <<"No handler registered for job db_unknown">>} | _], lyn_queue:failed(10)),
            %% Why a job failed, for Studio: also what another program wrote there, or nothing
            lyn_db:execute(<<"UPDATE lyn_jobs SET last_error = NULL WHERE id = ?">>, [Two]),
            lyn_db:execute(<<"UPDATE lyn_jobs SET last_error = 'out of paper' WHERE id = ?">>, [Unknown]),
            Why = maps:from_list([{I, {C, M}} || #{<<"id">> := I, <<"exception_class">> := C, <<"error_message">> := M} <- lyn_queue:failed(10)]),
            ?assertEqual([{<<"error">>, <<>>}, {<<"error">>, <<"out of paper">>}, {<<"error">>, <<"The worker stopped while running this job">>}], [maps:get(I, Why) || I <- [Two, Unknown, U]])
        after [lyn_state:delete_global(queue_handlers, N) || N <- [<<"db_ok">>, <<"db_bad">>, <<"db_slow">>]] end
    end).

%% A table from an older version, met by many processes at the same moment: each gets its three new columns or finds them
old_table_at_once_test() ->
    with_db(fun() ->
        [begin
             ok = lyn_db:exec_raw(<<"DROP TABLE IF EXISTS lyn_jobs; CREATE TABLE lyn_jobs (id INTEGER PRIMARY KEY, queue TEXT, job TEXT, payload TEXT, unique_key TEXT, status TEXT, attempts INTEGER, "
                                    "max_attempts INTEGER, progress INTEGER, progress_msg TEXT, available_at INTEGER, leased_until INTEGER, last_error TEXT, created_at TEXT)">>),
             Refs = [element(2, spawn_monitor(fun() -> lyn_queue:ensure_table() end)) || _ <- lists:seq(1, 16)],
             ?assertEqual([normal], lists:usort([receive {'DOWN', R, _, _, Why} -> Why end || R <- Refs])),
             ?assertMatch({_, _, _}, column(<<"lyn_jobs">>, <<"last_trace">>)),
             ?assertMatch({_, _, _}, column(<<"lyn_jobs">>, <<"public_error">>))
         end || _ <- lists:seq(1, 10)]
    end).

%% Who an account is: from the users table, or from where the app says
accounts_test() ->
    with_db(fun() ->
        ?assertEqual({[], undefined}, {lyn_auth:accounts(10), lyn_auth:find_account(null, <<"a@x.y">>)}),
        ok = lyn_db:exec_raw(<<"CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, password_hash TEXT, api_token TEXT); INSERT INTO users VALUES (7, 'Al@X.y', 'h', 't')">>),
        Al = #{<<"id">> => 7, <<"email">> => <<"Al@X.y">>},
        ?assertEqual({[Al], Al, Al, Al}, {lyn_auth:accounts(10), lyn_auth:find_account(null, <<"al@x.Y">>), lyn_auth:find_account(7, null), lyn_auth:find_account(<<"7">>, null)}),
        ?assertEqual([undefined, undefined, undefined], [lyn_auth:find_account(I, null) || I <- [8, <<"7x">>, <<"7 OR 1=1">>]]),
        lyn_auth:set_accounts_resolver(fun(_) -> [#{<<"id">> => <<"u-1">>, <<"email">> => <<"Žofie@x.y"/utf8>>, <<"secret">> => <<"s">>}, #{<<"id">> => 2, <<"email">> => null}, #{<<"name">> => <<"No id">>}, not_an_account] end),
        try
            Zofie = #{<<"id">> => <<"u-1">>, <<"email">> => <<"Žofie@x.y"/utf8>>},
            ?assertEqual([Zofie, #{<<"id">> => 2, <<"email">> => null}], lyn_auth:accounts(10)),
            ?assertEqual([Zofie, Zofie, #{<<"id">> => 2, <<"email">> => null}, undefined], [lyn_auth:find_account(I, E) || {I, E} <- [{null, <<"žofie@X.Y"/utf8>>}, {<<"u-1">>, null}, {<<"2">>, null}, {null, <<"al@x.y">>}]])
        after lyn_auth:set_accounts_resolver(undefined) end,
        %% A table with another name for the key: the accounts have an `id` all the same
        ok = lyn_db:exec_raw(<<"DROP TABLE users; CREATE TABLE users (\"user \"\"no\"\"\" INTEGER PRIMARY KEY, email TEXT); INSERT INTO users VALUES (3, 'c@x.y'), (2, 'b@x.y')">>),
        ?assertEqual([{2, 2}, {3, 3}], [{I, N} || #{<<"id">> := I, <<"user \"no\"">> := N} <- lyn_auth:accounts(10)]),
        ?assertMatch({#{<<"id">> := 3}, #{<<"id">> := 2}, undefined}, {lyn_auth:find_account(<<"3">>, null), lyn_auth:find_account(null, <<"B@x.y">>), lyn_auth:find_account(4, null)}),
        ?assertEqual([#{<<"id">> => 1}, #{<<"id">> => 2}, #{<<"id">> => 3, <<"sub">> => 3}, #{}],
                     [lyn_auth:with_id(U) || U <- [#{<<"id">> => 1}, #{id => 2}, #{<<"sub">> => 3}, #{}]]),
        %% No key and no `id`: found by the email address, and nobody by an id
        ok = lyn_db:exec_raw(<<"DROP TABLE users; CREATE TABLE users (email TEXT); INSERT INTO users VALUES ('d@x.y')">>),
        ?assertEqual({[], #{<<"email">> => <<"d@x.y">>}, undefined}, {lyn_auth:accounts(10), lyn_auth:find_account(null, <<"D@x.y">>), lyn_auth:find_account(<<"1">>, null)}),
        %% A table that can't be read: nobody
        ok = lyn_db:exec_raw(<<"DROP TABLE users; CREATE TABLE users (x TEXT)">>),
        ?assertEqual({[], undefined}, {lyn_auth:accounts(10), lyn_auth:find_account(null, <<"a@x.y">>)})
    end).

%% A job that another worker took over while this one still ran: what this one says doesn't count
taken_over_test() ->
    with_db(fun() ->
        Steal = fun(Id) -> lyn_db:execute(<<"UPDATE lyn_jobs SET attempts = attempts + 1 WHERE id = ?">>, [Id]) end,
        Handlers = [{t_done, fun(_, Id) -> Steal(Id) end}, {t_progress, fun(_, Id) -> Steal(Id), lyn_queue:progress(Id, 5, <<>>) end}, {t_fails, fun(_, Id) -> Steal(Id), error(x) end}],
        [ok = lyn_queue:register_handler(N, F) || {N, F} <- Handlers],
        try
            [begin
                 Id = lyn_queue:enqueue(N, #{}, #{max_attempts => Max}),
                 ?assertEqual({N, Max, {taken_over, Id}}, {N, Max, lyn_queue:run_next()}),
                 ?assertMatch(#{<<"status">> := <<"running">>, <<"last_error">> := undefined}, lyn_queue:status(Id))
             end || {N, _} <- Handlers, Max <- [1, 3]]
        after [lyn_state:delete_global(queue_handlers, atom_to_binary(N)) || {N, _} <- Handlers] end
    end).
