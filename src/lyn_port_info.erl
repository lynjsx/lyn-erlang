-module(lyn_port_info).

%% What Studio's and the Admin Console's pages show that differs between Lyn ports: the framework's name, language and
%% file extension, the sections this port has, and the texts and code samples in Erlang. The pages themselves
%% (priv/ui/*) are the same files in every port; see docs/studio-api.md.
%%
%% Texts are trusted HTML written here (never user data): the pages put them in as they are.

-include("lyn.hrl").

-export([framework/1, studio_features/1, admin_features/0, studio_text/0, admin_text/0, admin_docs/0,
         components_repo/0, ui_file/1, page/2, fill/2, script_json/1]).

-define(COMPONENTS_REPO, <<"lynjsx/erlang-components">>).

%% (no mail is kept in production)
studio_features(Cfg) ->
    Kept = [<<"activity.mail">> || not lyn_config:is_prod(Cfg)],
    [<<"overview.summary">>, <<"overview.env">>, <<"overview.cache">>,
     <<"routes.pages">>, <<"routes.endpoints">>, <<"routes.rpc">>, <<"routes.services">>, <<"routes.playground">>,
     <<"graph">>,
     <<"auth.impersonation">>, <<"auth.matrix">>, <<"auth.global">>, <<"auth.builtin">>,
     <<"db.tables">>, <<"db.sql">>, <<"db.migrations">>, <<"db.queue">>, <<"db.connections">>,
     <<"activity.live">>, <<"activity.schedules">>] ++ Kept ++ [
     <<"ui.catalog">>, <<"ui.remote">>, <<"ui.crud">>, <<"ui.export">>, <<"ui.install">>,
     <<"profiler">>,
     <<"diagnostics">>, <<"diagnostics.files">>].

admin_features() ->
    [<<"groups">>, <<"login">>, <<"devLogin">>, <<"rbac">>, <<"rbac.inspect">>, <<"docs">>, <<"csv.import">>, <<"csv.export">>].

components_repo() -> ?COMPONENTS_REPO.

framework(#lyn_config{extension = Ext}) ->
    #{
        <<"name">> => <<"Lyn Erlang">>,
        <<"id">> => <<"lyn-erlang">>,
        <<"lang">> => <<"erlang">>,
        <<"version">> => ?LYN_VERSION,
        <<"fileExt">> => <<$., Ext/binary>>,
        <<"runtime">> => <<"Erlang/OTP">>,
        <<"runtimeVersion">> => list_to_binary(erlang:system_info(otp_release)),
        <<"componentsRepo">> => ?COMPONENTS_REPO,
        <<"keywords">> => [<<"lyne">>, <<"erlang">>, <<"rebar3">>, <<"fun">>, <<"end">>, <<"case">>, <<"of">>,
                           <<"when">>, <<"receive">>, <<"after">>, <<"begin">>, <<"module">>, <<"export">>,
                           <<"andalso">>, <<"orelse">>, <<"undefined">>, <<"ok">>]
    }.

studio_text() ->
    #{
        <<"envEmpty">> => <<"No variables were loaded from the project's <code>.env</code> file">>,
        <<"cacheEmpty">> => <<"Nothing is cached. Keep a slow result with <code>lyn_cache:remember(Key, Seconds, Fun)</code>.">>,
        <<"servicesEmpty">> => <<"No remote microservices registered. Call <code>lyn_service:register(&lt;&lt;\"billing\"&gt;&gt;, &lt;&lt;\"http://.../_lyn/rpc\"&gt;&gt;)</code> in <code>app/bootstrap.erl</code>, or list them under <code>\"services\"</code> in lyn.json.">>,
        <<"rpcPlaceholder">> => <<"Server function name (e.g. todos:save)">>,
        <<"middlewareEmpty">> => <<"No global middlewares. Add them with <code>lyn_pipeline</code> functions under <code>\"middlewares\"</code> in the config (<code>#lyn_config{middlewares = [...]}</code>).">>,
        <<"accountsEmpty">> => <<"No accounts discovered. Connect a database with a <code>users</code> table, or call <code>lyn_auth:set_accounts_resolver(fun(Limit) -&gt; [...] end)</code> in <code>app/bootstrap.erl</code>.">>,
        <<"dbNotConnected">> => <<"No database connected. Call <code>lyn_db:connect(&lt;&lt;\"database/app.sqlite\"&gt;&gt;)</code> in <code>app/bootstrap.erl</code>, or set <code>\"database\"</code> in lyn.json.">>,
        <<"queueEmpty">> => <<"No active or delayed jobs in queue. Dispatch jobs with <code>lyn_queue:enqueue(&lt;&lt;\"job_name\"&gt;&gt;, #{...})</code>.">>,
        <<"queueProgressEmpty">> => <<"No tracked progress yet. Call <code>lyn_queue:progress(JobId, Percent, Message)</code> inside a job handler.">>,
        <<"liveEmpty">> => <<"No channel yet: the app opened none, nothing was published, and nobody listens. <code>live(...)</code> in a page follows the tables it reads by itself; open one for clients of your own with <code>lyn_live:allow_channel(&lt;&lt;\"orders:*\"&gt;&gt;, fun(User, _Channel) -&gt; User =/= undefined end)</code> in <code>app/bootstrap.erl</code>.">>,
        <<"liveEventsEmpty">> => <<"No event yet. Publish one with <code>lyn_live:publish(&lt;&lt;\"orders\"&gt;&gt;, #{&lt;&lt;\"id\"&gt;&gt; =&gt; 1})</code>, or with the form above.">>,
        <<"schedulesEmpty">> => <<"No scheduled tasks. Register one with <code>lyn_schedule:register(&lt;&lt;\"clean-up\"&gt;&gt;, &lt;&lt;\"0 3 * * *\"&gt;&gt;, fun() -&gt; ok end)</code> in <code>app/bootstrap.erl</code>, and run them with <code>lyne schedule:work</code>.">>,
        <<"schedulesNote">> => <<"Tasks run while <code>lyne schedule:work</code> runs, or once from cron with <code>lyne schedule:run</code>, one after the other. Times are UTC. The lock against overlapping is in the app's database, so it holds for every process that uses that. Run now starts the app in a process of its own.">>,
        <<"mailEmpty">> => <<"No mail in the last 24 hours. Send one with <code>lyn_mail:send(#{to =&gt; &lt;&lt;\"ann@example.com\"&gt;&gt;, subject =&gt; &lt;&lt;\"Hello\"&gt;&gt;, text =&gt; &lt;&lt;\"Hi\"&gt;&gt;})</code>; without <code>\"mail\"</code> in lyn.json it stays in memory.">>,
        <<"crudAuthLabel">> => <<"Protect with <code>-auth(true)</code>">>,
        <<"bundlePlaceholder">> => <<"{\"schema\":\"lyn-ui/v1\",\"name\":\"my_card\",\"source\":\"-component.\\nmy_card(Props) -> ...\"}">>
    }.

admin_text() ->
    #{
        <<"emptyTitle">> => <<"Quickstart — Mark Endpoints &amp; Functions with -admin(...)"/utf8>>,
        <<"emptyIntro">> => <<"No admin endpoints or functions were discovered yet. Add <code>-admin(#{...})</code> before any <code>-route</code> endpoint, <code>-rpc</code> function, or plain function in a <code>.lyne</code> file (or create routes under <code>/api/admin/*</code>):">>,
        <<"emptyCode">> =>
            <<"-module(users_admin).\n"
              "\n"
              "-route({get, \"/api/admin/users\"}).\n"
              "-admin(#{group => \"Users\", type => table, title => \"All Users\"}).\n"
              "list_admin_users() ->\n"
              "    #{<<\"items\">> => lyn_db:query(<<\"SELECT id, name, email, role FROM users\">>)}.\n"
              "\n"
              "-admin(#{group => \"Users\", type => import, title => \"Import Users CSV\",\n"
              "         columns => [<<\"name\">>, <<\"email\">>, <<\"role\">>]}).\n"
              "import_admin_users(Rows) when is_list(Rows) ->\n"
              "    lists:foreach(fun(Row) -> lyn_query:insert(lyn_query:from(<<\"users\">>), Row) end, Rows),\n"
              "    #{<<\"imported\">> => length(Rows)}.\n">>,
        <<"discoveryAttribute">> => <<"-admin(...)">>,
        <<"discoveryRegistered">> => <<"lyn_admin:register()">>,
        <<"groupSnippet">> =>
            <<"%% app/bootstrap.erl — Tab configuration for \"{name}\"\n"
              "lyn_admin:group({nameJson}, #{icon => {iconJson}, order => {order}, description => {descriptionJson}}),\n"
              "\n"
              "%% Add another endpoint or admin-only function to this tab (in a .lyne file):\n"
              "-route({get, \"/api/admin/{slug}/example\"}).\n"
              "-admin(#{group => {nameJson}, type => table, title => \"New Panel\", order => {nextOrder}}).\n"
              "example_{slugIdent}() -> #{<<\"items\">> => []}.\n"/utf8>>,
        <<"permissionAttr">> => <<"-permission(...)">>,
        <<"rbacDbWarn">> => <<"<strong>Database not connected:</strong> Discovered Permission Objects from <code>.lyne</code> files are shown read-only. Connect a database with <code>lyn_db:connect/1</code> (or <code>\"database\"</code> in lyn.json) to create Roles and User Groups.">>,
        <<"rbacNoPermissions">> => <<"No permission objects match. Add <code>&lt;div permission=\"key\"&gt;</code> or <code>is_allowed(&lt;&lt;\"key\"&gt;&gt;)</code> in a <code>.lyne</code> component, <code>-permission(&lt;&lt;\"key\"&gt;&gt;)</code> before a function, or define a custom permission object in the Permission Objects tab.">>
    }.

admin_docs() ->
    case ui_path("admin-docs.json") of
        {ok, F} ->
            {ok, Bin} = file:read_file(F),
            case lyn_json:decode_safe(Bin) of
                {ok, #{<<"sections">> := _} = D} -> D;
                _ -> #{<<"sections">> => []}
            end;
        error -> #{<<"sections">> => []}
    end.

ui_path("admin-docs.json") -> lyn_package:file(["priv", "admin-docs.json"]);
ui_path(Name) -> lyn_package:file(["priv", "ui", Name]).

%% One of the shared files, as UTF-8 bytes (read at run time, never through an Erlang string literal)
ui_file(Name) ->
    case ui_path(Name) of
        {ok, F} -> {ok, Bin} = file:read_file(F), Bin;
        error -> error({missing_ui_file, Name})
    end.

%% A shared page with its placeholders filled in one pass: every `__NAME__` the map names is replaced as it is met,
%% so a value holding another placeholder's name stays as it is (docs/studio-api.md)
page(Name, Vars) ->
    fill(ui_file(Name), Vars).

fill(Bin, Vars) ->
    Keys = maps:keys(Vars),
    iolist_to_binary(fill(Bin, Keys, Vars, [])).

fill(Bin, Keys, Vars, Acc) ->
    case binary:match(Bin, Keys) of
        nomatch -> lists:reverse([Bin | Acc]);
        {Pos, Len} ->
            <<Before:Pos/binary, Key:Len/binary, Rest/binary>> = Bin,
            fill(Rest, Keys, Vars, [maps:get(Key, Vars), Before | Acc])
    end.

%% JSON that can stand inside a <script>: <, >, &, ' and " (inside strings) as \u003C, \u003E, \u0026, \u0027 and
%% \u0022; / stays as it is (docs/studio-api.md, __BASE_JSON__ and __LOGIN_JSON__)
script_json(Term) ->
    iolist_to_binary(safe(lyn_json:encode(Term), [])).

safe(<<>>, Acc) -> lists:reverse(Acc);
safe(<<"\\", "\"", Rest/binary>>, Acc) -> safe(Rest, [<<"\\u0022">> | Acc]);
safe(<<"\\", C, Rest/binary>>, Acc) -> safe(Rest, [<<"\\", C>> | Acc]);
safe(<<"<", Rest/binary>>, Acc) -> safe(Rest, [<<"\\u003C">> | Acc]);
safe(<<">", Rest/binary>>, Acc) -> safe(Rest, [<<"\\u003E">> | Acc]);
safe(<<"&", Rest/binary>>, Acc) -> safe(Rest, [<<"\\u0026">> | Acc]);
safe(<<"'", Rest/binary>>, Acc) -> safe(Rest, [<<"\\u0027">> | Acc]);
safe(<<C, Rest/binary>>, Acc) -> safe(Rest, [C | Acc]).
