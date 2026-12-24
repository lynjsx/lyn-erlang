-module(lyn_upgrade_tests).
-include_lib("eunit/include/eunit.hrl").

%% The data of an app made with lyn-erlang 0.2.1: its tables and rows as that version wrote them, a session's file, a
%% cached value, a stored file with a signed link, and a token. Every other test makes a new database.

-define(SECRET, "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef").
-define(TOKEN, <<"eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJleHAiOjIxMTM0MDM2MDYsImlhdCI6MTc5ODA0MzYwNiwic3ViIjoyLCJ0eXAiOiJhY2Nlc3MifQ.oB8iojOzfaydyM9wAFQo8UEhG4Wnion2VPp4CysGiss">>).
-define(LINK, <<"/_lyn/files/docs/a.txt?expires=2113403606&sig=4448b347a4d30a345249d34246bdc95bc4a8324ff30757e7f2655a1f475658d7">>).
-define(SESSION, "644719348e6f053ccc97c1356cca0b61d7a9c2fd63f054ee").
-define(COOKIE, <<"lyn_session=", ?SESSION, ".689a3b40fab4a7d926db7f206644cdbd16b3318d761a4f0eb74754e69ebdb1ca">>).
-define(CACHED, "79f076abdd19a752db7267bfff2f9022161d120dea919fdaca2ffdfc24ca8c96.cache").
-define(STUDIO, #{<<"x-lyn-studio">> => <<"1">>}).
-define(ADMIN, #{<<"x-lyn-admin">> => <<"1">>}).

-define(OLD, <<"
CREATE TABLE lyn_migrations (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL UNIQUE, batch INTEGER NOT NULL,
  ran_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, email TEXT UNIQUE, password_hash TEXT, role TEXT);
CREATE TABLE notes (id INTEGER PRIMARY KEY AUTOINCREMENT, text TEXT);
CREATE TABLE lyn_jobs (id INTEGER PRIMARY KEY AUTOINCREMENT, queue TEXT NOT NULL DEFAULT 'default', job TEXT NOT NULL, payload TEXT NOT NULL,
  unique_key TEXT, status TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0, max_attempts INTEGER NOT NULL DEFAULT 3,
  progress INTEGER NOT NULL DEFAULT 0, progress_msg TEXT NOT NULL DEFAULT '', available_at INTEGER NOT NULL, leased_until INTEGER NOT NULL DEFAULT 0,
  last_error TEXT, created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE lyn_schedule_locks (name TEXT PRIMARY KEY, expires_at INTEGER NOT NULL);
INSERT INTO lyn_migrations VALUES (1, '20260101000001_users.sql', 1, '2026-12-23 16:32:14'), (2, '20260102000001_notes.sql', 1, '2026-12-23 16:32:14');
INSERT INTO users VALUES (1, 'Ann', 'ann@x.example', 'x', 'admin'), (2, 'Ed', 'ed@x.example', 'x', 'editor'), (3, 'Greta', 'greta@x.example', 'x', 'member'),
  (4, 'Sue', 'sue@x.example', 'x', 'support');
INSERT INTO lyn_jobs VALUES
  (1, 'default', 'boom', '{\"x\":1}', NULL, 'failed', 1, 1, 0, '', 1798043535, 1798043535, 'error:no_luck', '2026-12-23 16:32:15'),
  (2, 'default', 'note', '{\"text\":\"waiting é\"}', NULL, 'pending', 0, 3, 0, '', 1798043535, 0, NULL, '2026-12-23 16:32:15'),
  (3, 'default', 'note', '{\"text\":\"delayed\"}', NULL, 'pending', 0, 3, 0, '', 4102444800, 0, NULL, '2026-12-23 16:32:15'),
  (4, 'default', 'note', '{\"text\":\"unique\"}', 'u1', 'pending', 0, 3, 0, '', 1798043535, 0, NULL, '2026-12-23 16:32:15');
INSERT INTO lyn_schedule_locks VALUES ('stopped', 1798043000);
"/utf8>>).

files() ->
    #{"lyn.json" => <<"{\"name\": \"Old\", \"database\": \"app.sqlite\", \"secret\": \"", ?SECRET, "\", \"bootstrap\": \"bootstrap.erl\"}">>,
      "bootstrap.erl" => <<"-module(bootstrap).\n-export([init/1]).\n"
                           "init(Cfg) ->\n"
                           "    lyn_cache:use_driver({file, binary_to_list(lyn_config:resolve_path(Cfg, <<\"cache\">>))}),\n"
                           "    lyn_permissions:define_role(<<\"editor\">>, [<<\"reports.view\">>, <<\"Pages.Edit\">>]),\n"
                           "    lyn_permissions:define_role(<<\"admin\">>, [<<\"*\">>]).\n">>,
      "ui/pages/me.lyne" => <<"-page(\"/me\").\n-auth(true).\nme() -> <p>{maps:get(<<\"name\">>, lyn_auth:user())}</p>.\n">>,
      "database/migrations/20260101000001_users.sql" => <<"-- up\nCREATE TABLE users (id INTEGER);\n-- down\nDROP TABLE users;\n">>,
      "database/migrations/20260102000001_notes.sql" => <<"-- up\nCREATE TABLE notes (id INTEGER);\n-- down\nDROP TABLE notes;\n">>,
      "database/migrations/20261224000002_more.sql" => <<"-- up\nCREATE TABLE more (id INTEGER);\n-- down\nDROP TABLE more;\n">>,
      "storage/docs/a.txt" => <<"old file">>,
      "cache/" ?CACHED => term_to_binary({4102444800, #{<<"a">> => 1, <<"b">> => <<"é"/utf8>>}}),
      ".lyn-cache/sessions/" ?SESSION ".json" =>
          <<"{\"data\":{\"_csrf\":\"3c8a00b32c363c4aa087dfff53848e5b94204dfcaf15a72f\",\"_user\":{\"email\":\"ed@x.example\",\"id\":2,\"name\":\"Ed\","
            "\"role\":\"editor\"}},\"exp\":4102444800}">>}.

%% Fun gets a client of the app, and its folder; Change does something to the database first
with_old(Fun) -> with_old(fun(_) -> ok end, Fun).
with_old(Change, Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    close(),
    Dir = lyn_test:tmp_dir("upgrade"),
    maps:foreach(fun(F, Text) -> P = filename:join(Dir, F), ok = filelib:ensure_dir(P), ok = file:write_file(P, Text) end, files()),
    Db = filename:join(Dir, "app.sqlite"),
    {ok, _} = lyn_db:connect(Db),
    ok = lyn_db:exec_raw(?OLD),
    close(),
    Change(Db),
    Env = ["LYN_ENV", "LYN_SECRET", "APP_KEY", "LYN_DB_PATH"],
    Saved = [{N, os:getenv(N)} || N <- Env],
    [os:unsetenv(N) || N <- Env],
    try Fun(lyn_test:new(Dir), Dir)
    after
        [os:putenv(N, V) || {N, V} <- Saved, V =/= false],
        lyn_permissions:clear(),
        lyn_state:clear_global(cache),
        close(),
        file:del_dir_r(Dir)
    end.

close() -> try lyn_db:close() catch _:_ -> ok end.
json(R) -> maps:get(json, R).
studio(C, A) -> json(lyn_test:get(C, <<"/_lyn/studio/api/", A/binary>>, #{headers => ?STUDIO})).
user(Id) -> lyn_db:query_one(<<"SELECT id, name, role FROM users WHERE id = ?">>, [Id]).
columns() -> [N || #{<<"name">> := N} <- lyn_db:query(<<"PRAGMA table_info(lyn_jobs)">>, [])].

visitors_test() ->
    with_old(fun(C, Dir) ->
        ?assertNotEqual(nomatch, binary:match(maps:get(body, lyn_test:get(C, <<"/me">>, #{headers => #{<<"cookie">> => ?COOKIE}})), <<">Ed</p>">>)),
        ?assertMatch(#{status := 200, body := <<"old file">>}, lyn_test:get(C, ?LINK)),
        ?assertMatch({ok, #{<<"sub">> := 2}}, lyn_auth:verify_token(?TOKEN, lyn_config:key_for(lyn_config:load(Dir), <<"access-token">>))),
        ?assertEqual(#{<<"a">> => 1, <<"b">> => <<"é"/utf8>>}, lyn_cache:get(<<"kept">>)),
        ?assertEqual([<<"pages.edit">>, <<"reports.view">>], lists:sort(lyn_permissions:grants_for(user(2)))),
        ?assertEqual([], lyn_permissions:grants_for(user(4)))
    end).

%% Studio looks first: it changes nothing. Then the jobs run, once.
jobs_test() ->
    with_old(fun(C, _) ->
        #{<<"failed">> := [Failed], <<"jobs">> := Waiting, <<"stats">> := Stats} = studio(C, <<"queue">>),
        ?assertMatch(#{<<"id">> := 1, <<"name">> := <<"boom">>, <<"exception_class">> := <<"error">>, <<"error_message">> := <<"no_luck">>,
                       <<"failed_at">> := 1798043535, <<"trace">> := null}, Failed),
        ?assertEqual([4, 3, 2], [Id || #{<<"id">> := Id} <- Waiting]),
        ?assertMatch(#{<<"pending">> := 2, <<"delayed">> := 1, <<"failed">> := 1}, Stats),
        ?assertNot(lists:member(<<"updated_at">>, columns())),
        Me = self(),
        lyn_queue:register_handler(<<"note">>, fun(#{<<"text">> := T}) -> Me ! {note, T}, ok end),
        lyn_queue:register_handler(<<"boom">>, fun(#{<<"x">> := X}) -> Me ! {boom, X}, ok end),
        ?assertEqual(4, lyn_queue:enqueue_unique(<<"note">>, <<"u1">>, #{<<"text">> => <<"again">>})),
        ?assert(lists:member(<<"updated_at">>, columns()) andalso lists:member(<<"last_trace">>, columns())),
        ?assertEqual({1, 3, 0}, {lyn_queue:retry_all(), lyn_queue:drain(), lyn_queue:drain()}),
        ?assertEqual([{boom, 1}, {note, <<"unique">>}, {note, <<"waiting é"/utf8>>}], lists:sort(received())),
        ?assertMatch(#{<<"status">> := <<"pending">>}, lyn_queue:status(3)),
        ?assertEqual(5, lyn_queue:enqueue_unique(<<"note">>, <<"u1">>, #{<<"text">> => <<"new">>}))
    end).

received() -> receive {A, B} when A =:= note; A =:= boom -> [{A, B} | received()] after 0 -> [] end.

migrations_and_schedules_test() ->
    with_old(fun(C, Dir) ->
        Folder = filename:join(Dir, "database/migrations"),
        #{<<"migrations">> := Shown} = studio(C, <<"migrations">>),
        ?assertEqual([<<"ran">>, <<"ran">>, <<"pending">>], [S || #{<<"status">> := S} <- Shown]),
        ?assertMatch(#{applied := [<<"20261224000002_more.sql">>], batch := 2}, lyn_migrator:migrate(Folder)),
        ?assertMatch(#{applied := []}, lyn_migrator:migrate(Folder)),
        ?assertMatch(#{rolled_back := [<<"20261224000002_more.sql">>]}, lyn_migrator:rollback(Folder)),
        ?assertEqual([true, true, false], [R || #{ran := R} <- lyn_migrator:status(Folder)]),
        %% the lock of a task that ended with its server is void
        Me = self(),
        lyn_schedule:register(<<"stopped">>, <<"* * * * *">>, fun() -> Me ! {note, <<"ran">>} end, #{without_overlapping => true}),
        try ?assert(lists:member({ok, <<"stopped">>}, lyn_schedule:run_due())) after lyn_schedule:clear() end,
        ?assertEqual([{note, <<"ran">>}], received()),
        ?assertEqual([], lyn_db:query(<<"SELECT * FROM lyn_schedule_locks">>, []))
    end).

%% 0.2.1 had no roles in the database: their tables come with the first one that is saved
roles_test() ->
    with_old(fun(C, _) ->
        #{client := Ann} = lyn_test:post_json(C, <<"/_lyn/admin/api/dev-login">>, #{<<"id">> => <<"1">>}, #{headers => ?ADMIN}),
        Rbac = fun() -> json(lyn_test:get(Ann, <<"/_lyn/admin/api/rbac">>, #{headers => ?ADMIN})) end,
        ?assertMatch(#{<<"roles">> := [], <<"groups">> := [], <<"users">> := [_, _, _, _]}, Rbac()),
        ?assertNot(lyn_rbac:has_tables()),
        Post = fun(A, B) -> json(lyn_test:post_json(Ann, <<"/_lyn/admin/api/rbac/", A/binary>>, B, #{headers => ?ADMIN})) end,
        #{<<"role">> := #{<<"id">> := Role}} = Post(<<"roles">>, #{<<"name">> => <<"Support">>, <<"slug">> => <<"support">>, <<"permissions">> => [<<"tickets.view">>]}),
        ?assertMatch(#{<<"group">> := _}, Post(<<"groups">>, #{<<"name">> => <<"Team">>, <<"slug">> => <<"team">>, <<"roleIds">> => [Role], <<"memberIds">> => [<<"3">>]})),
        %% Sue had the role before it was defined
        ?assertEqual([[<<"tickets.view">>], [<<"tickets.view">>]], [lyn_permissions:grants_for(user(Id)) || Id <- [3, 4]]),
        ?assertMatch(#{<<"roles">> := [_], <<"groups">> := [_]}, Rbac())
    end).

%% A database that can't be written: what is there is shown, and a write says why it can't be
read_only_test() ->
    with_old(fun(Db) -> ok = file:change_mode(Db, 8#444) end, fun(C, _) ->
        ?assertMatch(#{<<"failed">> := [_], <<"jobs">> := [_, _, _]}, studio(C, <<"queue">>)),
        ?assertMatch(#{status := 200}, lyn_test:get(C, <<"/me">>, #{headers => #{<<"cookie">> => ?COOKIE}})),
        case os:cmd("id -u") of
            "0\n" -> ok; % (the superuser writes it anyway)
            _ ->
                {error, Why} = try lyn_queue:enqueue(<<"note">>, #{}) catch error:E -> {error, E} end,
                ?assertNotEqual(nomatch, string:find(io_lib:format("~p", [Why]), "readonly"))
        end
    end).
