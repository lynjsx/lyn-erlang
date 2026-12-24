-module(lyn_contract_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% Every action of Studio's API and the Admin Console's, answered by an app that has something of everything, has the
%% names and types of the contract (test/fixtures/studio-api.shapes, from lyn-php's docs/studio-api.md): nothing
%% missing, nothing more, numbers as numbers. The same for an app without a database, pages or .env.
%%
%% Then test/pages.mjs opens every view of the pages, as they are served, with these answers.

%% A text that is a picture with a script when it is taken for markup
-define(EVIL, <<"<img src=x onerror=alert(1)>">>).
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
            "-component.\ncard(#{<<\"title\">> := Title} = Props) ->\n    Count = maps:get(<<\"count\">>, Props, 0),\n    <div permission=\"cards.view\">{Title} {Count}</div>.\n">>,
        "ui/components/caller.lyne" => <<"-module(contract_caller).\n-component.\ncaller() ->\n    N = state(0),\n    <button onClick={fun() -> N := contract_api:hello(<<\"x\">>, 1) end}>{N}</button>.\n">>,
        "ui/api/api.lyne" => <<"-module(contract_api).\n\n-rpc.\nhello(Name, N) when is_binary(Name), is_integer(N) -> #{<<\"hello\">> => Name}.\n\n"
            "-rpc.\n-service(<<\"billing\">>).\ncharge(Id) -> Id.\n\n"
            "-route({get, \"/api/items/:id::int\"}).\nitem(P) -> P.\n\n"
            "%% Counts\n-admin(#{title => \"Counts\", group => \"Notes\", type => \"stats\", icon => \"star\", order => 5, group_order => 2, ability => \"notes.count\"}).\ncounts() -> #{<<\"notes\">> => 3}.\n\n"
            "-admin(#{title => \"Find\", group => \"Notes\", type => \"table\", columns => [\"id\"], confirm => \"Sure?\", fields => #{\n"
            "    q => #{placeholder => \"text\", help => \"Part of it\"}, kind => #{options => [{\"a\", \"A\"}], min => 1, max => 5, step => 1, default => 2}}}).\n"
            "-route({get, \"/api/admin/find/:team\"}).\nfind(P) -> P.\n">>,
        "ui/api/cards.lyne" => <<"-module(contract_cards).\n\n"
            "-admin(#{title => \"All cards\", group => \"Cards\", type => \"table\", columns => [\"title\", \"n\"], order => 1, group_order => 1}).\n"
            "-route({get, \"/api/cards\"}).\ncards() -> #{<<\"items\">> => []}.\n\n"
            "-admin(#{title => \"Import cards\", group => \"Cards\", type => \"import\", columns => [\"title\", \"n\"]}).\n"
            "-route({post, \"/api/cards/import\"}).\nimport_cards(P) -> P.\n\n"
            "-admin(#{title => \"Save a card\", group => \"Cards\", type => \"action\", confirm => \"Sure?\", danger => true, order => 2, fields => [\"title\", {\"copies\", #{type => \"number\", value_type => \"int\", required => false}}]}).\n"
            "save_card(_Title, _Copies) -> #{<<\"ok\">> => true}.\n\n"
            "-admin(#{title => \"Numbers\", group => \"Reports\", type => \"stats\", group_order => 3}).\nnumbers() -> #{<<\"cards\">> => 2}.\n">>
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
    %% (what the .env files of other tests' apps named)
    _ = persistent_term:erase({lyn_config, dotenv_keys}),
    lyn_admin:configure(#{}),
    lyn_studio:configure(#{}),
    lyn_auth:set_user_loader(undefined),
    lyn_auth:set_accounts_resolver(undefined),
    lyn_state:delete_global(profiler, last_compile),
    lyn_profiler:clear(),
    lyn_ui_kit:set_fetcher(fun github/1),
    erase(answers),
    erase(said),
    try Fun(lyn_test:new(Dir), Dir)
    after
        [case V of false -> os:unsetenv(N); _ -> os:putenv(N, V) end || {N, V} <- Saved],
        lyn_admin:configure(#{}),
        lyn_ui_kit:set_fetcher(undefined),
        lyn_activity:for_test(false),
        lyn_schedule:clear(),
        lyn_state:clear_global(live_channels),
        lyn_permissions:clear(),
        try lyn_db:close() catch _:_ -> ok end,
        file:del_dir_r(Dir)
    end.

github(Url0) ->
    Url = iolist_to_binary(Url0),
    Component = <<"-component.\nstatus_badge(#{<<\"label\">> := L}) -> <span class=\"badge\">{L}</span>.\n">>,
    Files = #{
        <<"registry.json">> => lyn_json:encode(#{<<"components">> => [
            #{<<"name">> => <<"StatusBadge">>, <<"file">> => <<"status_badge.lyne">>, <<"version">> => <<"1.0.0">>, <<"category">> => <<"Display">>, <<"author">> => <<"someone">>,
              <<"website">> => <<"https://example.com">>, <<"tags">> => [<<"label">>], <<"demo">> => <<"status_badge.demo.lyne">>, <<"docs">> => <<"status_badge.md">>,
              <<"faq">> => <<"status_badge.faq.md">>, <<"image">> => <<"badge.png">>, <<"contributedAt">> => <<"2026-01-01">>}]}),
        <<"status_badge.lyne">> => Component,
        <<"status_badge.md">> => <<"# Badge\n">>,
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
    %% (of the answers to one question, the one that says most goes to the pages)
    Said = case get(said) of undefined -> #{}; S -> S end,
    put(said, maps:update_with({Area, Action}, fun(O) -> case byte_size(lyn_json:encode(O)) > byte_size(lyn_json:encode(Json)) of true -> O; false -> Json end end, Json, Said)),
    Json.

%% A page as it is served, what its API answered and a text that each view has to show
page(C, Area, Says) ->
    #{status := 200, body := Html} = lyn_test:get(C, <<"/_lyn/", Area/binary>>),
    #{<<"html">> => Html, <<"says">> => Says, <<"answers">> => maps:from_list([{Action, Json} || {{A, Action}, Json} <- maps:to_list(get(said)), A =:= Area])}.

open_pages(Dir, Pages) ->
    File = filename:join(Dir, "answers.json"),
    ok = file:write_file(File, lyn_json:encode(Pages)),
    case os:find_executable("node") of
        false ->
            %% (GitHub's CI sets CI: there it has to run)
            ?assertEqual(false, os:getenv("CI")),
            io:format(user, "~nStudio's and the Admin Console's views were NOT opened: node isn't installed~n", []);
        Node ->
            said_well(Node, ["test/pages.mjs", File], "Studio and the Admin Console"),
            smoke(Node, Dir, Pages)
    end,
    Pages.

%% A script of Node's that has nothing to complain about
said_well(Node, Args, What) ->
    Port = erlang:open_port({spawn_executable, Node}, [{args, Args}, exit_status, stderr_to_stdout, binary]),
    {Status, Out} = finished(Port, <<>>),
    [io:format(user, "~n~ts, with these answers:~n~ts~n", [What, Out]) || Status =/= 0],
    ?assertEqual({What, 0}, {What, Status}),
    io:format(user, "~n~ts: ~ts", [What, Out]).

open_smoke(Dir, Pages) ->
    case os:find_executable("node") of
        false -> ?assertEqual(false, os:getenv("CI"));
        Node -> smoke(Node, Dir, Pages)
    end.

%% The contract's own smoke test (test/smoke.js, lyn-php's, unchanged) with the same answers
smoke(Node, Dir, Pages) ->
    File = filename:join(Dir, "smoke.json"),
    ok = file:write_file(File, lyn_json:encode(maps:map(fun(_, #{<<"answers">> := A}) -> A end, Pages))),
    said_well(Node, ["test/smoke.js", File, "priv/ui"], "The smoke test").

finished(Port, Out) ->
    receive
        {Port, {data, D}} -> finished(Port, <<Out/binary, D/binary>>);
        {Port, {exit_status, S}} -> {S, Out}
    after 60000 -> {timeout, Out}
    end.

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
    ?assertEqual(46, map_size(maps:get(<<"studio">>, lyn_contract:load()))),
    ?assertEqual(6, map_size(maps:get(<<"admin">>, lyn_contract:load()))).

%% Cases of test/pages.js that look for the tables, mails, tasks and roles of the app that Lyn for PHP tests them with
-define(OF_ANOTHER_APP, [
    <<"everyStudioView">>, <<"sectionsAPortDoesNotHave">>, <<"adminSaysWhatWentWrong">>,
    <<"roleAndGroupIdsComeBackAsTheyWere">>, <<"membersWhoAreNotListedStay">>,
    <<"pagesOfATable">>, <<"linksAreOnlyWebLinks">>,
    <<"aDemoRunsSomeonesCode">>, <<"activityWithData">>, <<"liveHub">>, <<"runNow">>,
    <<"runNowAndGoingElsewhere">>, <<"runsOfATask">>, <<"aMail">>, <<"aMailThatNeverSettles">>,
    <<"aConnectionThatHangsOrFails">>, <<"thePreviewHasTheFocus">>]).

%% Both sides, and then the keyboard and screen reader tests (test/access.js) with what both answered
both_test_() ->
    {timeout, 180, fun() ->
        Pages = maps:merge(studio_answers(), admin_answers()),
        case os:find_executable("node") of
            false -> ?assertEqual(false, os:getenv("CI"));
            Node ->
                Dir = lyn_test:tmp_dir("access"),
                try
                    File = filename:join(Dir, "answers.json"),
                    ok = filelib:ensure_dir(File),
                    ok = file:write_file(File, lyn_json:encode(Pages)),
                    said_well(Node, ["test/access.mjs", File, "priv/ui"], "The keyboard and screen readers"),
                    page_cases(Node, Dir, maps:map(fun(_, #{<<"answers">> := A}) -> A end, Pages))
                after file:del_dir_r(Dir)
                end
        end
    end}.

%% The checks of the shared pages that every port has (test/pages.js and activity.js, lyn-php's, unchanged), clicked
%% through with this app's answers. test/access.mjs runs the ones of access.js again, with every view of this port.
page_cases(Node, Dir, #{<<"studio">> := Studio} = Answers) ->
    %% They know a library by lyn-php's address and a component by a name that Erlang writes small, and the
    %% first mail is one that stayed in memory
    #{<<"mail">> := #{<<"messages">> := [Mail | Mails]} = Kept, <<"graph">> := #{<<"components">> := Components} = Graph} = Studio,
    [{Other, Library}] = [{K, V} || {<<"ui/remote?", _/binary>> = K, V} <- maps:to_list(Studio)],
    Named = (maps:remove(Other, Studio))#{<<"mail">> := Kept#{<<"messages">> := [Mail#{<<"transport">> := <<"memory">>} | Mails]},
                    <<"ui/remote?repo=lynjsx/php-components&branch=main">> => Library,
                    <<"graph">> := Graph#{<<"components">> := [case C of #{<<"name">> := <<"card">>} -> C#{<<"name">> := <<"Card">>}; _ -> C end || C <- Components]}},
    File = filename:join(Dir, "cases.json"),
    %% (where they don't say which of several answers they want, they take the first one: the same in every Erlang)
    Sorted = fun(Actions) -> [${, lists:join($,, [[lyn_json:encode(A), $:, lyn_json:encode(V)] || {A, V} <- lists:sort(maps:to_list(Actions))]), $}] end,
    ok = file:write_file(File, ["{\"studio\":", Sorted(Named), ",\"admin\":", Sorted(maps:get(<<"admin">>, Answers)), $}]),
    Port = erlang:open_port({spawn_executable, Node}, [{args, ["test/pages.js", "priv/ui", File]}, exit_status, binary]),
    {_, Out} = finished(Port, <<>>),
    Cases = [lyn_json:decode(L) || L <- binary:split(Out, <<"\n">>, [global]), L =/= <<>>],
    ?assert(length(Cases) > 70),
    ?assertEqual([], [{N, maps:get(<<"message">>, Case, null)} || #{<<"name">> := N, <<"ok">> := false} = Case <- Cases, not lists:member(N, ?OF_ANOTHER_APP)]).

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
        _ = lyn_db:execute(<<"INSERT INTO users VALUES (1, 'Al', 'al@example.com', 'h', 'admin'), (9007199254740993, 'Big', NULL, NULL, NULL), (3, ?, NULL, NULL, NULL)">>, [?EVIL]),
        _ = lyn_db:execute(<<"INSERT INTO notes (title, big, data) VALUES ('a', 9007199254740993, x'00ff'), ('b', 5, NULL), (?, 6, NULL)">>, [?EVIL]),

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
        ?assertMatch(#{<<"pagesCount">> := 2, <<"endpointsCount">> := 4, <<"recentRequests">> := 4, <<"recentErrors">> := 1, <<"env">> := [_, _]}, O),
        [?assertEqual({K, true}, {K, is_integer(maps:get(K, O))}) || K <- [<<"componentsCount">>, <<"tablesCount">>]],
        studio(C, <<"routes">>),
        studio(C, <<"graph">>),
        #{<<"services">> := [_ | _]} = studio(C, <<"services">>),
        #{<<"routes">> := [_ | _]} = studio(C, <<"middlewares">>),
        #{<<"accounts">> := [#{<<"id">> := 1}, #{<<"id">> := 3}, #{<<"id">> := <<"9007199254740993">>}]} = studio(C, <<"impersonation">>),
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

        %% Activity: channels, a task that failed once, one with a bad expression, and mails
        lyn_live:allow_channel(<<"orders:*">>, fun(_, _) -> true end),
        #{<<"registered">> := true} = studio(C, <<"live/send">>, #{<<"channel">> => <<"orders:7">>, <<"payload">> => <<"{\"title\": \"", ?EVIL/binary, "\"}">>}),
        #{<<"transport">> := <<"memory">>, <<"channels">> := [#{<<"name">> := <<"orders:*">>, <<"pattern">> := true} | _], <<"events">> := [_ | _]} = studio(C, <<"live">>),
        lyn_activity:for_test(true),
        lyn_activity:keep_in(maps:get(config, maps:get(project, C))),
        #{<<"messages">> := []} = studio(C, <<"mail">>),
        {ok, logged} = lyn_mail:send(#{<<"to">> => <<"al@example.com">>, <<"subject">> => ?EVIL, <<"text">> => <<"Hello">>, <<"html">> => <<"<p>Hello</p>">>}, #{}),
        {error, _} = lyn_mail:send(#{<<"to">> => <<"al@example.com">>, <<"subject">> => <<"Not sent">>, <<"text">> => <<"x">>},
                                   #{<<"driver">> => <<"smtp">>, <<"host">> => <<"127.0.0.1">>, <<"port">> => 1, <<"tls">> => <<"none">>}),
        #{<<"messages">> := [#{<<"id">> := Failure, <<"status">> := <<"failed">>}, #{<<"id">> := Logged, <<"status">> := <<"logged">>}]} = studio(C, <<"mail">>),
        #{<<"headers">> := [_ | _]} = studio(C, <<"mail/message?id=", Failure/binary>>),
        studio(C, <<"mail/message?id=", Logged/binary>>),
        lyn_schedule:clear(),
        lyn_schedule:register(<<"contract:nightly">>, <<"0 3 * * *">>, fun() -> error(on_purpose) end, #{description => ?EVIL}),
        lyn_schedule:register(<<"contract:never">>, <<"every night">>, fun() -> ok end),
        #{<<"tasks">> := [#{<<"lastRun">> := null}, #{<<"problem">> := <<_, _/binary>>, <<"nextRun">> := null}]} = studio(C, <<"schedules">>),
        {failed, _, _} = lyn_schedule:run_now(<<"contract:nightly">>),
        #{<<"tasks">> := [#{<<"lastRun">> := #{<<"status">> := <<"failed">>}} | _]} = studio(C, <<"schedules">>),
        %% (a task of this test isn't in the app that the other Erlang loads: lyn_run_now_tests has one that is)
        #{<<"ok">> := false, <<"status">> := <<"failed">>} = studio(C, <<"schedules/run">>, #{<<"id">> => <<"contract:nightly">>}),
        #{<<"ok">> := true} = studio(C, <<"mail/clear">>, #{}),
        #{<<"messages">> := []} = studio(C, <<"mail">>),
        studio(C, <<"db/connections">>),

        %% The UI kit
        Q = <<"&repo=someone/kit&branch=main">>,
        #{<<"items">> := [_]} = studio(C, <<"ui/remote?repo=someone/kit&branch=main">>),
        [#{<<"kind">> := Kind} = studio(C, <<"ui/remote/preview?file=", F/binary, Q/binary>>) || {F, Kind} <- [{<<"status_badge.lyne">>, <<"lyn">>}, {<<"status_badge.md">>, <<"markdown">>}, {<<"kit.lyn-ui.json">>, <<"bundle">>}]],
        studio(C, <<"ui/remote/install">>, #{<<"file">> => <<"status_badge.lyne">>, <<"repo">> => <<"someone/kit">>, <<"branch">> => <<"main">>}),
        #{<<"items">> := [#{<<"installed">> := true}]} = studio(C, <<"ui/remote?repo=someone/kit&branch=main">>),
        #{<<"catalog">> := [_ | _], <<"tables">> := [_ | _], <<"files">> := [_ | _]} = studio(C, <<"ui/catalog">>),
        studio(C, <<"ui/add">>, #{<<"name">> => <<"Pagination">>}),
        studio(C, <<"ui/crud">>, #{<<"model">> => <<"Book">>, <<"fields">> => <<"title:string">>}),
        #{<<"bundle">> := Bundle} = studio(C, <<"ui/export">>, #{<<"file">> => <<"ui/pages/index.lyne">>, <<"name">> => <<"Front">>, <<"tags">> => <<"a, b">>, <<"author">> => <<"me">>}),
        ?assertMatch(#{<<"requires">> := [_ | _], <<"tags">> := [_ | _]}, Bundle),
        #{<<"bundle">> := Card} = studio(C, <<"ui/export">>, #{<<"file">> => <<"ui/components/shop.lyne">>}),
        studio(C, <<"ui/install">>, #{<<"bundle">> => lyn_json:encode(Card#{<<"name">> => <<"copied">>}), <<"force">> => true}),
        #{<<"problems">> := [_ | _]} = studio(C, <<"diagnostics">>),
        #{<<"checked">> := [#{<<"errors">> := 1}, #{<<"errors">> := 0} | _]} = studio(C, <<"diagnostics">>),
        studio(C, <<"profiler/clear">>, #{}),

        %% Every field of the contract was there with a value in it, apart from these
        Unseen = [U || U <- unseen(<<"studio">>), not lists:any(fun(Not) -> string:prefix(U, Not) =/= nomatch end, [<<"workflows">>, <<"traces">>])],
        ?assertEqual([], Unseen -- [
            <<"live.error">>,                                  %% (this process's own hub is always there)
            <<"live.events[].event">>,                         %% (an event has no name here)
            <<"schedules/run.durationMs">>,                    %% (a task that ran: lyn_run_now_tests)
            <<"mail/message.replyTo">>,                        %% (a mail has none of these here)
            <<"mail/message.attachments[].name">>, <<"mail/message.attachments[].type">>, <<"mail/message.attachments[].bytes">>,
            <<"diagnostics.problems[].severity">>,             %% (all are errors)
            <<"db/tables.tables[].error">>,                    %% (a table that can't be read: lyn_studio_edge_tests)
            <<"cache.error">>,                                 %% (a store that can't be reached: there too)
            <<"queue.jobs[].reservedBy">>,                     %% (a worker has no name here: always null)
            <<"queue.progress[].result">>,                     %% (a job's result isn't kept)
            <<"impersonation/stop.impersonatorId">>,           %% (nobody any more)
            <<"overview.phpVersion">>,                         %% (lyn-php's own, as are these)
            <<"routes.endpoints[].params[].byRef">>, <<"routes.endpoints[].params[].nullable">>, <<"routes.endpoints[].params[].variadic">>
        ]),
        open_pages(Dir, #{<<"studio">> => page(C, <<"studio">>, #{
            <<"overview/summary">> => <<"sqlite (4 tables)">>, <<"overview/env">> => <<"CONTRACT_TOKEN">>, <<"overview/cache">> => <<"contract:a">>,
            <<"routes/pages">> => <<"/staff/:id">>, <<"routes/endpoints">> => <<"/api/items/:id">>, <<"routes/rpc">> => <<"hello">>, <<"routes/services">> => <<"billing">>,
            <<"auth/impersonation">> => ?EVIL, <<"auth/matrix">> => <<"/staff/:id">>, <<"auth/builtin">> => <<"-permission">>,
            <<"db/tables">> => <<"notes">>, <<"db/table:notes">> => ?EVIL, <<"db/migrations">> => <<"create_notes">>, <<"db/queue">> => <<"c_fails">>,
            <<"activity/live">> => ?EVIL, <<"activity/schedules">> => <<"contract:nightly">>, <<"activity/mail">> => ?EVIL,
            <<"ui/catalog">> => <<"Pagination">>, <<"ui/remote">> => <<"StatusBadge">>, <<"ui/export">> => <<"shop.lyne">>,
            <<"profiler/all">> => <<"/api/items/5">>, <<"diagnostics">> => <<"broken.lyne">>
        })})
    end).

admin_answers() ->
    with_app(files(), fun(C0, Dir) ->
        {ok, _} = lyn_db:connect(filename:join(Dir, "database/app.sqlite")),
        ok = lyn_db:exec_raw(<<"CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, password_hash TEXT, role TEXT)">>),
        _ = lyn_db:execute(<<"INSERT INTO users VALUES (1, 'Al', 'al@example.com', 'h', 'admin'), (9007199254740993, NULL, NULL, NULL, NULL), (3, ?, NULL, NULL, NULL)">>, [?EVIL]),
        lyn_permissions:define(<<"reports.view">>, #{label => <<"View reports ", ?EVIL/binary>>, description => <<"See them">>}),
        lyn_admin:register(<<"rebuild">>, fun() -> #{<<"ok">> => true} end, #{title => "Rebuild the index", group => "Maintenance"}),
        lyn_admin:register(<<"contract-item">>, fun(_) -> ok end, #{title => "Registered", fields => [{"a", #{}}]}),
        C = maps:get(client, lyn_test:post_json(C0, <<"/_lyn/admin/api/dev-login">>, #{<<"id">> => 1}, #{headers => #{<<"x-lyn-admin">> => <<"1">>}})),
        admin(C, <<"rbac/permissions">>, #{<<"key">> => <<"custom.key">>, <<"label">> => <<"Custom">>}),
        #{<<"role">> := #{<<"id">> := Role}} = admin(C, <<"rbac/roles">>, #{<<"name">> => <<"Editor">>, <<"permissions">> => [<<"custom.key">>, <<"cards.view">>], <<"description">> => <<"d">>}),
        admin(C, <<"rbac/groups">>, #{<<"name">> => <<"Staff ", ?EVIL/binary>>, <<"roleIds">> => [Role], <<"memberIds">> => [1, <<"9007199254740993">>]}),
        #{<<"role">> := #{<<"groupIds">> := [_]}} = admin(C, <<"rbac/roles">>, #{<<"id">> => Role, <<"name">> => <<"Editor">>, <<"permissions">> => [<<"cards.view">>]}),
        admin(C, <<"schema">>),
        #{<<"roles">> := [#{<<"id">> := R1, <<"groupCount">> := 1}], <<"groups">> := [#{<<"id">> := G1}]} = admin(C, <<"rbac">>),
        admin(C, <<"rbac/inspect?userId=1&check=cards.view">>),
        admin(C, <<"rbac/inspect?userId=9007199254740993">>),
        ?assertEqual([], unseen(<<"admin">>) -- [<<"schema.phpVersion">>, <<"schema.items[].params[].phpType">>,
                                                 <<"rbac/roles.deleted">>, <<"rbac/groups.deleted">>, <<"rbac/permissions.deleted">>]),
        #{<<"items">> := Items} = admin(C, <<"schema">>),
        [Counts] = [maps:get(<<"id">>, I) || #{<<"title">> := <<"Counts">>} = I <- Items],
        %% (these two aren't in the contract's shapes)
        #{json := #{<<"ok">> := true} = Ran} = lyn_test:post_json(C, <<"/_lyn/admin/api/invoke">>, #{<<"id">> => Counts, <<"args">> => []}, #{headers => #{<<"x-lyn-admin">> => <<"1">>}}),
        #{json := #{<<"sections">> := [_ | _]} = Docs} = lyn_test:get(C, <<"/_lyn/admin/api/docs">>, #{headers => #{<<"x-lyn-admin">> => <<"1">>}}),
        put(said, maps:merge(get(said), #{{<<"admin">>, <<"docs">>} => Docs, {<<"admin">>, <<"invoke">>} => Ran})),
        Opened = open_pages(Dir, #{<<"admin">> => page(C, <<"admin">>, #{
            <<"overview">> => <<"Counts">>, <<"notes">> => <<"Counts">>, <<"rbac/roles">> => <<"Editor">>, <<"rbac/groups">> => <<"Staff ", ?EVIL/binary>>,
            <<"rbac/permissions">> => <<"reports.view">>, <<"rbac/inspect">> => <<"al@example.com">>
        })}),
        #{<<"deleted">> := true} = admin(C, <<"rbac/groups">>, {delete, #{<<"id">> => G1}}),
        #{<<"deleted">> := true} = admin(C, <<"rbac/roles">>, {delete, #{<<"id">> => R1}}),
        #{<<"deleted">> := true} = admin(C, <<"rbac/permissions">>, {delete, #{<<"key">> => <<"custom.key">>}}),
        lyn_admin:unregister(<<"contract-item">>),
        lyn_admin:unregister(<<"rebuild">>),
        Opened
    end).

%% Nothing there: no database, queue, cache entries, .env, pages, components
nothing_there_test_() -> {timeout, 60, fun nothing_there/0}.
nothing_there() ->
    with_app(#{"lyn.json" => <<"{}">>}, fun(C, Dir) ->
        [studio(C, A) || A <- [<<"overview">>, <<"routes">>, <<"graph">>, <<"services">>, <<"middlewares">>, <<"impersonation">>, <<"db/tables">>, <<"migrations">>,
                               <<"queue">>, <<"cache">>, <<"profiler">>, <<"ui/catalog">>, <<"diagnostics">>, <<"live">>, <<"schedules">>, <<"mail">>, <<"db/connections">>]],
        ?assertMatch(#{<<"connected">> := false, <<"stats">> := null}, studio(C, <<"queue">>)),
        ?assertMatch(#{<<"connected">> := false, <<"tables">> := []}, studio(C, <<"db/tables">>)),
        ?assertMatch(#{<<"dbConnected">> := false, <<"dbDriver">> := null, <<"env">> := []}, studio(C, <<"overview">>)),
        admin(C, <<"schema">>),
        ?assertMatch(#{<<"dbAvailable">> := false}, admin(C, <<"rbac">>)),
        %% The pages of an app with nothing in it
        #{<<"commit">> := Commit} = studio(C, <<"ui/remote?repo=lynjsx/erlang-components&branch=main">>),
        studio(C, <<"ui/remote/preview?file=status_badge.lyne&repo=lynjsx/erlang-components&branch=", Commit/binary>>),
        #{json := Docs} = lyn_test:get(C, <<"/_lyn/admin/api/docs">>, #{headers => #{<<"x-lyn-admin">> => <<"1">>}}),
        put(said, maps:merge(get(said), #{{<<"admin">>, <<"docs">>} => Docs})),
        open_smoke(Dir, #{A => #{<<"answers">> => maps:from_list([{Action, Json} || {{A1, Action}, Json} <- maps:to_list(get(said)), A1 =:= A])}
                          || A <- [<<"studio">>, <<"admin">>]}),
        %% Looking didn't make anything
        ?assertEqual([], filelib:wildcard("**/*.sqlite", Dir)),
        ?assertNot(filelib:is_dir(filename:join(Dir, "database")))
    end).
