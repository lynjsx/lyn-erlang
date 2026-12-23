-module(lyn_parity_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").
-compile(nowarn_update_literal).

%% Studio and the Admin Console are the same pages and the same API in every Lyn port (docs/studio-api.md), and
%% every port has the same project layout (docs/project-structure.md). These tests hold lyn-erlang to that.

%% lyn-php's shared files (src/Dev/ui), as SHA-256. Copy them again from lyn-php when they change; never edit them here.
-define(SHARED, [
    {"studio.html", "1af507295f019ce5d2013dccbcea52c4df0565350ab44c1b7bfd67b395355c7c"},
    {"studio-graph.js", "7fa92d536a4584e9d39c6a51505d993c2cf44e47338fc7f1133c532c4e035125"},
    {"admin.html", "f9b534977f4673dbffa9e72bfd425f4fba7b3fb0e84acf7d586c30bf368269ec"},
    {"admin-login.html", "5220f7b6c6574481085bf999c6433bf12d7172de22af5c00d9eecd8f4c4ddc14"},
    {"admin-forbidden.html", "0bed1b8ecdfe8ff33415ce8d042afc007ca486075eadeed1a5bd02b8ab32e16a"}
]).

-define(STUDIO, #{<<"x-lyn-studio">> => <<"1">>}).
-define(ADMIN, #{<<"x-lyn-admin">> => <<"1">>}).

%% ---------------------------------------------------------------------------------------------
%% The app

app_files() ->
    #{
        "lyn.json" => <<"{\"name\": \"Parity Shop\", \"sources\": [\"ui\"], \"pages\": \"ui/pages\", \"components\": \"ui/components\","
                        " \"database\": \"database/app.sqlite\", \"migrations\": \"database/migrations\"}">>,
        "database/migrations/20260101000000_create_notes.sql" =>
            <<"CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT, password_hash TEXT);\n-- down\nDROP TABLE notes;\n">>,
        "ui/pages/index.lyne" => <<"
-module(par_index).
-page(\"/\").
index() ->
    <main><Card title=\"Hi\" /></main>.
">>,
        "ui/components/card.lyne" => <<"
-module(par_card).
-component.
card(#{<<\"title\">> := T}) ->
    <div class=\"card\">{T}</div>.
">>,
        "ui/api/admin_tools.lyne" => <<"
-module(par_admin_tools).

%% Counts the notes
-admin(#{title => <<\"Note count\">>, group => <<\"Notes\">>, type => <<\"stats\">>}).
note_count() -> #{<<\"notes\">> => 3}.

-admin(#{title => <<\"Add\">>, group => <<\"Notes\">>, type => <<\"form\">>}).
add(Title, Pinned) when is_binary(Title), is_boolean(Pinned) -> #{<<\"title\">> => Title, <<\"pinned\">> => Pinned}.

-rpc.
public_hello(Name) -> <<\"hello \", Name/binary>>.

-route({get, \"/api/admin/notes/:id\"}).
note(P) -> #{<<\"id\">> => maps:get(<<\"id\">>, P, null)}.

-admin(#{title => <<\"Secret\">>}).
-permission(<<\"notes.secret\">>).
secret() -> <<\"secret\">>.

helper() -> <<\"not listed\">>.
">>
    }.

with_app(Fun) -> with_app(app_files(), Fun).
with_app(Files, Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    Dir = lyn_test:tmp_dir("parity"),
    maps:foreach(fun(F, Text) ->
        Path = filename:join(Dir, F),
        ok = filelib:ensure_dir(Path),
        ok = file:write_file(Path, Text)
    end, Files),
    Saved = [{N, os:getenv(N)} || N <- ["LYN_ENV", "LYN_ADMIN_PASSWORD", "LYN_ADMIN_PASSWORD_HASH", "LYN_ADMIN_EMAIL", "LYN_ADMIN_USER"]],
    [os:unsetenv(N) || {N, _} <- Saved],
    lyn_admin:configure(#{}),
    lyn_studio:configure(#{}),
    try
        Client = lyn_test:new(Dir),
        {ok, _} = lyn_db:connect(filename:join(Dir, "database/app.sqlite")),
        Fun(Client, Dir)
    after
        [case V of false -> os:unsetenv(N); _ -> os:putenv(N, V) end || {N, V} <- Saved],
        lyn_admin:configure(#{}),
        lyn_studio:configure(#{}),
        lyn_rate_limit:reset(<<"lyn_admin_login:127.0.0.1">>),
        %% The next tests start without this app's database (and its users table)
        try lyn_db:close() catch _:_ -> ok end,
        file:del_dir_r(Dir)
    end.

status(R) -> maps:get(status, R).
json(R) -> maps:get(json, R).
header(R, H) -> maps:get(H, maps:get(headers, R), undefined).

sget(C, Action) -> sget(C, Action, #{}).
sget(C, Action, Headers) -> lyn_test:get(C, <<"/_lyn/studio/api/", Action/binary>>, #{headers => Headers}).
spost(C, Action, Body) -> spost(C, Action, Body, ?STUDIO).
spost(C, Action, Body, Headers) -> lyn_test:post_json(C, <<"/_lyn/studio/api/", Action/binary>>, Body, #{headers => Headers}).

aget(C, Action) -> lyn_test:get(C, <<"/_lyn/admin/api/", Action/binary>>, #{headers => ?ADMIN}).
apost(C, Action, Body) -> lyn_test:post_json(C, <<"/_lyn/admin/api/", Action/binary>>, Body, #{headers => ?ADMIN}).
adelete(C, Action, Body) ->
    lyn_test:dispatch(C, <<"DELETE">>, <<"/_lyn/admin/api/", Action/binary>>, lyn_json:encode(Body),
                      #{headers => ?ADMIN#{<<"content-type">> => <<"application/json">>}}).

keys(Keys, Map) ->
    [?assertEqual({K, true}, {K, maps:is_key(K, Map)}) || K <- Keys],
    ok.

%% The literal parts of a shared file, in order: a served page is the file with only its placeholders filled in
same_apart_from_placeholders(File, Served) ->
    Parts = re:split(lyn_port_info:ui_file(File), <<"__[A-Z_]+__">>, [{return, binary}]),
    [First | _] = Parts,
    ?assertEqual(First, binary:part(Served, 0, byte_size(First))),
    Last = lists:last(Parts),
    ?assertEqual(Last, binary:part(Served, byte_size(Served) - byte_size(Last), byte_size(Last))),
    lists:foldl(fun(P, Pos) ->
        case binary:match(Served, P, [{scope, {Pos, byte_size(Served) - Pos}}]) of
            {At, Len} -> At + Len;
            nomatch -> ?assertEqual({missing, P}, found)
        end
    end, 0, Parts),
    ok.

%% ---------------------------------------------------------------------------------------------
%% The shared files

shared_files_are_lyn_phps_test() ->
    [?assertEqual({F, list_to_binary(Hash)}, {F, binary:encode_hex(crypto:hash(sha256, lyn_port_info:ui_file(F)), lowercase)})
     || {F, Hash} <- ?SHARED].

served_pages_are_the_files_test() ->
    with_app(fun(C, _) ->
        Studio = lyn_test:get(C, <<"/_lyn/studio">>),
        ?assertEqual(200, status(Studio)),
        same_apart_from_placeholders("studio.html", maps:get(body, Studio)),
        %% The graph script goes in as it is, and the text outside ASCII arrives as UTF-8
        ?assertNotEqual(nomatch, binary:match(maps:get(body, Studio), lyn_port_info:ui_file("studio-graph.js"))),
        [?assertNotEqual({Ch, nomatch}, {Ch, binary:match(maps:get(body, Studio), Ch)}) || Ch <- [<<"←"/utf8>>, <<"—"/utf8>>, <<"☰"/utf8>>, <<"…"/utf8>>]],
        ?assertEqual(<<"text/html; charset=utf-8">>, header(Studio, <<"content-type">>)),
        [?assertEqual({H, V}, {H, header(Studio, H)}) || {H, V} <- [{<<"cache-control">>, <<"no-store">>}, {<<"x-content-type-options">>, <<"nosniff">>},
                                                              {<<"x-frame-options">>, <<"DENY">>}, {<<"referrer-policy">>, <<"no-referrer">>}]],

        Admin = lyn_test:get(C, <<"/_lyn/admin">>),
        ?assertEqual(200, status(Admin)),
        same_apart_from_placeholders("admin.html", maps:get(body, Admin)),
        ?assertNotEqual(nomatch, binary:match(maps:get(body, Admin), <<"Parity Shop Admin — Application Admin Console"/utf8>>)),
        ?assertNotEqual(nomatch, binary:match(maps:get(body, Admin), <<"\"/_lyn/admin\"">>)),

        Login = lyn_test:get(C, <<"/_lyn/admin/login">>),
        ?assertEqual(200, status(Login)),
        same_apart_from_placeholders("admin-login.html", maps:get(body, Login)),
        ?assertNotEqual(nomatch, binary:match(maps:get(body, Login), <<"Sign In — Parity Shop Admin"/utf8>>)),

        lyn_admin:configure(#{guard => fun(_) -> false end}),
        Forbidden = lyn_test:get(C, <<"/_lyn/admin">>),
        ?assertEqual(403, status(Forbidden)),
        same_apart_from_placeholders("admin-forbidden.html", maps:get(body, Forbidden)),
        ?assertNotEqual(nomatch, binary:match(maps:get(body, Forbidden), <<"Your request was rejected by the configured admin guard.">>)),
        %% Every Admin response, an error too
        [?assertEqual({H, V}, {H, header(R, H)}) || R <- [Admin, Login, Forbidden, aget(C, <<"schema">>)],
            {H, V} <- [{<<"cache-control">>, <<"no-store">>}, {<<"x-content-type-options">>, <<"nosniff">>}, {<<"x-frame-options">>, <<"DENY">>},
                       {<<"content-security-policy">>, <<"frame-ancestors 'none'">>}, {<<"cross-origin-resource-policy">>, <<"same-origin">>},
                       {<<"referrer-policy">>, <<"no-referrer">>}]]
    end).

%% The served pages' scripts are valid JavaScript (`node --check` on each inline script, as served)
served_page_scripts_parse_test_() ->
    {timeout, 60, fun() ->
        case os:find_executable("node") of
            false -> ?debugMsg("node isn't installed: the page scripts weren't checked");
            Node ->
                with_app(fun(C, Dir) ->
                    Pages = [maps:get(body, lyn_test:get(C, <<"/_lyn/studio">>)),
                             maps:get(body, lyn_test:get(C, <<"/_lyn/admin">>)),
                             maps:get(body, lyn_test:get(C, <<"/_lyn/admin/login">>))],
                    lyn_admin:configure(#{guard => fun(_) -> false end}),
                    All = Pages ++ [maps:get(body, lyn_test:get(C, <<"/_lyn/admin">>))],
                    Scripts = lists:append([[S || [S] <- element(2, re:run(P, <<"<script>(.*?)</script>">>, [dotall, global, {capture, [1], binary}]))]
                                            || P <- All]),
                    ?assert(length(Scripts) >= 4),
                    lists:foldl(fun(S, N) ->
                        File = filename:join(Dir, "script" ++ integer_to_list(N) ++ ".js"),
                        ok = file:write_file(File, S),
                        Out = os:cmd(Node ++ " --check '" ++ File ++ "' 2>&1; echo \"exit $?\""),
                        ?assertEqual({File, "exit 0\n"}, {File, Out}),
                        N + 1
                    end, 1, Scripts)
                end)
        end
    end}.

%% Placeholders are filled in one pass, and the values are escaped for where they go
placeholders_are_filled_once_and_escaped_test() ->
    ?assertEqual(<<"a __B__ c">>, lyn_port_info:fill(<<"__A__ __B__">>, #{<<"__A__">> => <<"a __B__">>, <<"__B__">> => <<"c">>})),
    ?assertEqual(<<"\"\\u003C/script\\u003E \\u0026 \\u0027 \\u0022/\"">>, lyn_port_info:script_json(<<"</script> & ' \"/">>)),
    %% Other escapes stay as JSON wrote them; text outside ASCII stays text
    ?assertEqual(<<"{\"k\\n\":\"a\\\\b\\nc\\u0000 ☕\"}"/utf8>>, lyn_port_info:script_json(#{<<"k\n">> => <<"a\\b\nc", 0, " ☕"/utf8>>})),
    %% An admin-docs.json that isn't the docs: no sections rather than a crash
    Pkg = lyn_test:tmp_dir("package"),
    ok = filelib:ensure_dir(filename:join([Pkg, "priv", "x"])),
    ok = file:write_file(filename:join([Pkg, "priv", "admin-docs.json"]), <<"[\"not the docs\"]">>),
    Was = os:getenv("LYN_PACKAGE_ROOT"),
    os:putenv("LYN_PACKAGE_ROOT", Pkg),
    try ?assertEqual(#{<<"sections">> => []}, lyn_port_info:admin_docs())
    after
        case Was of false -> os:unsetenv("LYN_PACKAGE_ROOT"); _ -> os:putenv("LYN_PACKAGE_ROOT", Was) end,
        file:del_dir_r(Pkg)
    end,
    ?assertMatch(#{<<"sections">> := [_ | _]}, lyn_port_info:admin_docs()),
    try
        with_app(fun(C, _) ->
            lyn_admin:configure(#{title => <<"A & B <i>\"x\"</i>">>}),
            Body = maps:get(body, lyn_test:get(C, <<"/_lyn/admin">>)),
            ?assertNotEqual(nomatch, binary:match(Body, <<"A &amp; B &lt;i&gt;&quot;x&quot;&lt;/i&gt;">>))
        end)
    after lyn_admin:configure(#{}) end.

%% ---------------------------------------------------------------------------------------------
%% Studio: guards

studio_guards_test() ->
    with_app(fun(C, _) ->
        ?assertEqual(200, status(sget(C, <<"overview">>))),
        %% Host, other sites, other origins, other computers, proxies
        ?assertEqual(403, status(sget(C, <<"overview">>, #{<<"host">> => <<"evil.example">>}))),
        ?assertEqual(200, status(sget(C, <<"overview">>, #{<<"host">> => <<"app.localhost:8080">>}))),
        ?assertEqual(403, status(sget(C, <<"overview">>, #{<<"sec-fetch-site">> => <<"cross-site">>}))),
        ?assertEqual(403, status(sget(C, <<"overview">>, #{<<"host">> => <<"localhost:8080">>, <<"origin">> => <<"http://evil.example">>}))),
        ?assertEqual(200, status(sget(C, <<"overview">>, #{<<"host">> => <<"localhost:8080">>, <<"origin">> => <<"http://localhost:8080">>}))),
        ?assertEqual(403, status(lyn_test:get(C, <<"/_lyn/studio/api/overview">>, #{remote_ip => <<"203.0.113.9">>}))),
        ?assertEqual(403, status(sget(C, <<"overview">>, #{<<"x-forwarded-for">> => <<"203.0.113.9">>}))),
        ?assertEqual(200, status(sget(C, <<"overview">>, #{<<"x-forwarded-for">> => <<"127.0.0.1">>}))),
        ?assertMatch(#{<<"error">> := _}, json(sget(C, <<"overview">>, #{<<"host">> => <<"evil.example">>}))),
        %% LYN_STUDIO_HOSTS names more hosts
        os:putenv("LYN_STUDIO_HOSTS", "dev.example"),
        try ?assertEqual(200, status(sget(C, <<"overview">>, #{<<"host">> => <<"dev.example">>})))
        after os:unsetenv("LYN_STUDIO_HOSTS") end,
        %% Mutations: POST, X-Lyn-Studio, same origin
        ?assertEqual(405, status(sget(C, <<"profiler/clear">>, ?STUDIO))),
        ?assertEqual(<<"POST">>, header(sget(C, <<"profiler/clear">>, ?STUDIO), <<"allow">>)),
        ?assertEqual(403, status(spost(C, <<"profiler/clear">>, #{}, #{}))),
        ?assertEqual(403, status(spost(C, <<"profiler/clear">>, #{}, ?STUDIO#{<<"sec-fetch-site">> => <<"same-site">>}))),
        ?assertEqual(200, status(spost(C, <<"profiler/clear">>, #{}, ?STUDIO#{<<"sec-fetch-site">> => <<"same-origin">>}))),
        %% Studio calls (they fetch code) need the header even as GET
        ?assertEqual(403, status(sget(C, <<"ui/remote">>))),
        %% Frames only from Studio itself
        ?assertEqual(403, status(sget(C, <<"ui/remote/demo?file=x.lyne">>))),
        %% A guard opens it to others, and only `true` counts
        lyn_studio:configure(#{guard => fun(_) -> yes end}),
        ?assertEqual(403, status(lyn_test:get(C, <<"/_lyn/studio/api/overview">>, #{remote_ip => <<"203.0.113.9">>}))),
        lyn_studio:configure(#{guard => fun(_) -> true end}),
        ?assertEqual(200, status(lyn_test:get(C, <<"/_lyn/studio/api/overview">>, #{remote_ip => <<"203.0.113.9">>}))),
        lyn_studio:configure(#{}),
        ?assertEqual(404, status(sget(C, <<"nothing">>)))
    end).

%% ---------------------------------------------------------------------------------------------
%% Studio: every action's answer

studio_read_actions_test() ->
    with_app(fun(C, _) ->
        Overview = json(sget(C, <<"overview">>)),
        keys([<<"root">>, <<"navigation">>, <<"filesCount">>, <<"componentsCount">>, <<"interactiveComponentsCount">>,
              <<"staticComponentsCount">>, <<"pagesCount">>, <<"endpointsCount">>, <<"serverFunctionsCount">>, <<"dbConnected">>,
              <<"dbDriver">>, <<"tablesCount">>, <<"recentRequests">>, <<"recentErrors">>, <<"lastCompile">>, <<"refreshMs">>,
              <<"env">>, <<"framework">>, <<"features">>, <<"text">>], Overview),
        ?assertNot(maps:is_key(<<"phpVersion">>, Overview)),
        keys([<<"name">>, <<"id">>, <<"lang">>, <<"version">>, <<"fileExt">>, <<"runtime">>, <<"runtimeVersion">>, <<"componentsRepo">>, <<"keywords">>],
             maps:get(<<"framework">>, Overview)),
        ?assertEqual(<<".lyne">>, maps:get(<<"fileExt">>, maps:get(<<"framework">>, Overview))),
        %% Every section but Workflows and Traces, which this port has nothing for
        ?assertEqual(lists:sort([<<"overview.summary">>, <<"overview.env">>, <<"overview.cache">>, <<"routes.pages">>, <<"routes.endpoints">>,
                                 <<"routes.rpc">>, <<"routes.services">>, <<"routes.playground">>, <<"graph">>, <<"auth.impersonation">>,
                                 <<"auth.matrix">>, <<"auth.global">>, <<"auth.builtin">>, <<"db.tables">>, <<"db.sql">>, <<"db.migrations">>,
                                 <<"db.queue">>, <<"ui.catalog">>, <<"ui.remote">>, <<"ui.crud">>, <<"ui.export">>, <<"ui.install">>,
                                 <<"profiler">>, <<"diagnostics">>, <<"diagnostics.files">>, <<"db.connections">>,
                                 <<"activity.live">>, <<"activity.schedules">>, <<"activity.mail">>]),
                     lists:sort(maps:get(<<"features">>, Overview))),

        Routes = json(sget(C, <<"routes">>)),
        keys([<<"pages">>, <<"endpoints">>, <<"serverFunctions">>], Routes),
        [Page | _] = maps:get(<<"pages">>, Routes),
        keys([<<"method">>, <<"path">>, <<"component">>, <<"layouts">>, <<"attributes">>], Page),
        [Endpoint | _] = maps:get(<<"endpoints">>, Routes),
        keys([<<"method">>, <<"path">>, <<"function">>, <<"params">>, <<"attributes">>], Endpoint),
        [Fn] = [F || #{<<"function">> := N} = F <- maps:get(<<"serverFunctions">>, Routes), N =:= <<"par_admin_tools:public_hello">>],
        keys([<<"function">>, <<"path">>, <<"line">>, <<"callers">>, <<"params">>, <<"signature">>, <<"attributes">>], Fn),

        keys([<<"components">>, <<"contexts">>, <<"problems">>], json(sget(C, <<"graph">>))),
        keys([<<"self">>, <<"services">>], json(sget(C, <<"services">>))),
        Mw = json(sget(C, <<"middlewares">>)),
        keys([<<"global">>, <<"builtin">>, <<"routes">>], Mw),
        [keys([<<"name">>, <<"usage">>, <<"description">>], B) || B <- maps:get(<<"builtin">>, Mw)],
        keys([<<"currentUser">>, <<"isImpersonating">>, <<"impersonatorId">>, <<"accounts">>], json(sget(C, <<"impersonation">>))),

        %% The database
        ?assertMatch(#{<<"ok">> := true, <<"applied">> := [_]}, json(spost(C, <<"migrations/run">>, #{}))),
        Tables = json(sget(C, <<"db/tables">>)),
        ?assertMatch(#{<<"connected">> := true, <<"driver">> := _}, Tables),
        [Notes] = [T || #{<<"name">> := <<"notes">>} = T <- maps:get(<<"tables">>, Tables)],
        keys([<<"name">>, <<"rows">>, <<"columns">>], Notes),
        Rows = json(sget(C, <<"db/rows?table=notes">>)),
        keys([<<"items">>, <<"total">>, <<"page">>, <<"perPage">>, <<"columns">>], Rows),
        ?assertEqual(404, status(sget(C, <<"db/rows?table=nope">>))),
        Migs = json(sget(C, <<"migrations">>)),
        ?assertMatch(#{<<"connected">> := true, <<"directory">> := _, <<"migrations">> := [#{<<"status">> := <<"ran">>, <<"batch">> := 1}]}, Migs),
        [keys([<<"migration">>, <<"status">>, <<"batch">>, <<"ran_at">>], M) || M <- maps:get(<<"migrations">>, Migs)],

        keys([<<"connected">>, <<"initialized">>, <<"stats">>, <<"jobs">>, <<"failed">>, <<"progress">>], json(sget(C, <<"queue">>))),
        keys([<<"store">>, <<"listed">>, <<"entries">>, <<"now">>, <<"error">>], json(sget(C, <<"cache">>))),
        keys([<<"entries">>], json(sget(C, <<"profiler">>))),
        Catalog = json(sget(C, <<"ui/catalog">>)),
        keys([<<"catalog">>, <<"componentsDir">>, <<"componentsNamespace">>, <<"tables">>, <<"files">>], Catalog),
        [keys([<<"name">>, <<"version">>, <<"category">>, <<"description">>, <<"tags">>, <<"installed">>], I) || I <- maps:get(<<"catalog">>, Catalog)],
        Diag = json(sget(C, <<"diagnostics">>)),
        ?assertMatch(#{<<"files">> := N, <<"problems">> := []} when N > 0, Diag)
    end).

studio_mutations_test() ->
    with_app(fun(C, Dir) ->
        %% SQL: one read-only SELECT unless writes are allowed
        ?assertEqual(200, status(spost(C, <<"migrations/run">>, #{}))),
        ?assertMatch(#{<<"type">> := <<"select">>, <<"rows">> := [_], <<"count">> := 1, <<"durationMs">> := _},
                     json(spost(C, <<"db/query">>, #{<<"sql">> => <<"SELECT 1 AS one">>}))),
        Refused = spost(C, <<"db/query">>, #{<<"sql">> => <<"DELETE FROM notes">>}),
        ?assertEqual(403, status(Refused)),
        ?assertMatch(<<"Not run, because ", _/binary>>, maps:get(<<"error">>, json(Refused))),
        ?assertEqual(403, status(spost(C, <<"db/query">>, #{<<"sql">> => <<"SELECT 1; DROP TABLE notes">>}))),
        ?assertMatch(#{<<"type">> := <<"statement">>, <<"affected">> := _},
                     json(spost(C, <<"db/query">>, #{<<"sql">> => <<"INSERT INTO notes (title) VALUES ('a')">>, <<"allowWrite">> => true}))),
        %% Migrations back and forth
        ?assertMatch(#{<<"ok">> := true, <<"rolledBack">> := [_]}, json(spost(C, <<"migrations/rollback">>, #{}))),
        ?assertMatch(#{<<"ok">> := true, <<"applied">> := [_]}, json(spost(C, <<"migrations/run">>, #{}))),
        %% Queue, cache, profiler
        ?assertMatch(#{<<"ok">> := true, <<"processed">> := 0}, json(spost(C, <<"queue/work">>, #{}))),
        ?assertMatch(#{<<"ok">> := true, <<"retried">> := 0}, json(spost(C, <<"queue/retry">>, #{<<"all">> => true}))),
        ?assertMatch(#{<<"ok">> := _, <<"removed">> := _}, json(spost(C, <<"queue/forget">>, #{<<"all">> => true}))),
        lyn_cache:put(<<"parity-key">>, <<"value">>, 60),
        ?assertEqual(422, status(spost(C, <<"cache/forget">>, #{}))),
        ?assertMatch(#{<<"ok">> := true}, json(spost(C, <<"cache/forget">>, #{<<"key">> => <<"parity-key">>}))),
        ?assertMatch(#{<<"ok">> := true}, json(spost(C, <<"cache/flush">>, #{}))),
        ?assertMatch(#{<<"ok">> := true}, json(spost(C, <<"profiler/clear">>, #{}))),
        %% .env values: only the keys .env set
        ?assertEqual(404, status(spost(C, <<"env/reveal">>, #{<<"key">> => <<"PATH">>}))),
        %% Impersonation needs someone
        ?assertEqual(400, status(spost(C, <<"impersonation/start">>, #{}))),
        ?assertMatch(#{<<"ok">> := true, <<"isImpersonating">> := false}, json(spost(C, <<"impersonation/stop">>, #{}))),
        %% UI kit: add, CRUD, export, install
        Added = json(spost(C, <<"ui/add">>, #{<<"name">> => <<"Pagination">>})),
        ?assertMatch(#{<<"ok">> := true, <<"path">> := _, <<"namespace">> := _}, Added),
        ?assert(filelib:is_regular(filename:join([Dir, "ui", "components", "pagination.lyne"]))),
        ?assertEqual(400, status(spost(C, <<"ui/add">>, #{<<"name">> => <<"Pagination">>}))),
        Crud = json(spost(C, <<"ui/crud">>, #{<<"model">> => <<"Book">>, <<"fields">> => <<"title:string,pages:int">>})),
        ?assertMatch(#{<<"ok">> := true, <<"path">> := _, <<"component">> := _, <<"table">> := <<"books">>, <<"route">> := <<"/books">>, <<"mode">> := _}, Crud),
        Exported = json(spost(C, <<"ui/export">>, #{<<"file">> => <<"ui/components/card.lyne">>, <<"name">> => <<"Card">>, <<"version">> => <<"1.0.0">>})),
        ?assertMatch(#{<<"ok">> := true, <<"bundle">> := #{<<"schema">> := <<"lyn-ui/v1">>}}, Exported),
        ?assertEqual(400, status(spost(C, <<"ui/export">>, #{<<"file">> => <<"../lyn.json">>}))),
        Bundle = lyn_json:encode((maps:get(<<"bundle">>, Exported))#{<<"name">> => <<"Card Copy">>}),
        _ = Bundle,
        ?assertEqual(400, status(spost(C, <<"ui/install">>, #{<<"bundle">> => lyn_json:encode(maps:get(<<"bundle">>, Exported))}))),
        ?assertMatch(#{<<"ok">> := true, <<"path">> := _},
                     json(spost(C, <<"ui/install">>, #{<<"bundle">> => lyn_json:encode(maps:get(<<"bundle">>, Exported)), <<"force">> => true}))),
        %% What it wrote is a working project
        ?assertEqual([], maps:get(errors, lyn_project:check_all(Dir)))
    end).

%% The Online Explorer, against a fake GitHub
studio_remote_components_test() ->
    Files = #{
        <<"registry.json">> => lyn_json:encode(#{<<"components">> => [#{<<"name">> => <<"Badge">>, <<"file">> => <<"badge.lyne">>,
                                                                       <<"version">> => <<"1.0.0">>, <<"description">> => <<"A badge">>,
                                                                       <<"category">> => <<"Display">>, <<"demo">> => <<"badge.demo.lyne">>}]}),
        <<"badge.lyne">> => <<"-component.\nbadge(#{<<\"label\">> := L}) ->\n    <span class=\"badge\">{L}</span>.\n">>,
        <<"badge.demo.lyne">> => <<"-component.\nbadge_demo() ->\n    <Badge label=\"Demo\" />.\n">>,
        %% A demo file with several components: the one named demo is shown
        <<"named.demo.lyne">> => <<"-component.\ndemo() ->\n    <Badge label=\"Named one\" />.\n\n-component.\nother_part() ->\n    <b>Other part</b>.\n">>
    },
    Sha = binary:copy(<<"a">>, 40),
    lyn_ui_kit:set_fetcher(fun(Url) ->
        U = iolist_to_binary(Url),
        case binary:match(U, <<"/commits/">>) of
            {_, _} -> {200, lyn_json:encode(#{<<"sha">> => Sha})};
            nomatch ->
                Name = lists:last(binary:split(U, <<"/">>, [global])),
                case maps:find(Name, Files) of {ok, B} -> {200, B}; error -> {404, <<>>} end
        end
    end),
    try
        with_app(fun(C, Dir) ->
            Q = <<"repo=someone/components&branch=main">>,
            List = json(sget(C, <<"ui/remote?", Q/binary>>, ?STUDIO)),
            keys([<<"repo">>, <<"branch">>, <<"commit">>, <<"source">>, <<"empty">>, <<"cached">>, <<"categories">>, <<"tags">>,
                  <<"items">>, <<"componentsDir">>, <<"componentsNamespace">>], List),
            ?assertMatch([#{<<"name">> := <<"Badge">>, <<"file">> := <<"badge.lyne">>, <<"installed">> := false}], maps:get(<<"items">>, List)),
            ?assertMatch(#{<<"file">> := <<"badge.lyne">>, <<"kind">> := <<"lyn">>, <<"source">> := _},
                         json(sget(C, <<"ui/remote/preview?file=badge.lyne&", Q/binary>>, ?STUDIO))),
            Demo = sget(C, <<"ui/remote/demo?file=badge.lyne&demo=badge.demo.lyne&", Q/binary>>, #{<<"sec-fetch-site">> => <<"same-origin">>}),
            ?assertEqual(200, status(Demo)),
            ?assertEqual(<<"SAMEORIGIN">>, header(Demo, <<"x-frame-options">>)),
            ?assertNotEqual(nomatch, binary:match(maps:get(body, Demo), <<"Demo">>)),
            Named = maps:get(body, sget(C, <<"ui/remote/demo?file=badge.lyne&demo=named.demo.lyne&", Q/binary>>, #{<<"sec-fetch-site">> => <<"same-origin">>})),
            ?assertEqual({true, nomatch}, {binary:match(Named, <<"Named one">>) =/= nomatch, binary:match(Named, <<"Other part">>)}),
            Installed = json(spost(C, <<"ui/remote/install">>, #{<<"file">> => <<"badge.lyne">>, <<"repo">> => <<"someone/components">>,
                                                                  <<"branch">> => <<"main">>})),
            ?assertMatch(#{<<"ok">> := true, <<"path">> := _, <<"namespace">> := _, <<"commit">> := Sha, <<"sha256">> := _}, Installed),
            ?assert(filelib:is_regular(filename:join([Dir, "ui", "components", "badge.lyne"]))),
            ?assert(filelib:is_regular(filename:join(Dir, "lyn-ui.lock.json")))
        end)
    after lyn_ui_kit:set_fetcher(undefined) end.

%% ---------------------------------------------------------------------------------------------
%% Admin

admin_schema_and_docs_test() ->
    with_app(fun(C, _) ->
        Schema = json(aget(C, <<"schema">>)),
        keys([<<"ok">>, <<"title">>, <<"prefix">>, <<"rpcPath">>, <<"studioUrl">>, <<"mode">>, <<"loggedIn">>, <<"loginAvailable">>, <<"user">>,
              <<"framework">>, <<"features">>, <<"text">>, <<"rbacSummary">>, <<"counts">>, <<"groups">>, <<"items">>], Schema),
        ?assertMatch(#{<<"title">> := <<"Parity Shop Admin">>, <<"prefix">> := <<"/_lyn/admin">>, <<"mode">> := <<"dev-loopback">>,
                       <<"studioUrl">> := <<"/_lyn/studio">>}, Schema),
        ?assertEqual(lists:sort([<<"groups">>, <<"login">>, <<"devLogin">>, <<"rbac">>, <<"rbac.inspect">>, <<"docs">>, <<"csv.import">>, <<"csv.export">>]),
                     lists:sort(maps:get(<<"features">>, Schema))),
        keys([<<"emptyTitle">>, <<"emptyIntro">>, <<"emptyCode">>, <<"discoveryAttribute">>, <<"discoveryRegistered">>, <<"groupSnippet">>,
              <<"permissionAttr">>, <<"rbacDbWarn">>, <<"rbacNoPermissions">>], maps:get(<<"text">>, Schema)),
        keys([<<"total">>, <<"groups">>, <<"endpoints">>, <<"rpcs">>, <<"adminRpcs">>, <<"byType">>], maps:get(<<"counts">>, Schema)),
        Items = maps:get(<<"items">>, Schema),
        Ids = [I || #{<<"id">> := I} <- Items],
        ?assert(lists:member(<<"admin_rpc:par_admin_tools:note_count">>, Ids)),
        ?assert(lists:member(<<"endpoint:GET:/api/admin/notes/:id">>, Ids)),
        ?assertNot(lists:member(<<"admin_rpc:par_admin_tools:helper">>, Ids)),
        ?assertNot(lists:member(<<"rpc:par_admin_tools:public_hello">>, Ids)),
        [Count] = [I || #{<<"id">> := <<"admin_rpc:par_admin_tools:note_count">>} = I <- Items],
        keys([<<"id">>, <<"kind">>, <<"group">>, <<"groupSlug">>, <<"groupOrder">>, <<"type">>, <<"title">>, <<"description">>, <<"icon">>,
              <<"order">>, <<"ability">>, <<"method">>, <<"path">>, <<"fn">>, <<"placeholders">>, <<"hasUpload">>, <<"columns">>,
              <<"attributes">>, <<"source">>, <<"confirm">>, <<"danger">>, <<"autoLoad">>, <<"submitLabel">>, <<"discovery">>, <<"params">>], Count),
        ?assertMatch(#{<<"group">> := <<"Notes">>, <<"type">> := <<"stats">>, <<"title">> := <<"Note count">>,
                       <<"description">> := <<"Counts the notes">>, <<"discovery">> := <<"attribute">>}, Count),
        [Add] = [I || #{<<"id">> := <<"admin_rpc:par_admin_tools:add">>} = I <- Items],
        ?assertMatch([#{<<"name">> := <<"title">>, <<"valueType">> := <<"string">>}, #{<<"name">> := <<"pinned">>, <<"valueType">> := <<"bool">>, <<"input">> := <<"checkbox">>}],
                     maps:get(<<"params">>, Add)),
        [Note] = [I || #{<<"id">> := <<"endpoint:GET:/api/admin/notes/:id">>} = I <- Items],
        ?assertMatch(#{<<"path">> := <<"/api/admin/notes/{id}">>, <<"placeholders">> := [<<"id">>], <<"discovery">> := <<"convention">>,
                       <<"params">> := [#{<<"name">> := <<"id">>, <<"source">> := <<"path">>}]}, Note),
        ?assertMatch([#{<<"name">> := <<"Notes">>, <<"slug">> := <<"notes">>, <<"count">> := 3} | _],
                     [G || #{<<"name">> := <<"Notes">>} = G <- maps:get(<<"groups">>, Schema)]),

        Docs = json(aget(C, <<"docs">>)),
        ?assertEqual([<<"quickstart">>, <<"discovery">>, <<"attributes">>, <<"groups">>, <<"types">>, <<"fields">>, <<"csv">>, <<"rbac">>, <<"security">>],
                     [I || #{<<"id">> := I} <- maps:get(<<"sections">>, Docs)]),
        [keys([<<"id">>, <<"label">>, <<"icon">>, <<"keywords">>, <<"html">>], S) || S <- maps:get(<<"sections">>, Docs)],
        ?assertEqual(405, status(apost(C, <<"docs">>, #{}))),
        ?assertEqual(404, status(aget(C, <<"nothing">>)))
    end).

admin_invoke_test() ->
    with_app(fun(C, _) ->
        ?assertMatch(#{<<"ok">> := true, <<"status">> := 200, <<"result">> := #{<<"notes">> := 3}, <<"durationMs">> := _},
                     json(apost(C, <<"invoke">>, #{<<"id">> => <<"admin_rpc:par_admin_tools:note_count">>}))),
        ?assertMatch(#{<<"ok">> := true, <<"result">> := #{<<"title">> := <<"x">>, <<"pinned">> := true}},
                     json(apost(C, <<"invoke">>, #{<<"id">> => <<"admin_rpc:par_admin_tools:add">>,
                                                   <<"args">> => #{<<"title">> => <<"x">>, <<"pinned">> => true}}))),
        ?assertMatch(#{<<"ok">> := true, <<"result">> := #{<<"id">> := <<"7">>}},
                     json(apost(C, <<"invoke">>, #{<<"id">> => <<"endpoint:GET:/api/admin/notes/:id">>, <<"args">> => #{<<"id">> => <<"7">>}}))),
        ?assertEqual(404, status(apost(C, <<"invoke">>, #{<<"id">> => <<"admin_rpc:par_admin_tools:helper">>}))),
        ?assertEqual(400, status(apost(C, <<"invoke">>, #{}))),
        ?assertEqual(405, status(aget(C, <<"invoke">>))),
        %% Registered in code
        lyn_admin:register(<<"double">>, fun(N) -> N * 2 end, #{title => <<"Double">>, fields => [{n, #{type => int}}]}),
        try
            ?assertMatch(#{<<"ok">> := true, <<"result">> := 42},
                         json(apost(C, <<"invoke">>, #{<<"id">> => <<"registered:double">>, <<"args">> => #{<<"n">> => 21}})))
        after lyn_admin:unregister(<<"double">>) end
    end).

admin_guards_test() ->
    with_app(fun(C, _) ->
        Calls = [fun(H) -> lyn_test:get(C, <<"/_lyn/admin/api/schema">>, #{headers => H}) end,
                 fun(H) -> lyn_test:post_json(C, <<"/_lyn/admin/api/login">>, #{}, #{headers => H}) end],
        [?assertEqual(403, status(Call(H))) || Call <- Calls,
            H <- [#{}, ?ADMIN#{<<"sec-fetch-site">> => <<"cross-site">>},
                  ?ADMIN#{<<"host">> => <<"localhost:8080">>, <<"origin">> => <<"http://evil.example">>}]],
        %% Loopback dev mode: this computer, by its own names
        ?assertEqual(403, status(lyn_test:get(C, <<"/_lyn/admin">>, #{remote_ip => <<"203.0.113.9">>}))),
        ?assertEqual(403, status(lyn_test:get(C, <<"/_lyn/admin">>, #{headers => #{<<"x-forwarded-for">> => <<"1.2.3.4">>}}))),
        ?assertEqual(403, status(lyn_test:get(C, <<"/_lyn/admin">>, #{headers => #{<<"host">> => <<"evil.example">>}}))),
        ?assertEqual(405, status(lyn_test:post_json(C, <<"/_lyn/admin/login">>, #{}))),
        %% A guard: exactly true
        lyn_admin:configure(#{guard => fun(_) -> 1 end}),
        ?assertMatch(#{<<"ok">> := false, <<"error">> := <<"Forbidden">>}, json(aget(C, <<"schema">>))),
        lyn_admin:configure(#{guard => fun(_) -> true end}),
        ?assertMatch(#{<<"mode">> := <<"guarded">>}, json(aget(C, <<"schema">>))),
        %% An ability: signed in, and holding it
        lyn_admin:configure(#{ability => <<"admin.access">>}),
        ?assertEqual(401, status(aget(C, <<"schema">>))),
        ?assertEqual(200, status(lyn_test:get(C, <<"/_lyn/admin">>))),   % the sign-in page
        lyn_admin:configure(#{ability => <<"admin.access">>, built_in_login => false}),
        ?assertEqual(302, status(lyn_test:get(C, <<"/_lyn/admin">>)))
    end).

admin_sign_in_test() ->
    with_app(fun(C, _) ->
        Login = fun(Body) -> apost(C, <<"login">>, Body) end,
        %% No backend
        ?assertEqual(400, status(Login(#{<<"email">> => <<"a@b.c">>, <<"password">> => <<"whatever-password">>}))),
        ?assertEqual(422, status(Login(#{<<"email">> => <<"a@b.c">>}))),
        %% The app's authenticator
        lyn_admin:configure(#{authenticate => fun(<<"ada@example.com">>, <<"right-password">>, _) ->
                                                      #{<<"id">> => 1, <<"name">> => <<"Ada">>, <<"email">> => <<"ada@example.com">>, <<"role">> => <<"admin">>};
                                                 (_, _, _) -> false end}),
        ?assertEqual(401, status(Login(#{<<"email">> => <<"ada@example.com">>, <<"password">> => <<"wrong">>}))),
        In = Login(#{<<"email">> => <<"ada@example.com">>, <<"password">> => <<"right-password">>}),
        ?assertMatch(#{<<"ok">> := true, <<"user">> := #{<<"name">> := <<"Ada">>}}, json(In)),
        C2 = maps:get(client, In),
        ?assertMatch(#{<<"loggedIn">> := true, <<"mode">> := <<"guarded">>}, json(aget(C2, <<"schema">>))),
        ?assertMatch(#{<<"ok">> := true}, json(apost(C2, <<"logout">>, #{}))),
        lyn_admin:configure(#{}),
        lyn_rate_limit:reset(<<"lyn_admin_login:127.0.0.1">>),
        %% The users table: administrators only
        lyn_db:exec_raw(<<"CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, password_hash TEXT, role TEXT)">>),
        Hash = lyn_auth:hash_password(<<"member-password">>),
        lyn_db:execute(<<"INSERT INTO users (name, email, password_hash, role) VALUES ('Mo', 'mo@example.com', ?, 'member'), ('Al', 'al@example.com', ?, 'admin')">>, [Hash, Hash]),
        ?assertEqual(403, status(Login(#{<<"email">> => <<"mo@example.com">>, <<"password">> => <<"member-password">>}))),
        ?assertEqual(200, status(Login(#{<<"email">> => <<"al@example.com">>, <<"password">> => <<"member-password">>}))),
        %% Too many tries from one address: 429 with Retry-After
        lyn_rate_limit:reset(<<"lyn_admin_login:127.0.0.1">>),
        Statuses = [status(Login(#{<<"email">> => <<"al@example.com">>, <<"password">> => <<"guess">>})) || _ <- lists:seq(1, 11)],
        ?assertEqual(lists:duplicate(10, 401) ++ [429], Statuses),
        ?assertNotEqual(undefined, header(Login(#{<<"email">> => <<"al@example.com">>, <<"password">> => <<"guess">>}), <<"retry-after">>))
    end).

admin_dev_login_test() ->
    with_app(fun(C, _) ->
        lyn_db:exec_raw(<<"CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, password_hash TEXT, role TEXT)">>),
        lyn_db:execute(<<"INSERT INTO users (id, name, email, password_hash, role) VALUES (1, 'Al', 'al@example.com', 'x', 'admin'), (2, 'Mo', 'mo@example.com', 'x', 'member')">>, []),
        %% A users table asks for a sign-in; on this computer in development, an administrator's account is a click away
        ?assertEqual(422, status(apost(C, <<"dev-login">>, #{}))),
        ?assertEqual(403, status(apost(C, <<"dev-login">>, #{<<"id">> => 2}))),
        In = apost(C, <<"dev-login">>, #{<<"id">> => 1}),
        ?assertMatch(#{<<"ok">> := true, <<"user">> := #{<<"email">> := <<"al@example.com">>}}, json(In)),
        Login = maps:get(body, lyn_test:get(C, <<"/_lyn/admin/login">>)),
        ?assertNotEqual(nomatch, binary:match(Login, <<"al@example.com">>)),
        ?assertEqual(nomatch, binary:match(Login, <<"mo@example.com">>))
    end).

admin_access_control_test() ->
    with_app(fun(C0, _) ->
        lyn_db:exec_raw(<<"CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, password_hash TEXT, role TEXT)">>),
        lyn_db:execute(<<"INSERT INTO users (id, name, email, password_hash, role) VALUES (1, 'Al', 'al@example.com', 'x', 'admin'), (5, 'Ed', 'ed@example.com', 'x', 'member')">>, []),
        %% A users table asks for a sign-in
        ?assertEqual(401, status(aget(C0, <<"rbac">>))),
        C = maps:get(client, apost(C0, <<"dev-login">>, #{<<"id">> => 1})),
        Rbac = json(aget(C, <<"rbac">>)),
        keys([<<"ok">>, <<"dbAvailable">>, <<"permissions">>, <<"roles">>, <<"groups">>, <<"users">>], Rbac),
        ?assertMatch(#{<<"dbAvailable">> := true}, Rbac),
        [Secret] = [P || #{<<"key">> := <<"notes.secret">>} = P <- maps:get(<<"permissions">>, Rbac)],
        keys([<<"key">>, <<"label">>, <<"category">>, <<"description">>, <<"sources">>, <<"isCustom">>], Secret),
        ?assertMatch(#{<<"ok">> := true, <<"permission">> := #{<<"key">> := <<"reports.view">>}},
                     json(apost(C, <<"rbac/permissions">>, #{<<"key">> => <<"reports.view">>, <<"label">> => <<"View reports">>,
                                                             <<"category">> => <<"Reports">>, <<"description">> => <<>>}))),
        ?assertEqual(422, status(apost(C, <<"rbac/permissions">>, #{<<"key">> => <<"Bad Key">>}))),
        #{<<"role">> := #{<<"id">> := RoleId} = Role} = json(apost(C, <<"rbac/roles">>, #{<<"name">> => <<"Editor">>, <<"description">> => <<>>,
                                                                                            <<"permissions">> => [<<"reports.view">>]})),
        ?assertMatch(#{<<"slug">> := <<"editor">>, <<"permissions">> := [<<"reports.view">>]}, Role),
        #{<<"group">> := #{<<"id">> := GroupId}} = json(apost(C, <<"rbac/groups">>, #{<<"name">> => <<"Writers">>, <<"description">> => <<>>,
                                                                                          <<"roleIds">> => [RoleId], <<"memberIds">> => [5]})),
        Inspect = json(lyn_test:get(C, <<"/_lyn/admin/api/rbac/inspect?userId=5&check=reports.view">>, #{headers => ?ADMIN})),
        ?assertMatch(#{<<"ok">> := true, <<"user">> := #{<<"id">> := 5}, <<"check">> := #{<<"key">> := <<"reports.view">>, <<"allowed">> := true}}, Inspect),
        ?assert(lists:member(<<"reports.view">>, maps:get(<<"permissions">>, Inspect))),
        %% The app's own checks see the grant
        lyn_state:clear_req(),
        ?assert(lyn_permissions:allowed(#{<<"id">> => 5, <<"role">> => <<"member">>}, <<"reports.view">>)),
        %% Someone who may use the console but isn't an administrator, without admin.rbac
        lyn_admin:configure(#{ability => <<"reports.view">>,
                              authenticate => fun(_, _, _) -> #{<<"id">> => 5, <<"name">> => <<"Ed">>, <<"role">> => <<"member">>} end}),
        lyn_auth:set_user_loader(fun(U) -> U end),
        Ed = maps:get(client, apost(C0, <<"login">>, #{<<"email">> => <<"ed@example.com">>, <<"password">> => <<"any-password">>})),
        ?assertEqual(200, status(aget(Ed, <<"schema">>))),
        ?assertEqual(403, status(aget(Ed, <<"rbac">>))),
        lyn_admin:configure(#{}),
        ?assertMatch(#{<<"ok">> := true, <<"deleted">> := _}, json(adelete(C, <<"rbac/groups">>, #{<<"id">> => GroupId}))),
        ?assertMatch(#{<<"ok">> := true, <<"deleted">> := _}, json(adelete(C, <<"rbac/roles">>, #{<<"id">> => RoleId}))),
        ?assertMatch(#{<<"ok">> := true, <<"deleted">> := _}, json(adelete(C, <<"rbac/permissions">>, #{<<"key">> => <<"reports.view">>})))
    end).

%% ---------------------------------------------------------------------------------------------
%% The project layout

new_project_layout_test() ->
    %% Loading the new app reads its .env into this node's environment: put it back after
    Saved = [{N, os:getenv(N)} || N <- ["APP_ENV", "APP_KEY", "APP_NAME"]],
    Base = lyn_test:tmp_dir("new"),
    Dir = filename:join(Base, "my-shop"),
    Dir2 = filename:join(Base, "other-app"),
    try
        lyn_cli:main(["new", Dir]),
        [?assert({F, filelib:is_file(filename:join(Dir, F))} =:= {F, true}) || F <- ["lyn.json", ".env", ".gitignore", "app/bootstrap.erl",
            "ui/pages/index.lyne", "ui/pages/layout.lyne", "ui/components/counter.lyne", "public", "database/migrations/.gitkeep"]],
        {ok, Json} = file:read_file(filename:join(Dir, "lyn.json")),
        Cfg = lyn_json:decode(Json),
        ?assertEqual([<<"name">>, <<"sources">>, <<"pages">>, <<"components">>, <<"extension">>, <<"public">>, <<"cache">>, <<"navigation">>,
                      <<"bootstrap">>, <<"database">>, <<"migrations">>, <<"port">>],
                     [K || {K, _} <- re_keys(Json)]),
        ?assertMatch(#{<<"pages">> := <<"ui/pages">>, <<"components">> := <<"ui/components">>, <<"bootstrap">> := <<"app/bootstrap.erl">>,
                       <<"database">> := <<"database/app.sqlite">>, <<"migrations">> := <<"database/migrations">>, <<"port">> := 8080}, Cfg),
        ?assertEqual(<<"My Shop">>, maps:get(<<"name">>, Cfg)),
        {ok, Env} = file:read_file(filename:join(Dir, ".env")),
        {match, [Key]} = re:run(Env, <<"^APP_KEY=([0-9a-f]{64})$">>, [multiline, {capture, [1], binary}]),
        lyn_cli:main(["new", Dir2]),
        {ok, Env2} = file:read_file(filename:join(Dir2, ".env")),
        ?assertEqual(nomatch, binary:match(Env2, Key)),
        {ok, Ignore} = file:read_file(filename:join(Dir, ".gitignore")),
        [?assertNotEqual(nomatch, binary:match(Ignore, P)) || P <- [<<".env">>, <<".lyn-cache">>, <<"database/*.sqlite">>]],
        Loaded = lyn_config:load_file(list_to_binary(Dir)),
        ?assertEqual(<<"app/bootstrap.erl">>, Loaded#lyn_config.bootstrap),
        ?assertEqual([], maps:get(errors, lyn_project:check_all(Dir)))
    after
        [case V of false -> os:unsetenv(N); _ -> os:putenv(N, V) end || {N, V} <- Saved],
        file:del_dir_r(Base)
    end.

re_keys(Json) ->
    {match, Ks} = re:run(Json, <<"^\\s*\"([a-z]+)\":">>, [multiline, global, {capture, [1], binary}]),
    [{K, x} || [K] <- Ks].

%% Older projects keep working, with one line naming the new key or folder
old_keys_and_folders_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    Dir = lyn_test:tmp_dir("old-layout"),
    try
        Files = #{
            "lyn.json" => <<"{\"title\": \"Old App\", \"sources\": [\"ui\"], \"bootstrap\": \"bootstrap.erl\"}">>,
            "bootstrap.erl" => <<"-module(old_boot).\n-export([init/1]).\ninit(_) -> ok.\n">>,
            "lib/old_helper.erl" => <<"-module(old_helper).\n-export([hi/0]).\nhi() -> <<\"hi\">>.\n">>,
            "ui/pages/index.lyne" => <<"-page(\"/\").\nindex() -> <p>{old_helper:hi()}</p>.\n">>
        },
        maps:foreach(fun(F, T) -> P = filename:join(Dir, F), ok = filelib:ensure_dir(P), ok = file:write_file(P, T) end, Files),
        Notices = [<<"lyn.json: \"title\" is now \"name\"">>,
                   <<"lyn.json: the bootstrap file now goes in app/ (\"bootstrap\": \"app/bootstrap.erl\")">>,
                   <<"lib/ is now app/: move the app's Erlang modules there">>],
        [persistent_term:erase({lyn_config, notice, N}) || N <- Notices],
        Cfg = lyn_config:load_file(list_to_binary(Dir)),
        ?assertEqual(<<"Old App">>, Cfg#lyn_config.name),
        ?assertEqual(<<"bootstrap.erl">>, Cfg#lyn_config.bootstrap),
        C = lyn_test:new(Dir),
        ?assertNotEqual(nomatch, binary:match(maps:get(body, lyn_test:get(C, <<"/">>)), <<"hi">>)),
        [?assertEqual({N, true}, {N, persistent_term:get({lyn_config, notice, N}, false)}) || N <- Notices]
    after
        file:del_dir_r(Dir)
    end.

%% Every example uses the standard layout
examples_use_the_standard_layout_test() ->
    [begin
         {ok, Json} = file:read_file(filename:join(["examples", D, "lyn.json"])),
         Cfg = lyn_json:decode(Json),
         ?assertMatch({D, #{<<"pages">> := <<"ui/pages">>, <<"components">> := <<"ui/components">>, <<"database">> := <<"database/app.sqlite">>,
                            <<"migrations">> := <<"database/migrations">>}}, {D, Cfg}),
         case maps:get(<<"bootstrap">>, Cfg, undefined) of
             undefined -> ok;
             B -> ?assertEqual({D, <<"app/bootstrap.erl">>}, {D, B})
         end,
         ?assertNot(filelib:is_dir(filename:join(["examples", D, "lib"])))
     end || D <- ["board", "coop", "forum", "kanban", "roster", "site"]].
