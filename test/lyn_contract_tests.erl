-module(lyn_contract_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% Every action of Studio's API and the Admin Console's, answered by an app that has something of everything, has the
%% names and types of the contract (test/fixtures/studio-api.shapes, from lyn-php's docs/studio-api.md): nothing
%% missing, nothing more, numbers as numbers. The same for an app without a database, pages or .env.
%%
%% With LYN_ANSWERS=<dir> the answers go there as JSON too: test/pages.mjs opens the shared pages with them.

-define(SHA, <<"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa">>).

files() ->
    #{
        "lyn.json" => <<"{\"name\": \"Contract Shop\", \"database\": \"database/app.sqlite\", \"services\": {\"billing\": {\"port\": 9001, \"rpc\": [\"contract_api:charge\"]}}}">>,
        ".env" => <<"CONTRACT_MODE=dev\nCONTRACT_TOKEN=abcdef123456\n">>,
        "database/migrations/20260101000000_create_notes.sql" =>
            <<"CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL DEFAULT 'x', big INTEGER, data BLOB);\n-- down\nDROP TABLE notes;\n">>,
        "app/contract_mw.erl" => <<"-module(contract_mw).\n-export([call/2]).\ncall(Req, Next) -> Next(Req).\n">>,
        "ui/pages/layout.lyne" => <<"-module(contract_layout).\n-layout.\nlayout(Props) -> <div><CartBadge />{maps:get(<<\"children\">>, Props)}</div>.\n">>,
        "ui/pages/index.lyne" => <<"-module(contract_index).\n-page(\"/\").\nindex() ->\n    lyn:provide(<<\"cart\">>, #{}),\n    <main><BuyButton sku=\"tea\" /><Card title=\"Hi\" /></main>.\n">>,
        "ui/pages/staff.lyne" => <<"-module(contract_staff).\n-page(\"/staff/:id\").\n-permission(<<\"staff.view\">>).\n-middleware(contract_mw).\nstaff(P) -> <p>{maps:get(<<\"id\">>, P)}</p>.\n">>,
        "ui/components/shop.lyne" => <<"-module(contract_shop).\n-component.\nbuy_button(#{<<\"sku\">> := Sku}) ->\n    Cart = context(<<\"cart\">>, #{}),\n"
            "    <button onClick={fun() -> Cart := maps:put(Sku, 1, Cart) end}>Buy</button>.\n\n-component.\ncart_badge() ->\n    Cart = context(<<\"cart\">>, #{}),\n    <span>{maps:size(Cart)}</span>.\n\n"
            "-component.\ncard(#{<<\"title\">> := Title} = Props) ->\n    Count = maps:get(<<\"count\">>, Props, 0),\n    <div permission=\"cards.see\">{Title} {Count}</div>.\n">>,
        "ui/components/caller.lyne" => <<"-module(contract_caller).\n-component.\ncaller() ->\n    N = state(0),\n    <button onClick={fun() -> N := contract_api:hello(<<\"x\">>, 1) end}>{N}</button>.\n">>,
        "ui/api/api.lyne" => <<"-module(contract_api).\n\n-rpc.\nhello(Name, N) when is_binary(Name), is_integer(N) -> #{<<\"hello\">> => Name}.\n\n"
            "-rpc.\n-service(<<\"billing\">>).\ncharge(Id) -> Id.\n\n"
            "-route({get, \"/api/items/:id::int\"}).\nitem(P) -> P.\n\n"
            "%% Counts\n-admin(#{title => \"Counts\", group => \"Notes\", type => \"stats\", icon => \"star\", order => 5, group_order => 2, ability => \"notes.count\"}).\ncounts() -> #{<<\"notes\">> => 3}.\n\n"
            "-admin(#{title => \"Find\", group => \"Notes\", type => \"table\", columns => [\"id\"], confirm => \"Sure?\", fields => #{\n"
            "    q => #{placeholder => \"text\", help => \"Part of it\"}, kind => #{options => [{\"a\", \"A\"}], min => 1, max => 5, step => 1, default => 2}}}).\n"
            "-route({get, \"/api/admin/find/:team\"}).\nfind(P) -> P.\n">>
    }.

with_app(Files, Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    try lyn_db:close() catch _:_ -> ok end,
    Dir = lyn_test:tmp_dir("contract"),
    maps:foreach(fun(F, Text) ->
        Path = filename:join(Dir, F),
        ok = filelib:ensure_dir(Path),
        ok = file:write_file(Path, Text)
    end, Files),
    Env = ["LYN_ENV", "LYN_ADMIN_PASSWORD", "LYN_ADMIN_PASSWORD_HASH", "CONTRACT_MODE", "CONTRACT_TOKEN"],
    Saved = [{N, os:getenv(N)} || N <- Env],
    [os:unsetenv(N) || N <- Env],
    lyn_admin:configure(#{}),
    lyn_studio:configure(#{}),
    lyn_auth:set_user_loader(undefined),
    lyn_auth:set_accounts_resolver(undefined),
    lyn_state:delete_global(profiler, last_compile),
    lyn_profiler:clear(),
    lyn_ui_kit:set_fetcher(fun github/1),
    erase(answers),
    try Fun(lyn_test:new(Dir), Dir)
    after
        [case V of false -> os:unsetenv(N); _ -> os:putenv(N, V) end || {N, V} <- Saved],
        lyn_admin:configure(#{}),
        lyn_ui_kit:set_fetcher(undefined),
        lyn_permissions:clear(),
        try lyn_db:close() catch _:_ -> ok end,
        file:del_dir_r(Dir)
    end.

github(Url0) ->
    Url = iolist_to_binary(Url0),
    Component = <<"-component.\nbadge(#{<<\"label\">> := L}) -> <span class=\"badge\">{L}</span>.\n">>,
    Files = #{
        <<"registry.json">> => lyn_json:encode(#{<<"components">> => [
            #{<<"name">> => <<"Badge">>, <<"file">> => <<"badge.lyne">>, <<"version">> => <<"1.0.0">>, <<"category">> => <<"Display">>, <<"author">> => <<"someone">>,
              <<"website">> => <<"https://example.com">>, <<"tags">> => [<<"label">>], <<"demo">> => <<"badge.demo.lyne">>, <<"docs">> => <<"badge.md">>,
              <<"faq">> => <<"badge.faq.md">>, <<"image">> => <<"badge.png">>, <<"contributedAt">> => <<"2026-01-01">>}]}),
        <<"badge.lyne">> => Component,
        <<"badge.md">> => <<"# Badge\n">>,
        <<"kit.lyn-ui.json">> => lyn_json:encode(#{<<"schema">> => <<"lyn-ui/v1">>, <<"name">> => <<"kit">>, <<"source">> => Component})
    },
    case binary:match(Url, <<"/commits/">>) of
        {_, _} -> {200, lyn_json:encode(#{<<"sha">> => ?SHA})};
        nomatch -> case maps:find(lists:last(binary:split(Url, <<"/">>, [global])), Files) of {ok, B} -> {200, B}; error -> {404, <<>>} end
    end.

%% ---------------------------------------------------------------------------------------------

%% An answer, checked; kept for what every field was seen with
studio(C, Action) -> studio(C, Action, undefined).
studio(C, Action, Body) -> answer(C, <<"studio">>, <<"/_lyn/studio/api/">>, #{<<"x-lyn-studio">> => <<"1">>}, Action, Body).
admin(C, Action) -> admin(C, Action, undefined).
admin(C, Action, Body) -> answer(C, <<"admin">>, <<"/_lyn/admin/api/">>, #{<<"x-lyn-admin">> => <<"1">>}, Action, Body).

answer(C, Area, Prefix, Headers, Action, Body) ->
    Path = <<Prefix/binary, Action/binary>>,
    R = case Body of
        undefined -> lyn_test:get(C, Path, #{headers => Headers});
        {delete, B} -> lyn_test:dispatch(C, <<"DELETE">>, Path, lyn_json:encode(B), #{headers => Headers});
        _ -> lyn_test:post_json(C, Path, Body, #{headers => Headers})
    end,
    #{status := Status, json := Json} = R,
    ?assertEqual({Action, 200, Json}, {Action, Status, Json}),
    [Name | _] = binary:split(Action, <<"?">>),
    ?assertEqual({Action, []}, {Action, lyn_contract:check(Area, Name, Json)}),
    Kept = case get(answers) of undefined -> #{}; M -> M end,
    put(answers, maps:update_with({Area, Name}, fun(L) -> [Json | L] end, [Json], Kept)),
    case os:getenv("LYN_ANSWERS") of
        false -> ok;
        Out ->
            File = filename:join(Out, binary_to_list(<<Area/binary, "-", (binary:replace(Action, [<<"/">>, <<"?">>, <<"=">>, <<"&">>], <<"_">>, [global]))/binary, ".json">>)),
            ok = filelib:ensure_dir(File),
            ok = file:write_file(File, lyn_json:encode(Json))
    end,
    Json.

%% The fields of the contract that no answer had a value in
unseen(Area) ->
    lyn_contract:unseen(Area, lists:append([lyn_contract:seen(Name, L) || {{A, Name}, L} <- maps:to_list(get(answers)), A =:= Area])).

%% ---------------------------------------------------------------------------------------------

signed_in(#{project := #{config := Cfg}} = Client, User) ->
    lyn_state:clear_req(),
    {Req, Meta} = lyn_auth:hydrate_request(lyn_request:new(#{method => <<"GET">>, path => <<"/">>}), Cfg),
    lyn_auth:login(User),
    #lyn_res{cookies = [Cookie | _]} = lyn_auth:persist_request_session(Req, lyn_response:text(<<>>), Meta, Cfg),
    [Name, Value] = binary:split(hd(binary:split(Cookie, <<";">>)), <<"=">>),
    lyn_state:clear_req(),
    Client#{cookies => maps:put(Name, Value, maps:get(cookies, Client))}.

the_checker_test() ->
    C = fun(Action, V) -> lyn_contract:check(<<"studio">>, Action, V) end,
    ?assertEqual([], C(<<"env/reveal">>, #{<<"key">> => <<"A">>, <<"value">> => <<>>})),
    ?assertEqual([{missing, <<"env/reveal.value">>}], C(<<"env/reveal">>, #{<<"key">> => <<"A">>})),
    ?assertEqual([{not_in_the_contract, <<"env/reveal.more">>}], C(<<"env/reveal">>, #{<<"key">> => <<"A">>, <<"value">> => <<>>, <<"more">> => 1})),
    ?assertMatch([{wrong_type, <<"env/reveal.key">>, string, 5}], C(<<"env/reveal">>, #{<<"key">> => 5, <<"value">> => <<>>})),
    ?assertEqual([], C(<<"db/query">>, #{<<"type">> => <<"statement">>, <<"affected">> => 1, <<"durationMs">> => 0.5})),
    ?assertMatch([_ | _], C(<<"db/query">>, #{<<"type">> => <<"other">>, <<"affected">> => 1, <<"durationMs">> => 0.5})),
    ?assertMatch([{wrong_type, <<"cache.entries[].bytes">>, number, <<"5">>}],
                 C(<<"cache">>, #{<<"store">> => <<"x">>, <<"listed">> => true, <<"now">> => 1, <<"error">> => null,
                                  <<"entries">> => [#{<<"key">> => <<"k">>, <<"bytes">> => <<"5">>, <<"expiresAt">> => null}]})),
    ?assertEqual(33, map_size(maps:get(<<"studio">>, lyn_contract:load()))),
    ?assertEqual(6, map_size(maps:get(<<"admin">>, lyn_contract:load()))).

studio_test_() -> {timeout, 60, fun studio_answers/0}.
studio_answers() ->
    with_app(files(), fun(C, Dir) ->
        {ok, _} = lyn_db:connect(filename:join(Dir, "database/app.sqlite")),
        %% (a file that stopped compiling since the app started)
        ok = file:write_file(filename:join(Dir, "ui/components/broken.lyne"), <<"-module(contract_broken).\n-component.\nbroken() -> <div>.\n">>),
        lyn_profiler:record_compile(1500, 2, 3),
        #{<<"migrations">> := [#{<<"status">> := <<"pending">>} | _]} = studio(C, <<"migrations">>),
        #{<<"applied">> := [_]} = studio(C, <<"migrations/run">>, #{}),
        ok = file:write_file(filename:join(Dir, "database/migrations/20260102000000_create_tags.sql"), <<"CREATE TABLE tags (name TEXT);\n-- down\nDROP TABLE tags;\n">>),
        studio(C, <<"migrations">>),
        #{<<"applied">> := [_]} = studio(C, <<"migrations/run">>, #{}),
        #{<<"rolledBack">> := [_], <<"migrations">> := [#{<<"batch">> := 1}, #{<<"batch">> := null}]} = studio(C, <<"migrations/rollback">>, #{}),
        studio(C, <<"migrations/run">>, #{}),
        ok = lyn_db:exec_raw(<<"CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, password_hash TEXT, role TEXT)">>),
        _ = lyn_db:execute(<<"INSERT INTO users VALUES (1, 'Al', 'al@example.com', 'h', 'admin'), (9007199254740993, 'Big', NULL, NULL, NULL)">>, []),
        _ = lyn_db:execute(<<"INSERT INTO notes (title, big, data) VALUES ('a', 9007199254740993, x'00ff'), ('b', 5, NULL)">>, []),

        %% Requests of every kind, one of them with an error
        lyn_test:get(C, <<"/?q=1">>),
        lyn_test:get(C, <<"/api/items/5">>),
        lyn_test:post_json(C, <<"/_lyn/rpc">>, #{<<"fn">> => <<"contract_api:hello">>, <<"args">> => [<<"x">>, 1]}, #{headers => #{<<"x-lyn-rpc">> => <<"1">>}}),
        lyn_state:clear_req(),
        Req = lyn_request:new(#{path => <<"/boom">>}),
        lyn_profiler:start_request(Req),
        _ = lyn_db:query(<<"SELECT * FROM notes WHERE id = ?">>, [1]),
        lyn_auth:login(#{<<"id">> => 1, <<"name">> => <<"Al">>}),
        lyn_profiler:record_error(error, boom, []),
        lyn_profiler:finish_request(Req, lyn_response:text(<<"x">>, 500)),
        lyn_state:clear_req(),
        #{<<"entries">> := [_, _, _, _]} = studio(C, <<"profiler">>),

        O = studio(C, <<"overview">>),
        ?assertMatch(#{<<"pagesCount">> := 2, <<"endpointsCount">> := 2, <<"recentRequests">> := 4, <<"recentErrors">> := 1, <<"env">> := [_, _]}, O),
        [?assertEqual({K, true}, {K, is_integer(maps:get(K, O))}) || K <- [<<"componentsCount">>, <<"tablesCount">>]],
        studio(C, <<"routes">>),
        studio(C, <<"graph">>),
        #{<<"services">> := [_ | _]} = studio(C, <<"services">>),
        #{<<"routes">> := [_ | _]} = studio(C, <<"middlewares">>),
        #{<<"accounts">> := [#{<<"id">> := 1}, #{<<"id">> := <<"9007199254740993">>}]} = studio(C, <<"impersonation">>),
        %% Signed in as 1, seeing the app as the other
        Me = signed_in(C, #{<<"id">> => 1, <<"name">> => <<"Al">>}),
        #{<<"impersonatorId">> := 1} = studio(signed_in(C, #{<<"id">> => 1}), <<"impersonation/start">>, #{<<"id">> => <<"9007199254740993">>}),
        #{client := As} = lyn_test:post_json(Me, <<"/_lyn/studio/api/impersonation/start">>, #{<<"id">> => <<"9007199254740993">>}, #{headers => #{<<"x-lyn-studio">> => <<"1">>}}),
        #{<<"isImpersonating">> := true, <<"impersonatorId">> := 1} = studio(As, <<"impersonation">>),
        #{<<"isImpersonating">> := false, <<"currentUser">> := #{<<"id">> := 1}} = studio(As, <<"impersonation/stop">>, #{}),
        studio(C, <<"env/reveal">>, #{<<"key">> => <<"CONTRACT_TOKEN">>}),
        studio(C, <<"db/tables">>),
        #{<<"items">> := [#{<<"big">> := <<"9007199254740993">>, <<"data">> := <<"binary, 2 bytes", _/binary>>} | _]} = studio(C, <<"db/rows?table=notes">>),
        studio(C, <<"db/query">>, #{<<"sql">> => <<"SELECT * FROM notes">>}),
        studio(C, <<"db/query">>, #{<<"sql">> => <<"UPDATE notes SET title = 'c'">>, <<"allowWrite">> => true}),

        %% A job of each state
        lyn_queue:ensure_table(),
        lyn_queue:register_handler(<<"c_fails">>, fun(_) -> error(on_purpose) end),
        lyn_queue:register_handler(<<"c_works">>, fun(_, Id) -> lyn_queue:progress(Id, 50, <<"half">>), #{<<"rows">> => 5} end),
        lyn_queue:enqueue(<<"c_fails">>, #{<<"n">> => 1}, #{max_attempts => 1}),
        lyn_queue:enqueue(<<"c_fails">>, #{<<"n">> => 2}, #{max_attempts => 5}),
        lyn_queue:enqueue(<<"c_works">>, #{}),
        lyn_queue:enqueue_unique(<<"c_later">>, <<"key">>, #{<<"n">> => 2}),
        _ = lyn_db:execute(<<"UPDATE lyn_jobs SET available_at = available_at + 9999 WHERE job = 'c_later'">>, []),
        #{<<"processed">> := P} = studio(C, <<"queue/work">>, #{}),
        ?assert(P >= 3),
        %% (one that a worker holds just now)
        _ = lyn_db:execute(<<"UPDATE lyn_jobs SET status = 'running', leased_until = strftime('%s','now') + 60 WHERE job = 'c_later'">>, []),
        #{<<"jobs">> := [_ | _], <<"failed">> := [#{<<"id">> := Failed}], <<"progress">> := [_ | _]} = studio(C, <<"queue">>),
        #{<<"retried">> := 1} = studio(C, <<"queue/retry">>, #{<<"id">> => Failed}),
        studio(C, <<"queue/work">>, #{}),
        #{<<"removed">> := 1} = studio(C, <<"queue/forget">>, #{<<"all">> => true}),
        lyn_cache:put(<<"contract:a">>, <<"value">>, 60),
        #{<<"entries">> := [_ | _]} = studio(C, <<"cache">>),
        #{<<"ok">> := true} = studio(C, <<"cache/forget">>, #{<<"key">> => <<"contract:a">>}),
        studio(C, <<"cache/flush">>, #{}),

        %% The UI kit
        Q = <<"&repo=someone/kit&branch=main">>,
        #{<<"items">> := [_]} = studio(C, <<"ui/remote?repo=someone/kit&branch=main">>),
        [#{<<"kind">> := Kind} = studio(C, <<"ui/remote/preview?file=", F/binary, Q/binary>>) || {F, Kind} <- [{<<"badge.lyne">>, <<"lyn">>}, {<<"badge.md">>, <<"markdown">>}, {<<"kit.lyn-ui.json">>, <<"bundle">>}]],
        studio(C, <<"ui/remote/install">>, #{<<"file">> => <<"badge.lyne">>, <<"repo">> => <<"someone/kit">>, <<"branch">> => <<"main">>}),
        #{<<"items">> := [#{<<"installed">> := true}]} = studio(C, <<"ui/remote?repo=someone/kit&branch=main">>),
        #{<<"catalog">> := [_ | _], <<"tables">> := [_ | _], <<"files">> := [_ | _]} = studio(C, <<"ui/catalog">>),
        studio(C, <<"ui/add">>, #{<<"name">> => <<"Pagination">>}),
        studio(C, <<"ui/crud">>, #{<<"model">> => <<"Book">>, <<"fields">> => <<"title:string">>}),
        #{<<"bundle">> := Bundle} = studio(C, <<"ui/export">>, #{<<"file">> => <<"ui/pages/index.lyne">>, <<"name">> => <<"Front">>, <<"tags">> => <<"a, b">>, <<"author">> => <<"me">>}),
        ?assertMatch(#{<<"requires">> := [_ | _], <<"tags">> := [_ | _]}, Bundle),
        #{<<"bundle">> := Card} = studio(C, <<"ui/export">>, #{<<"file">> => <<"ui/components/shop.lyne">>}),
        studio(C, <<"ui/install">>, #{<<"bundle">> => lyn_json:encode(Card#{<<"name">> => <<"copied">>}), <<"force">> => true}),
        #{<<"problems">> := [_ | _]} = studio(C, <<"diagnostics">>),
        studio(C, <<"profiler/clear">>, #{}),

        %% Every field of the contract was there with a value in it, apart from these
        ?assertEqual([], unseen(<<"studio">>) -- [
            <<"db/tables.tables[].error">>,                    %% (a table that can't be read: lyn_studio_edge_tests)
            <<"cache.error">>,                                 %% (a store that can't be reached: there too)
            <<"queue.jobs[].reservedBy">>,                     %% (a worker has no name here: always null)
            <<"queue.progress[].result">>,                     %% (a job's result isn't kept)
            <<"impersonation/stop.impersonatorId">>,           %% (nobody any more)
            <<"overview.phpVersion">>,                         %% (lyn-php's own, as are these)
            <<"routes.endpoints[].params[].byRef">>, <<"routes.endpoints[].params[].nullable">>, <<"routes.endpoints[].params[].variadic">>
        ])
    end).

admin_test_() -> {timeout, 60, fun admin_answers/0}.
admin_answers() ->
    with_app(files(), fun(C0, Dir) ->
        {ok, _} = lyn_db:connect(filename:join(Dir, "database/app.sqlite")),
        ok = lyn_db:exec_raw(<<"CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, password_hash TEXT, role TEXT)">>),
        _ = lyn_db:execute(<<"INSERT INTO users VALUES (1, 'Al', 'al@example.com', 'h', 'admin'), (9007199254740993, NULL, NULL, NULL, NULL)">>, []),
        lyn_permissions:define(<<"reports.view">>, #{label => <<"View reports">>, description => <<"See them">>}),
        lyn_admin:register(<<"contract-item">>, fun(_) -> ok end, #{title => "Registered", fields => [{"a", #{}}]}),
        C = maps:get(client, lyn_test:post_json(C0, <<"/_lyn/admin/api/dev-login">>, #{<<"id">> => 1}, #{headers => #{<<"x-lyn-admin">> => <<"1">>}})),
        admin(C, <<"rbac/permissions">>, #{<<"key">> => <<"custom.key">>, <<"label">> => <<"Custom">>}),
        #{<<"role">> := #{<<"id">> := Role}} = admin(C, <<"rbac/roles">>, #{<<"name">> => <<"Editor">>, <<"permissions">> => [<<"custom.key">>, <<"cards.see">>], <<"description">> => <<"d">>}),
        admin(C, <<"rbac/groups">>, #{<<"name">> => <<"Staff">>, <<"roleIds">> => [Role], <<"memberIds">> => [1, <<"9007199254740993">>]}),
        #{<<"role">> := #{<<"groupIds">> := [_]}} = admin(C, <<"rbac/roles">>, #{<<"id">> => Role, <<"name">> => <<"Editor">>, <<"permissions">> => [<<"cards.see">>]}),
        admin(C, <<"schema">>),
        #{<<"roles">> := [#{<<"id">> := R1, <<"groupCount">> := 1}], <<"groups">> := [#{<<"id">> := G1}]} = admin(C, <<"rbac">>),
        admin(C, <<"rbac/inspect?userId=1&check=cards.see">>),
        admin(C, <<"rbac/inspect?userId=9007199254740993">>),
        ?assertEqual([], unseen(<<"admin">>) -- [<<"schema.phpVersion">>, <<"schema.items[].params[].phpType">>,
                                                 <<"rbac/roles.deleted">>, <<"rbac/groups.deleted">>, <<"rbac/permissions.deleted">>]),
        #{<<"deleted">> := true} = admin(C, <<"rbac/groups">>, {delete, #{<<"id">> => G1}}),
        #{<<"deleted">> := true} = admin(C, <<"rbac/roles">>, {delete, #{<<"id">> => R1}}),
        #{<<"deleted">> := true} = admin(C, <<"rbac/permissions">>, {delete, #{<<"key">> => <<"custom.key">>}}),
        lyn_admin:unregister(<<"contract-item">>)
    end).

%% Nothing there: no database, queue, cache entries, .env, pages, components
nothing_there_test() ->
    with_app(#{"lyn.json" => <<"{}">>}, fun(C, Dir) ->
        [studio(C, A) || A <- [<<"overview">>, <<"routes">>, <<"graph">>, <<"services">>, <<"middlewares">>, <<"impersonation">>, <<"db/tables">>, <<"migrations">>,
                               <<"queue">>, <<"cache">>, <<"profiler">>, <<"ui/catalog">>, <<"diagnostics">>]],
        ?assertMatch(#{<<"connected">> := false, <<"stats">> := null}, studio(C, <<"queue">>)),
        ?assertMatch(#{<<"connected">> := false, <<"tables">> := []}, studio(C, <<"db/tables">>)),
        ?assertMatch(#{<<"dbConnected">> := false, <<"dbDriver">> := null, <<"env">> := []}, studio(C, <<"overview">>)),
        admin(C, <<"schema">>),
        ?assertMatch(#{<<"dbAvailable">> := false}, admin(C, <<"rbac">>)),
        %% Looking didn't make anything
        ?assertEqual([], filelib:wildcard("**/*.sqlite", Dir)),
        ?assertNot(filelib:is_dir(filename:join(Dir, "database")))
    end).
