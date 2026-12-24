-module(lyn_db_and_services_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

sqlite_query_builder_transactions_and_hooks_test() ->
    application:ensure_all_started(lyn),
    {ok, _} = lyn_db:connect(<<":memory:">>),
    ok = lyn_schema:create_table(<<"items">>, fun(T0) ->
        T1 = lyn_schema:id(T0),
        T2 = lyn_schema:string(T1, <<"name">>),
        T3 = lyn_schema:integer(T2, <<"price">>, #{default => 0}),
        lyn_schema:timestamps(T3)
    end),
    Id1 = lyn_query:insert_get_id(lyn_query:from(<<"items">>), #{<<"name">> => <<"Tea">>, <<"price">> => 450}),
    _Id2 = lyn_query:insert_get_id(lyn_query:from(<<"items">>), #{<<"name">> => <<"Mug">>, <<"price">> => 1200}),
    ?assertEqual(2, lyn_query:count(lyn_query:from(<<"items">>))),
    ?assertEqual(1650, lyn_query:sum(lyn_query:from(<<"items">>), <<"price">>)),
    ?assertEqual([<<"Mug">>, <<"Tea">>], lyn_query:pluck(lyn_query:order_by(lyn_query:from(<<"items">>), <<"name">>, <<"ASC">>), <<"name">>)),
    %% Nested transaction SAVEPOINT rollback + after_commit hook
    Self = self(),
    lyn_db:transaction(fun() ->
        lyn_query:update(lyn_query:where(lyn_query:from(<<"items">>), <<"id">>, Id1), #{<<"price">> => 500}),
        lyn_db:after_commit(fun() -> Self ! committed_ok end),
        try
            lyn_db:transaction(fun() ->
                lyn_query:insert(lyn_query:from(<<"items">>), #{<<"name">> => <<"RolledBack">>, <<"price">> => 1}),
                error(boom)
            end)
        catch
            error:boom -> ok
        end
    end),
    receive committed_ok -> ok after 1000 -> ?assert(false) end,
    ?assertEqual(2, lyn_query:count(lyn_query:from(<<"items">>))),
    ?assertEqual(500, maps:get(<<"price">>, lyn_query:find(lyn_query:from(<<"items">>), Id1))).

%% A query that takes too long is stopped where it runs. Its answer never goes to the next one, which may be another
%% visitor's.
a_query_that_takes_too_long_test() ->
    Endless = <<"WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT COUNT(*) AS c FROM n">>,
    {ok, Pid} = lyn_sqlite_port:start_link(#{path => <<":memory:">>, query_ms => 100}),
    Rows = fun(Sql) -> {ok, #{rows := R}} = lyn_sqlite_port:query(Pid, Sql), R end,
    [] = Rows(<<"CREATE TABLE t (v)">>),
    ?assertMatch({error, {9, <<"Stopped: the query took too long">>}}, lyn_sqlite_port:query(Pid, Endless)),
    ?assertEqual([#{<<"mine">> => 1}], Rows(<<"SELECT 1 AS mine">>)),
    ?assertEqual([#{<<"mine">> => 2}], Rows(<<"SELECT 2 AS mine">>)),
    %% An error of another kind keeps its own words
    [] = Rows(<<"CREATE TABLE once (id INTEGER PRIMARY KEY)">>),
    [] = Rows(<<"INSERT INTO once VALUES (1)">>),
    ?assertMatch({error, {_, <<"UNIQUE constraint failed: once.id">>}}, lyn_sqlite_port:query(Pid, <<"INSERT INTO once VALUES (1)">>)),
    %% A write that is stopped leaves nothing behind, and its transaction ends
    {ok, _} = lyn_sqlite_port:begin_tx(Pid, <<"BEGIN IMMEDIATE">>),
    ?assertMatch({error, {9, _}}, lyn_sqlite_port:query(Pid, <<"INSERT INTO t WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT i FROM n">>)),
    _ = lyn_sqlite_port:finish_tx(Pid, <<"ROLLBACK">>),
    ?assertEqual([#{<<"n">> => 0}], Rows(<<"SELECT COUNT(*) AS n FROM t">>)),
    %% A caller that is gone before its query ends
    Gone = spawn(fun() -> lyn_sqlite_port:query(Pid, Endless) end),
    timer:sleep(30),
    exit(Gone, kill),
    ?assertEqual([#{<<"mine">> => 3}], Rows(<<"SELECT 3 AS mine">>)),
    ok = lyn_sqlite_port:close(Pid).

one_statement_with_its_own_values_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    {ok, _} = lyn_db:connect(<<":memory:">>),
    ok = lyn_db:exec_raw(<<"CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER); INSERT INTO t (n) VALUES (1), (2), (3);">>),
    Count = fun() -> maps:get(<<"c">>, lyn_db:query_one(<<"SELECT COUNT(*) AS c FROM t">>)) end,
    Refused = fun(Sql, Values) ->
        try lyn_db:execute(Sql, Values) of R -> error({accepted, Sql, R})
        catch error:{sql_error, _, Msg, _} -> Msg end
    end,
    %% A second statement isn't dropped in silence: it is refused, and the first one doesn't run either
    [?assertMatch(<<"One statement at a time", _/binary>>, Refused(Sql, [])) || Sql <- [
        <<"DELETE FROM t; DELETE FROM t">>, <<"DELETE FROM t WHERE id = 1; nonsense">>,
        <<"DELETE FROM t;;; /* x */ SELECT 1">>, <<"DELETE FROM t; -- x\nSELECT 1">>]],
    ?assertEqual(3, Count()),
    %% Blanks, comments and semicolons after it are no statement
    [?assertEqual([#{<<"a">> => 1}], lyn_db:query(Sql)) || Sql <- [
        <<"SELECT 1 AS a;">>, <<"SELECT 1 AS a ; \n ; ">>, <<"SELECT 1 AS a; -- the end">>, <<"SELECT 1 AS a /* x */;/* y */">>, <<"-- first\nSELECT 1 AS a">>]],
    [?assertMatch(<<"There is no SQL", _/binary>>, Refused(Sql, [])) || Sql <- [<<>>, <<" ">>, <<"-- only a comment">>]],
    %% As many values as the statement has places for them
    ?assertMatch(<<"The statement has 1 parameter(s), but 0", _/binary>>, Refused(<<"DELETE FROM t WHERE id = ?">>, [])),
    ?assertMatch(<<"The statement has 1 parameter(s), but 2", _/binary>>, Refused(<<"DELETE FROM t WHERE id = ?">>, [1, 2])),
    ?assertMatch(<<"The statement has 0 parameter(s), but 1", _/binary>>, Refused(<<"DELETE FROM t">>, [1])),
    ?assertEqual(3, Count()),
    %% The counts are this statement's, not those of the last write
    ?assertEqual(#{changes => 3, last_insert_rowid => 3}, lyn_db:execute(<<"UPDATE t SET n = n + 1">>)),
    None = #{changes => 0, last_insert_rowid => 0},
    [?assertEqual({Sql, None}, {Sql, lyn_db:execute(Sql)}) || Sql <- [
        <<"SELECT * FROM t">>, <<"CREATE TABLE u (id INTEGER)">>, <<"DELETE FROM t WHERE id = 99">>, <<"INSERT OR IGNORE INTO t (id) VALUES (1)">>]],
    ?assertEqual(#{changes => 1, last_insert_rowid => 4}, lyn_db:execute(<<"INSERT INTO t (n) VALUES (?)">>, [7])).

migrations_and_models_eager_loading_test() ->
    application:ensure_all_started(lyn),
    {ok, _} = lyn_db:connect(<<":memory:">>),
    Migs = [
        #{
            name => <<"001_authors">>,
            up => fun() ->
                lyn_schema:create_table(<<"authors">>, fun(T) ->
                    lyn_schema:soft_deletes(lyn_schema:string(lyn_schema:id(T), <<"name">>))
                end)
            end,
            down => fun() -> lyn_schema:drop_table_if_exists(<<"authors">>) end
        },
        #{
            name => <<"002_books">>,
            up => fun() ->
                lyn_schema:create_table(<<"books">>, fun(T) ->
                    lyn_schema:string(lyn_schema:integer(lyn_schema:id(T), <<"author_id">>), <<"title">>)
                end)
            end,
            down => fun() -> lyn_schema:drop_table_if_exists(<<"books">>) end
        }
    ],
    #{applied := Applied} = lyn_migrator:migrate(Migs),
    ?assertEqual([<<"001_authors">>, <<"002_books">>], Applied),
    BookModel = lyn_model:define(#{table => <<"books">>, fillable => [<<"author_id">>, <<"title">>]}),
    AuthorModel = lyn_model:define(#{
        table => <<"authors">>,
        fillable => [<<"name">>],
        soft_deletes => true,
        relations => #{<<"books">> => {has_many, BookModel, <<"author_id">>}}
    }),
    Joe = lyn_model:create(AuthorModel, #{<<"name">> => <<"Joe Armstrong">>}),
    JoeId = maps:get(<<"id">>, Joe),
    _ = lyn_model:create(BookModel, #{<<"author_id">> => JoeId, <<"title">> => <<"Programming Erlang">>}),
    _ = lyn_model:create(BookModel, #{<<"author_id">> => JoeId, <<"title">> => <<"Making Reliable Systems">>}),
    Loaded = lyn_model:find(AuthorModel, JoeId, #{with => [<<"books">>]}),
    ?assertEqual(2, length(maps:get(<<"books">>, Loaded))),
    %% Soft delete & restore
    _ = lyn_model:delete(AuthorModel, JoeId),
    ?assertEqual(undefined, lyn_model:find(AuthorModel, JoeId)),
    Restored = lyn_model:restore(AuthorModel, JoeId),
    ?assertEqual(<<"Joe Armstrong">>, maps:get(<<"name">>, Restored)),
    %% Rollback
    #{rolled_back := RB} = lyn_migrator:rollback(Migs, 1),
    ?assertEqual([<<"002_books">>, <<"001_authors">>], RB).

cache_ets_and_file_test() ->
    application:ensure_all_started(lyn),
    lyn_cache:use_driver(ets),
    lyn_cache:flush(),
    ?assertEqual(42, lyn_cache:remember(<<"k1">>, 60, fun() -> 42 end)),
    ?assertEqual(42, lyn_cache:remember(<<"k1">>, 60, fun() -> 99 end)),
    lyn_cache:forget(<<"k1">>),
    ?assertEqual(undefined, lyn_cache:get(<<"k1">>)),
    %% File driver
    TmpDir = lyn_test:tmp_dir("cache"),
    lyn_cache:use_driver({file, TmpDir}),
    ok = lyn_cache:put(<<"persisted">>, #{<<"ok">> => true}, 60),
    ?assertEqual(#{<<"ok">> => true}, lyn_cache:get(<<"persisted">>)),
    lyn_cache:use_driver(ets),
    _ = file:del_dir_r(TmpDir).

queue_schedule_mail_storage_and_service_test() ->
    application:ensure_all_started(lyn),
    {ok, _} = lyn_db:connect(<<":memory:">>),
    %% Queue + unique + live progress
    Self = self(),
    lyn_queue:register_handler(<<"send_report">>, fun(Pay, JobId) ->
        lyn_queue:progress(JobId, 50, <<"Halfway">>),
        Self ! {ran_job, maps:get(<<"id">>, Pay)}
    end),
    J1 = lyn_queue:enqueue_unique(<<"send_report">>, <<"rpt:1">>, #{<<"id">> => 1}),
    J2 = lyn_queue:enqueue_unique(<<"send_report">>, <<"rpt:1">>, #{<<"id">> => 1}),
    ?assertEqual(J1, J2),
    ?assertEqual(1, lyn_queue:drain()),
    receive {ran_job, 1} -> ok after 1000 -> ?assert(false) end,
    ?assertEqual(<<"completed">>, maps:get(<<"status">>, lyn_queue:status(J1))),
    %% Cron scheduler
    ?assertEqual(true, lyn_schedule:matches_cron(<<"*/5 12 * * *">>, {{2026, 12, 18}, {12, 15, 0}})),
    ?assertEqual(false, lyn_schedule:matches_cron(<<"*/5 12 * * *">>, {{2026, 12, 18}, {12, 14, 0}})),
    lyn_schedule:clear(),
    lyn_schedule:register(<<"tick">>, <<"* * * * *">>, fun() -> Self ! cron_ran end),
    [{ok, <<"tick">>}] = lyn_schedule:run_due(),
    receive cron_ran -> ok after 1000 -> ?assert(false) end,
    %% Mail fake
    lyn_mail:fake(),
    {ok, fake} = lyn_mail:send(#{to => <<"joe@erlang.org">>, subject => <<"Hi">>, text => <<"Hello">>}),
    ok = lyn_mail:assert_sent(<<"joe@erlang.org">>),
    lyn_mail:unfake(),
    %% Storage + signed URL + SigV4
    TmpStore = lyn_test:tmp_dir("store"),
    SCfg = #lyn_config{root = list_to_binary(TmpStore), storage_dir = <<"files">>, secret = <<"0123456789abcdef0123456789abcdef">>},
    {ok, <<"docs/hello.txt">>} = lyn_storage:put(<<"docs/hello.txt">>, <<"hello erlang">>, SCfg),
    {ok, <<"hello erlang">>} = lyn_storage:get(<<"docs/hello.txt">>, SCfg),
    Url = lyn_storage:signed_url(<<"docs/hello.txt">>, 60, SCfg),
    ?assertNotEqual(nomatch, binary:match(Url, <<"/_lyn/files/docs/hello.txt?expires=">>)),
    SigV4 = lyn_storage:s3_sigv4_headers(<<"PUT">>, <<"s3.amazonaws.com">>, <<"/b/k">>, <<"abc">>, <<"us-east-1">>, {<<"AK">>, <<"SK">>}),
    ?assertNotEqual(nomatch, binary:match(maps:get(<<"authorization">>, SigV4), <<"AWS4-HMAC-SHA256">>)),
    _ = file:del_dir_r(TmpStore),
    %% Validation
    {error, VErrs} = lyn_validation:validate(#{<<"email">> => <<"bad">>}, #{<<"email">> => <<"required|email">>, <<"name">> => <<"required|min:3">>}),
    ?assert(maps:is_key(<<"email">>, VErrs)),
    ?assert(maps:is_key(<<"name">>, VErrs)),
    %% Microservice HMAC signature verification
    SvcBody = <<"{\"fn\":\"billing:charge\",\"args\":[10]}">>,
    SvcSecret = <<"svc-secret-key-of-32-characters-or-more">>,
    SvcCfg = #lyn_config{service_secret = SvcSecret},
    Signed = lyn_service:sign(<<"billing">>, <<"/_lyn/rpc">>, #{<<"id">> => 7}, SvcBody, lyn_config:service_key(SvcCfg)),
    SvcReq = lyn_request:new(#{method => <<"POST">>, path => <<"/_lyn/rpc">>, body => SvcBody, headers => Signed}),
    {ok, Verified} = lyn_service:verify_request(SvcReq, SvcCfg),
    ?assertEqual(#{<<"id">> => 7}, Verified#lyn_req.user).

%% A worker that was silent too long finds its job with another one: what it says no longer counts.
a_job_belongs_to_one_worker_test() ->
    application:ensure_all_started(lyn),
    {ok, _} = lyn_db:connect(<<":memory:">>),
    Expire = fun(Id) -> lyn_db:execute(<<"UPDATE lyn_jobs SET leased_until = 1 WHERE id = ?">>, [Id]) end,
    Field = fun(Id, Name) -> maps:get(Name, lyn_queue:status(Id)) end,
    erlang:put(runs, 0),
    lyn_queue:register_handler(<<"slow">>, fun(_, Id) ->
        erlang:put(runs, erlang:get(runs) + 1),
        case erlang:get(runs) of
            1 ->
                Expire(Id),
                %% the second worker, while the first is still at it
                {ok, Id, second} = lyn_queue:run_next(),
                first;
            2 ->
                second
        end
    end),
    Slow = lyn_queue:enqueue(<<"slow">>, #{}),
    ?assertEqual({taken_over, Slow}, lyn_queue:run_next()),
    ?assertEqual(<<"completed">>, Field(Slow, <<"status">>)),
    ?assertEqual(2, Field(Slow, <<"attempts">>)),

    %% saying something keeps the job
    lyn_queue:register_handler(<<"talks">>, fun(_, Id) ->
        Expire(Id),
        lyn_queue:progress(Id, 10, <<"Still here">>),
        empty = lyn_queue:run_next()
    end),
    Talks = lyn_queue:enqueue(<<"talks">>, #{}),
    ?assertMatch({ok, Talks, _}, lyn_queue:run_next()),

    %% a job whose workers die each time ends as failed
    Deadly = lyn_queue:enqueue(<<"talks">>, #{}),
    lyn_db:execute(<<"UPDATE lyn_jobs SET status = 'running', attempts = 3, leased_until = 1 WHERE id = ?">>, [Deadly]),
    ?assertMatch({failed, Deadly, _}, lyn_queue:run_next()),
    ?assertEqual(empty, lyn_queue:run_next()),
    ?assertEqual(<<"failed">>, Field(Deadly, <<"status">>)).

%% The jobs table of an app from before 0.3 has neither updated_at nor last_trace: its jobs are shown, retried and run
jobs_table_of_an_older_version_test() ->
    application:ensure_all_started(lyn),
    {ok, _} = lyn_db:connect(<<":memory:">>),
    ok = lyn_db:exec_raw(<<"CREATE TABLE lyn_jobs (id INTEGER PRIMARY KEY AUTOINCREMENT, queue TEXT NOT NULL DEFAULT 'default', job TEXT NOT NULL, "
        "payload TEXT NOT NULL, unique_key TEXT, status TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0, "
        "max_attempts INTEGER NOT NULL DEFAULT 3, progress INTEGER NOT NULL DEFAULT 0, progress_msg TEXT NOT NULL DEFAULT '', "
        "available_at INTEGER NOT NULL, leased_until INTEGER NOT NULL DEFAULT 0, last_error TEXT, created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP)">>),
    _ = lyn_db:execute(<<"INSERT INTO lyn_jobs (job, payload, status, attempts, available_at, last_error, created_at) VALUES "
        "('old_one', '{\"a\":1}', 'failed', 3, 1, 'error:badarg', '2026-01-02 03:04:05'), ('old_two', 'not json', 'pending', 0, 1, NULL, '2026-01-02 03:04:05')">>, []),
    ?assertMatch([#{<<"name">> := <<"old_one">>, <<"exception_class">> := <<"error">>, <<"error_message">> := <<"badarg">>, <<"trace">> := null, <<"failed_at">> := At}]
                 when is_integer(At), lyn_queue:failed(50)),
    ?assertMatch([#{<<"name">> := <<"old_two">>}], lyn_queue:active(50)),
    ?assertMatch([_ | _], lyn_queue:recent_progress(50)),
    ?assertEqual({ok, 1}, lyn_queue:retry(1)),
    lyn_queue:register_handler(<<"old_one">>, fun(P) -> maps:get(<<"a">>, P) end),
    ?assertMatch({ok, 1, 1}, lyn_queue:run_next()),
    lyn_db:close().

%% Two runs that started together in two processes (`lyne db:migrate` and Studio): what the other one has done
%% meanwhile isn't done again
a_migration_runs_once_test() ->
    application:ensure_all_started(lyn),
    {ok, _} = lyn_db:connect(<<":memory:">>),
    Self = self(),
    Migs = [
        #{name => <<"001_one">>, up => fun() -> _ = lyn_db:execute(<<"INSERT INTO lyn_migrations (name, batch) VALUES ('002_two', 1)">>, []) end},
        #{name => <<"002_two">>, up => fun() -> Self ! ran_again end},
        #{name => <<"003_three">>, up => fun() -> ok end}
    ],
    ?assertMatch(#{applied := [<<"001_one">>, <<"003_three">>]}, lyn_migrator:migrate(Migs)),
    ?assertEqual(no, receive ran_again -> yes after 0 -> no end),
    ?assertMatch(#{applied := []}, lyn_migrator:migrate(Migs)),
    lyn_db:close().

%% Two rollbacks at the same moment take back two batches, not one of them twice
a_batch_is_rolled_back_once_test() ->
    application:ensure_all_started(lyn),
    {ok, _} = lyn_db:connect(<<":memory:">>),
    Self = self(),
    Batch = fun(Name) -> #{name => Name, up => fun() -> ok end, down => fun() -> timer:sleep(100), Self ! {undone, Name} end} end,
    Migs = [Batch(<<"001_one">>), Batch(<<"002_two">>), Batch(<<"003_three">>)],
    [lyn_migrator:migrate(lists:sublist(Migs, N)) || N <- [1, 2, 3]],
    [spawn(fun() -> Self ! {rolled_back, maps:get(rolled_back, lyn_migrator:rollback(Migs))} end) || _ <- [1, 2]],
    ?assertEqual([[<<"002_two">>], [<<"003_three">>]], lists:sort([receive {rolled_back, L} -> L after 10000 -> timeout end || _ <- [1, 2]])),
    Undone = fun Next() -> receive {undone, Name} -> [Name | Next()] after 0 -> [] end end,
    ?assertEqual([<<"003_three">>, <<"002_two">>], Undone()),
    ?assertMatch([#{<<"name">> := <<"001_one">>}], lyn_db:query(<<"SELECT name FROM lyn_migrations">>)),
    lyn_db:close().
