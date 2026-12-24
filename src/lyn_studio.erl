-module(lyn_studio).

%% Lyn Studio (`/_lyn/studio`): the same page and the same API as in every Lyn port (docs/studio-api.md). The page is
%% priv/ui/studio.html with the component graph (priv/ui/studio-graph.js) put in; this module answers its API.
%%
%% Who gets in, in this order (never weaker than lyn-php):
%%   1. Development only: off in production unless the app turns it on (`lyn_studio:configure(#{in_production => true,
%%      guard => ...})`).
%%   2. Host: localhost, *.localhost, an IP address, or a name the developer allowed (LYN_STUDIO_HOSTS, allowed_hosts).
%%      DNS rebinding can't use any of those. With a guard and no allowed names, Host isn't checked.
%%   3. Not for another site's page: `Sec-Fetch-Site: cross-site`, or an Origin that isn't this host, is refused.
%%   4. With a guard (`lyn_studio:configure(#{guard => fun(Req) -> ... end})`) only a guard that returns exactly
%%      `true`; without one only this computer (lyn_devguard:local/1: a loopback peer, and no header of a tunnel or a
%%      proxy saying that it connects for someone elsewhere).
%% Then each action is a read, a "studio call" (X-Lyn-Studio: 1, nothing saying another site sent it), a mutation
%% (POST and a studio call) or a frame (Sec-Fetch-Site: same-origin).

-include("lyn.hrl").
-include_lib("kernel/include/file.hrl").

-export([handle/2, configure/1, page/0, describe/1]).

-define(PREFIX, "/_lyn/studio").
-define(HEADER, <<"x-lyn-studio">>).
-define(HOSTS_ENV, "LYN_STUDIO_HOSTS").

%% Options: guard (fun(Req) -> true | _), allowed_hosts ([Name]), in_production (boolean, needs a guard)
configure(Opts) when is_map(Opts) ->
    persistent_term:put({?MODULE, options}, Opts),
    ok.

options() -> persistent_term:get({?MODULE, options}, #{}).

%% The page: studio.html with studio-graph.js put in for its one placeholder
page() ->
    lyn_port_info:page("studio.html", #{<<"__STUDIO_GRAPH_JS__">> => lyn_port_info:ui_file("studio-graph.js")}).

handle(#lyn_req{path = Path} = Req, #{config := Cfg} = Project) ->
    Opts = options(),
    Guard = maps:get(guard, Opts, undefined),
    %% In production the config has Studio off whatever lyn.json says: only the app's own opt-in, with a guard, opens it
    Open = case lyn_config:is_prod(Cfg) of
        false -> Cfg#lyn_config.studio =:= true;
        true -> maps:get(in_production, Opts, false) =:= true andalso is_function(Guard, 1)
    end,
    case Open of
        false -> error_json(<<"Lyn Studio is only available in development">>, 403);
        true ->
            case refuse(Req, Guard, Opts) of
                {refused, Res} -> Res;
                ok ->
                    %% (what Sent Mail and Schedules show is kept while Studio is in use)
                    lyn_activity:renew(Cfg),
                    case Path of
                        <<?PREFIX>> -> page_response(Req);
                        <<?PREFIX, "/">> -> page_response(Req);
                        <<?PREFIX, "/api/", Action/binary>> -> api(Action, Req, Project);
                        _ -> lyn_response:text(<<"Not Found">>, 404)
                    end
            end
    end.

refuse(Req, Guard, Opts) ->
    Allowed = lyn_devguard:allowed_hosts(?HOSTS_ENV, maps:get(allowed_hosts, Opts, [])),
    case lyn_devguard:host_problem(Req, Allowed, Guard =:= undefined) of
        {refused, Name} ->
            {refused, error_json(<<"Lyn Studio doesn't answer to the host name '", Name/binary, "': only to localhost, *.localhost, "
                                   "IP addresses and the names you allow, so that a page on another site can't reach it through DNS "
                                   "rebinding. To open Studio at this name, add LYN_STUDIO_HOSTS=", Name/binary,
                                   " to .env (or pass allowed_hosts to lyn_studio:configure/1).">>, 403)};
        ok ->
            case {lyn_devguard:cross_site(Req), lyn_devguard:origin_problem(Req)} of
                {true, _} -> {refused, error_json(<<"Lyn dev tools do not answer requests from other sites. Open the URL directly.">>, 403)};
                {_, true} -> {refused, error_json(<<"Cross-origin requests to Lyn Studio are not allowed">>, 403)};
                _ ->
                    case Guard of
                        undefined ->
                            case lyn_devguard:local(Req) of
                                true -> ok;
                                false -> {refused, error_json(<<"Lyn Studio is restricted to localhost unless an explicit guard is configured",
                                                               (lyn_devguard:reason(Req))/binary>>, 403)}
                            end;
                        _ ->
                            case safe_guard(Guard, Req) of
                                true -> ok;
                                _ -> {refused, error_json(<<"Forbidden">>, 403)}
                            end
                    end
            end
    end.

safe_guard(Guard, Req) ->
    try Guard(Req) catch _:_ -> false end.

page_response(#lyn_req{method = M}) when M =/= <<"GET">>, M =/= <<"HEAD">> ->
    lyn_response:with_header(error_json(<<"Method Not Allowed">>, 405), <<"allow">>, <<"GET, HEAD">>);
page_response(_Req) ->
    lyn_response:new(page(), 200, #{
        <<"content-type">> => <<"text/html; charset=utf-8">>,
        <<"cache-control">> => <<"no-store">>,
        <<"x-content-type-options">> => <<"nosniff">>,
        <<"x-frame-options">> => <<"DENY">>,
        <<"referrer-policy">> => <<"no-referrer">>,
        %% The page's scripts are inline: an app's own Content-Security-Policy mustn't apply to it
        <<"content-security-policy">> => <<"frame-ancestors 'none'">>
    }).

%% ---------------------------------------------------------------------------------------------
%% The API

actions() ->
    #{
        <<"overview">> => {read, fun overview/2},
        <<"routes">> => {read, fun routes/2},
        <<"graph">> => {read, fun(_, #{config := Cfg}) -> json(lyn_graph:build(Cfg)) end},
        <<"services">> => {read, fun services/2},
        <<"middlewares">> => {read, fun middlewares/2},
        <<"impersonation">> => {read, fun(_, _) -> json(impersonation_state(#{<<"accounts">> => [lyn_dev_json:row(A) || A <- lyn_auth:accounts(50)]})) end},
        <<"impersonation/start">> => {mutation, fun impersonate_start/2},
        <<"impersonation/stop">> => {mutation, fun(_, _) -> lyn_auth:stop_impersonating(), json(impersonation_state(#{<<"ok">> => true})) end},
        <<"env/reveal">> => {mutation, fun env_reveal/2},
        <<"db/connections">> => {read, fun db_connections/2},
        <<"db/tables">> => {read, fun db_tables/2},
        <<"db/rows">> => {read, fun db_rows/2},
        <<"db/query">> => {mutation, fun db_query/2},
        <<"migrations">> => {read, fun migrations/2},
        <<"migrations/run">> => {mutation, fun migrations_run/2},
        <<"migrations/rollback">> => {mutation, fun migrations_rollback/2},
        <<"queue">> => {read, fun queue/2},
        <<"queue/work">> => {mutation, fun queue_work/2},
        <<"queue/retry">> => {mutation, fun queue_retry/2},
        <<"queue/forget">> => {mutation, fun queue_forget/2},
        %% What the app sends to people: only for Studio's own page
        <<"live">> => {call, fun live/2},
        <<"live/send">> => {mutation, fun live_send/2},
        <<"schedules">> => {read, fun schedules/2},
        <<"schedules/run">> => {mutation, fun schedules_run/2},
        <<"mail">> => {call, fun mail/2},
        <<"mail/message">> => {call, fun mail_message/2},
        <<"mail/clear">> => {mutation, fun mail_clear/2},
        <<"cache">> => {read, fun cache/2},
        <<"cache/forget">> => {mutation, fun cache_forget/2},
        <<"cache/flush">> => {mutation, fun(_, _) -> cache_done(lyn_cache:try_flush()) end},
        <<"profiler">> => {read, fun(_, _) -> json(#{<<"entries">> => lyn_profiler:entries()}) end},
        <<"profiler/clear">> => {mutation, fun(_, _) -> lyn_profiler:clear(), json(#{<<"ok">> => true}) end},
        <<"ui/catalog">> => {read, fun ui_catalog/2},
        %% These fetch code from GitHub (and the demo runs it), so a GET from another site must not reach them:
        %% an <img> or <script> on any page can send one to 127.0.0.1
        <<"ui/remote">> => {call, fun ui_remote/2},
        <<"ui/remote/preview">> => {call, fun ui_remote_preview/2},
        <<"ui/remote/demo">> => {frame, fun ui_remote_demo/2},
        <<"ui/remote/install">> => {mutation, fun ui_remote_install/2},
        <<"ui/add">> => {mutation, fun ui_add/2},
        <<"ui/crud">> => {mutation, fun ui_crud/2},
        <<"ui/export">> => {mutation, fun ui_export/2},
        <<"ui/install">> => {mutation, fun ui_install/2},
        <<"diagnostics">> => {read, fun diagnostics/2}
    }.

%% The actions there are: no mail is kept in production, so nothing asks for it there
available(Action, #{config := Cfg}) ->
    case binary:split(Action, <<"/">>) of
        [<<"mail">> | _] ->
            case lyn_config:is_prod(Cfg) of true -> error; false -> maps:find(Action, actions()) end;
        _ -> maps:find(Action, actions())
    end.

api(Action, Req, Project) ->
    case available(Action, Project) of
        error -> error_json(<<"Unknown studio endpoint">>, 404);
        {ok, {Kind, Fun}} ->
            case check(Kind, Req) of
                ok ->
                    try Fun(Req, Project)
                    catch
                        error:{ui_kit, Msg} -> error_json(Msg, 400);
                        error:{crud, Msg} -> error_json(Msg, 400);
                        throw:{bad_request, Status, Msg} -> error_json(Msg, Status);
                        throw:{lyn_compile_error, Err} -> error_json(lyn_compile_error:format(Err), 500);
                        Class:Reason:Stack ->
                            logger:error("Lyn Studio ~ts failed: ~ts~n~p", [Action, lyn_mask:reason(Class, Reason), lyn_mask:stack(Stack)]),
                            error_json(lyn_mask:reason(Reason), 500)
                    end;
                {refused, Res} -> Res
            end
    end.

%% (refuse/3 has checked Host, Origin and a cross-site Sec-Fetch-Site for every request already)
check(read, _Req) -> ok;
check(call, Req) ->
    case lyn_request:header(Req, ?HEADER, <<>>) of
        <<"1">> ->
            case lyn_devguard:own_page(Req) of
                false -> {refused, error_json(<<"Cross-site requests to Lyn Studio are not allowed">>, 403)};
                true -> ok
            end;
        _ -> {refused, error_json(<<"Missing X-Lyn-Studio header">>, 403)}
    end;
check(mutation, #lyn_req{method = <<"POST">>} = Req) -> check(call, Req);
check(mutation, _Req) ->
    {refused, lyn_response:with_header(error_json(<<"Method Not Allowed">>, 405), <<"allow">>, <<"POST">>)};
check(frame, Req) ->
    case lyn_devguard:fetch_site(Req) of
        <<"same-origin">> -> ok;
        _ ->
            {refused, lyn_response:text(<<"Lyn Studio only shows this page inside Studio itself (it needs a browser that sends "
                                          "Sec-Fetch-Site: same-origin).">>, 403)}
    end.

%% ---------------------------------------------------------------------------------------------
%% Overview, routes, services, middlewares

overview(_Req, #{config := Cfg} = Project) ->
    T0 = erlang:monotonic_time(microsecond),
    Compiled = maps:get(compiled, Project, []),
    Files = maps:get(files, Project, []),
    Components = lists:append([maps:get(components, M, []) || #{meta := M} <- Compiled]),
    Interactive = length([C || #{interactive := true} = C <- Components]),
    Router = maps:get(router, Project),
    Entries = lyn_profiler:entries(),
    Errors = length([E || E <- Entries, maps:get(<<"status">>, E, 200) >= 500 orelse maps:get(<<"error">>, E, null) =/= null]),
    %% (a database that can't be read is one that isn't connected: the page shows the rest)
    Tables = case lyn_db:is_connected() of true -> safe(fun lyn_db:tables/0, unreadable); false -> unreadable end,
    RefreshMs = (erlang:monotonic_time(microsecond) - T0) / 1000,
    json(#{
        <<"root">> => Cfg#lyn_config.root,
        <<"navigation">> => Cfg#lyn_config.navigation,
        <<"filesCount">> => length(Files),
        <<"componentsCount">> => length(Components),
        <<"interactiveComponentsCount">> => Interactive,
        <<"staticComponentsCount">> => length(Components) - Interactive,
        <<"pagesCount">> => length(lyn_router:all_pages(Router)),
        <<"endpointsCount">> => length(lyn_router:all_endpoints(Router)),
        <<"serverFunctionsCount">> => length(server_functions()),
        <<"dbConnected">> => is_list(Tables),
        <<"dbDriver">> => case is_list(Tables) orelse lyn_db:is_connected() orelse lyn_config:names_database(Cfg) of true -> <<"sqlite">>; false -> null end,
        <<"tablesCount">> => case Tables of unreadable -> 0; _ -> length(Tables) end,
        <<"recentRequests">> => length(Entries),
        <<"recentErrors">> => Errors,
        <<"lastCompile">> => lyn_profiler:last_compile(),
        <<"refreshMs">> => round(RefreshMs * 100) / 100,
        <<"env">> => lyn_config:env_masked(),
        <<"framework">> => lyn_port_info:framework(Cfg),
        <<"features">> => lyn_port_info:studio_features(Cfg),
        <<"text">> => lyn_port_info:studio_text()
    }).

%% The server functions: `-rpc` (`-server`) functions
server_functions() ->
    lists:sort(fun(A, B) -> maps:get(fqn, A) =< maps:get(fqn, B) end,
               [F || #{rpc := true} = F <- lyn_server_registry:all_fns()]).

routes(_Req, #{config := Cfg, router := Router} = Project) ->
    Files = module_files(Project),
    Pages = [#{
        <<"method">> => <<"GET">>,
        <<"path">> => maps:get(pattern, P),
        <<"component">> => maps:get(fqn, P),
        <<"layouts">> => [maps:get(fqn, L) || L <- lyn_router:layouts_for(P, Router)],
        <<"attributes">> => describe(P)
    } || P <- lyn_router:all_pages(Router)],
    Endpoints = [#{
        <<"method">> => maps:get(method, E),
        <<"path">> => maps:get(pattern, E),
        <<"function">> => maps:get(fqn, E),
        <<"params">> => route_params(maps:get(pattern, E)),
        <<"attributes">> => describe(E)
    } || E <- lyn_router:all_endpoints(Router)],
    Callers = callers(Project, Cfg),
    Fns = [begin
               Params = fn_params(F),
               #{
                   <<"function">> => Fqn,
                   <<"path">> => rel(Cfg, maps:get(maps:get(module, F, undefined), Files, <<>>)),
                   <<"line">> => maps:get(line, F, 0),
                   <<"callers">> => maps:get(Fqn, Callers, []),
                   <<"params">> => Params,
                   <<"signature">> => signature(Fqn, Params),
                   <<"attributes">> => describe(F)
               }
           end || #{fqn := Fqn} = F <- server_functions()],
    json(#{<<"pages">> => Pages, <<"endpoints">> => Endpoints, <<"serverFunctions">> => Fns}).

%% (the compiler gives every server function both, one type per parameter)
fn_params(#{params := Names, param_types := Types}) ->
    [#{<<"name">> => N, <<"type">> => T, <<"optional">> => false} || {N, T} <- lists:zip(Names, Types)].

signature(Fqn, Params) ->
    Shown = [case T of <<"mixed">> -> N; _ -> <<N/binary, " :: ", T/binary>> end || #{<<"name">> := N, <<"type">> := T} <- Params],
    iolist_to_binary([Fqn, $(, lists:join(<<", ">>, Shown), $)]).

%% The parameters in an endpoint's address: `:id`, `:id::int`, `*rest`. (Its function gets them, and what the query or
%% the body holds, as one map.)
route_params(Pattern) ->
    [#{<<"name">> => Name, <<"type">> => Type, <<"optional">> => false}
     || Seg <- binary:split(Pattern, <<"/">>, [global, trim_all]),
        {Name, Type} <- case Seg of
            <<":", Rest/binary>> ->
                case binary:split(Rest, <<"::">>) of
                    [N, T] -> [{N, T}];
                    [N] -> [{N, <<"string">>}]
                end;
            <<"*", Rest/binary>> -> [{Rest, <<"string">>}];
            _ -> []
        end].

%% Which files' browser code calls each server function
callers(Project, Cfg) ->
    lists:foldl(fun(#{file := File, meta := Meta}, Acc) ->
        lists:foldl(fun(Fqn, A) ->
            maps:update_with(Fqn, fun(L) -> lists:usort([rel(Cfg, File) | L]) end, [rel(Cfg, File)], A)
        end, Acc, [to_bin(F) || F <- maps:get(rpc_calls, Meta, [])])
    end, #{}, maps:get(compiled, Project, [])).

module_files(Project) ->
    maps:from_list([{M, F} || #{module := M, file := F} <- maps:get(compiled, Project, [])]).

%% The annotations that guard a page, endpoint or function, as they are written
describe(Meta) ->
    Auth = case maps:get(auth, Meta, undefined) of
        undefined -> [];
        false -> [];
        A -> [iolist_to_binary(io_lib:format("-auth(~0tp)", [A]))]
    end,
    Perms = [<<"-permission(<<\"", P/binary, "\">>)">> || P <- [to_bin(X) || X <- maps:get(permission, Meta, [])]],
    Rate = case maps:get(rate_limit, Meta, undefined) of
        #{max := Max} = R -> [iolist_to_binary(io_lib:format("-rate_limit({~p, ~p})", [Max, maps:get(window, R, 60)]))];
        _ -> []
    end,
    Mws = [<<"-middleware(", (middleware_name(M))/binary, ")">> || M <- maps:get(middleware, Meta, [])],
    Admin = case maps:get(admin, Meta, undefined) of undefined -> []; _ -> [<<"-admin(...)">>] end,
    Auth ++ Perms ++ Rate ++ Mws ++ Admin.

middleware_name(F) when is_function(F) ->
    {module, M} = erlang:fun_info(F, module),
    {name, N} = erlang:fun_info(F, name),
    {arity, A} = erlang:fun_info(F, arity),
    iolist_to_binary(io_lib:format("fun ~ts:~ts/~p", [M, N, A]));
middleware_name({M, F}) -> iolist_to_binary(io_lib:format("~ts:~ts/2", [M, F]));
middleware_name(M) when is_atom(M) -> atom_to_binary(M, utf8);
middleware_name(Other) -> iolist_to_binary(io_lib:format("~0tp", [Other])).

services(_Req, #{config := Cfg}) ->
    Funs = [F || #{service := #{name := _}} = F <- lyn_server_registry:all_fns()],
    Signed = Cfg#lyn_config.service_secret =/= <<>> orelse Cfg#lyn_config.secret =/= <<>>,
    Services = [begin
                    %% (without an address its functions run here)
                    Url = case V of #{<<"url">> := U0} when is_binary(U0) -> U0; U0 when is_binary(U0) -> U0; _ -> <<>> end,
                    #{<<"name">> => N, <<"url">> => Url, <<"urls">> => [X || X <- [Url], X =/= <<>>], <<"replicas">> => 1,
                      <<"prefixes">> => [maps:get(fqn, F) || #{service := #{name := SN}} = F <- Funs, to_bin(SN) =:= to_bin(N)],
                      <<"timeoutSeconds">> => 15, <<"retries">> => 0, <<"signed">> => Signed}
                end || {N, V} <- lists:sort(maps:to_list(lyn_service:all()))],
    Self = case os:getenv("LYN_SERVICE_NAME") of
        false -> case Cfg#lyn_config.name of undefined -> <<"app">>; Name -> Name end;
        S -> unicode:characters_to_binary(S)
    end,
    json(#{<<"self">> => Self, <<"services">> => Services}).

middlewares(_Req, #{config := Cfg, router := Router}) ->
    Row = fun(Kind, Method, Target, Symbol, Meta) ->
        Attrs = describe(Meta),
        #{<<"kind">> => Kind, <<"method">> => Method, <<"target">> => Target, <<"symbol">> => Symbol,
          <<"middlewares">> => Attrs,
          <<"protected">> => lists:any(fun(A) -> binary:match(A, [<<"-auth(">>, <<"-permission(">>]) =/= nomatch end, Attrs)}
    end,
    Matrix = [Row(<<"page">>, <<"GET">>, maps:get(pattern, P), maps:get(fqn, P), P) || P <- lyn_router:all_pages(Router)]
        ++ [Row(<<"endpoint">>, maps:get(method, E), maps:get(pattern, E), maps:get(fqn, E), E) || E <- lyn_router:all_endpoints(Router)]
        ++ [Row(<<"rpc">>, <<"RPC">>, <<(maps:get(fqn, F))/binary, "()">>, maps:get(fqn, F), F) || F <- server_functions()],
    json(#{
        <<"global">> => [middleware_name(M) || M <- Cfg#lyn_config.middlewares],
        <<"builtin">> => [
            #{<<"name">> => <<"Security headers">>, <<"usage">> => <<"(always on; \"csp\" in lyn.json adds a Content-Security-Policy)">>,
              <<"description">> => <<"X-Content-Type-Options, X-Frame-Options, Referrer-Policy and Cross-Origin-Opener-Policy on every response, HSTS over HTTPS in production">>},
            #{<<"name">> => <<"Same-site check">>, <<"usage">> => <<"(always on)">>,
              <<"description">> => <<"Requests that change something must come from this site (Sec-Fetch-Site, Origin, or the session's CSRF token)">>},
            #{<<"name">> => <<"-auth">>, <<"usage">> => <<"-auth(true). or -auth(<<\"admin\">>).">>,
              <<"description">> => <<"Requires a signed-in user, and the role when given (redirect on pages, 401/403 on endpoints and RPC)">>},
            #{<<"name">> => <<"-permission">>, <<"usage">> => <<"-permission(<<\"posts.edit\">>).">>,
              <<"description">> => <<"Requires a permission (lyn_permissions roles and policies, and the Admin Console's roles)">>},
            #{<<"name">> => <<"-rate_limit">>, <<"usage">> => <<"-rate_limit({60, 60}).">>,
              <<"description">> => <<"Per-visitor rate limit (max calls per window in seconds), HTTP 429 with Retry-After">>},
            #{<<"name">> => <<"-middleware">>, <<"usage">> => <<"-middleware(my_middleware).">>,
              <<"description">> => <<"Runs your own middleware (a module with call/2, {Module, Function} or fun(Req, Next)) before a page, endpoint or function">>}
        ],
        <<"routes">> => Matrix
    }).

%% ---------------------------------------------------------------------------------------------
%% Impersonation and .env

impersonation_state(Extra) ->
    maps:merge(#{
        <<"currentUser">> => case lyn_auth:user() of User when is_map(User) -> lyn_dev_json:row(lyn_auth:with_id(User)); _ -> null end,
        <<"isImpersonating">> => lyn_auth:is_impersonating(),
        <<"impersonatorId">> => lyn_dev_json:cell(lyn_auth:impersonator_id())
    }, Extra).

%% (409, "the app decides itself who is signed in", isn't an answer of this port: the session of a browser always comes
%% before an access token, so Studio can switch the account of every app)
impersonate_start(Req, _Project) ->
    Body = lyn_dev_json:body(Req),
    Id = lyn_dev_json:id(Body),
    Email = lyn_dev_json:trimmed(<<"email">>, Body),
    Id =:= null andalso Email =:= <<>> andalso
        lyn_dev_json:refuse(400, <<"Specify an account id or email to impersonate">>),
    %% Nothing about the session changes before there is an account to change to
    case lyn_auth:find_account(Id, Email) of
        undefined ->
            Who = case Id of null -> [<<"the email '">>, Email]; _ -> [<<"the id '">>, to_text(Id)] end,
            lyn_dev_json:refuse(404, iolist_to_binary([<<"No account with ">>, Who, $']));
        Account ->
            lyn_auth:impersonate(Account),
            json(impersonation_state(#{<<"ok">> => true}))
    end.

env_reveal(Req, _Project) ->
    Key = lyn_dev_json:text(<<"key">>, lyn_dev_json:body(Req)),
    case lyn_config:dotenv_value(Key) of
        undefined -> error_json(<<"Unknown .env variable">>, 404);
        Value -> json(#{<<"key">> => Key, <<"value">> => Value})
    end.

%% ---------------------------------------------------------------------------------------------
%% Database

need_db() -> need_db(default).

need_db(default) -> lyn_db:is_connected() orelse not_connected();
need_db(_) -> true.

%% A statement or a migration may be the app's first, which makes the file of the database that its settings name. The
%% built-in name of the file is none that the app chose: nothing is made for it.
need_named_db(default, Cfg) -> lyn_db:is_connected() orelse lyn_config:names_database(Cfg) orelse not_connected();
need_named_db(_, _) -> true.

not_connected() -> lyn_dev_json:refuse(400, <<"Database is not connected">>).

%% The connection that a request names in its query or body, by the names the app's connections have
connection(Fields) ->
    case lyn_dev_json:text(<<"connection">>, Fields) of
        <<>> -> default;
        Name ->
            case lyn_db:registered(Name) of
                {ok, Conn} -> Conn;
                error -> lyn_dev_json:refuse(404, <<"No connection is called \"", (lyn_mask:cut(lyn_json:sanitize_utf8(Name), 100))/binary, "\"">>)
            end
    end.

%% (from what is registered: nothing is opened to list them)
db_connections(_Req, _Project) ->
    Names = [lyn_db:to_text(C) || C <- lyn_db:connections()],
    json(#{<<"default">> => case lyn_db:is_connected() of true -> <<"default">>; false -> null end,
           <<"connections">> => [#{<<"name">> => N, <<"driver">> => <<"sqlite">>} || N <- Names]}).

columns(Conn, Table) ->
    [#{<<"name">> => maps:get(<<"name">>, C), <<"type">> => maps:get(<<"type">>, C, <<>>),
       <<"nullable">> => maps:get(<<"notnull">>, C, 0) =:= 0, <<"default">> => maps:get(<<"dflt_value">>, C, null),
       <<"pk">> => maps:get(<<"pk">>, C, 0) > 0} || C <- lyn_db:query(Conn, <<"PRAGMA table_info(", (quote(Table))/binary, ")">>, [])].

count(Conn, Table) ->
    [#{<<"n">> := N}] = lyn_db:query(Conn, <<"SELECT COUNT(*) AS n FROM ", (quote(Table))/binary>>, []),
    N.

quote(Name) -> <<"\"", (binary:replace(Name, <<"\"">>, <<"\"\"">>, [global]))/binary, "\"">>.

db_tables(#lyn_req{query = Q}, _Project) ->
    Conn = connection(Q),
    case Conn =/= default orelse lyn_db:is_connected() of
        false -> json(#{<<"connected">> => false, <<"tables">> => []});
        true ->
            json(#{<<"connected">> => true, <<"driver">> => <<"sqlite">>,
                   <<"tables">> => [table_info(Conn, T) || T <- lyn_db:tables(Conn)]})
    end.

%% One table that can't be read (a missing extension, a damaged page) doesn't hide the others. Only the default
%% connection's rows are counted: another one may be a reporting database with tables of billions.
table_info(Conn, T) ->
    try #{<<"name">> => T, <<"rows">> => case Conn of default -> count(Conn, T); _ -> null end, <<"columns">> => columns(Conn, T)}
    catch error:{sql_error, _, _, _} = Why -> #{<<"name">> => T, <<"rows">> => null, <<"columns">> => [], <<"error">> => lyn_mask:reason(Why)}
    end.

db_rows(#lyn_req{query = Q}, _Project) ->
    Conn = connection(Q),
    need_db(Conn),
    Table = maps:get(<<"table">>, Q, <<>>),
    lists:member(Table, lyn_db:tables(Conn)) orelse lyn_dev_json:refuse(404, <<"Unknown table">>),
    %% (SQLite's numbers end at 2^63: a page behind the last one is empty, whatever its number)
    Page = max(1, min(1000000000000, int(maps:get(<<"page">>, Q, <<"1">>), 1))),
    PerPage = max(1, min(100, int(maps:get(<<"perPage">>, Q, <<"25">>), 25))),
    Total = count(Conn, Table),
    Last = max(1, (Total + PerPage - 1) div PerPage),
    Items = lyn_db:query(Conn, <<"SELECT * FROM ", (quote(Table))/binary, " LIMIT ? OFFSET ?">>, [PerPage, (Page - 1) * PerPage]),
    json(#{<<"items">> => [lyn_dev_json:row(I) || I <- Items], <<"total">> => Total, <<"page">> => Page, <<"perPage">> => PerPage,
           <<"lastPage">> => Last, <<"hasMore">> => Page < Last, <<"columns">> => columns(Conn, Table)}).

db_query(Req, #{config := Cfg}) ->
    Body = lyn_dev_json:body(Req),
    Conn = connection(Body),
    need_named_db(Conn, Cfg),
    Sql = lyn_dev_json:trimmed(<<"sql">>, Body),
    AllowWrite = lyn_dev_json:flag(<<"allowWrite">>, Body),
    Sql =:= <<>> andalso lyn_dev_json:refuse(400, <<"SQL query is required">>),
    T0 = erlang:monotonic_time(microsecond),
    Ms = fun() -> round((erlang:monotonic_time(microsecond) - T0) / 10) / 100 end,
    case lyn_sql_guard:problem(Sql) of
        undefined ->
            #{rows := Rows, count := Count} = run_sql(fun() -> lyn_sql_guard:read(Conn, Sql) end),
            json(#{<<"type">> => <<"select">>, <<"rows">> => [lyn_dev_json:row(R) || R <- Rows], <<"count">> => Count, <<"durationMs">> => Ms()});
        Why when not AllowWrite ->
            error_json(<<"Not run, because ", Why/binary, ". To run it anyway, enable \"Allow write queries\"">>, 403);
        _ ->
            Affected = run_sql(fun() -> maps:get(changes, lyn_db:execute(Conn, Sql, [])) end),
            json(#{<<"type">> => <<"statement">>, <<"affected">> => Affected, <<"durationMs">> => Ms()})
    end.

%% What the database says of a statement is a 500 (its message, masked), also when it can't be read at all. A statement
%% that leaves a transaction open is taken back.
run_sql(Fun) ->
    try Fun() of
        Result ->
            lyn_db:left_open() =:= [] orelse
                lyn_dev_json:refuse(422, <<"This began a transaction and didn't end it, so it was taken back: write to the database in one statement">>),
            Result
    catch
        %% (a mistake in what the developer typed isn't one for the server's log)
        error:{sql_error, _, _, _} = Why ->
            _ = lyn_db:left_open(),
            lyn_dev_json:refuse(500, lyn_mask:reason(Why))
    end.

migrations_dir(Cfg) -> lyn_config:resolve_path(Cfg, Cfg#lyn_config.migrations_dir).

%% (a look at them compiles no file and makes no table)
migration_status(Conn, Cfg) ->
    Files = lyn_migrator:names(migrations_dir(Cfg)),
    Ran = maps:from_list([{N, R} || #{<<"name">> := N} = R <- lyn_migrator:ran(Conn)]),
    [case maps:find(N, Ran) of
         {ok, R} -> #{<<"migration">> => N, <<"status">> => <<"ran">>, <<"batch">> => maps:get(<<"batch">>, R), <<"ran_at">> => maps:get(<<"ran_at">>, R)};
         error -> #{<<"migration">> => N, <<"status">> => <<"pending">>, <<"batch">> => null, <<"ran_at">> => null}
     end || N <- lists:usort(Files ++ maps:keys(Ran))].

%% Migrations in Erlang call lyn_db themselves, which is the default connection. Nothing stands in for that, as another
%% request may be using it: with one of them in the folder, Studio runs none on another connection.
runnable(default, _) -> true;
runnable(_, Cfg) -> lyn_migrator:portable(migrations_dir(Cfg)).

need_runnable(Conn, Cfg) ->
    runnable(Conn, Cfg) orelse lyn_dev_json:refuse(422, <<"This app's migrations run on the default connection only">>).

migrations(#lyn_req{query = Q}, #{config := Cfg}) ->
    Conn = connection(Q),
    case Conn =/= default orelse lyn_db:is_connected() of
        false -> json(#{<<"connected">> => false, <<"migrations">> => []});
        true -> json(#{<<"connected">> => true, <<"directory">> => migrations_dir(Cfg), <<"runnable">> => runnable(Conn, Cfg),
                       <<"migrations">> => migration_status(Conn, Cfg)})
    end.

migrations_run(Req, #{config := Cfg}) ->
    Conn = connection(lyn_dev_json:body(Req)),
    need_named_db(Conn, Cfg),
    need_runnable(Conn, Cfg),
    #{applied := Applied} = lyn_migrator:migrate(Conn, migrations_dir(Cfg)),
    json(#{<<"ok">> => true, <<"applied">> => Applied, <<"migrations">> => migration_status(Conn, Cfg)}).

migrations_rollback(Req, #{config := Cfg}) ->
    Conn = connection(lyn_dev_json:body(Req)),
    need_db(Conn),
    need_runnable(Conn, Cfg),
    #{rolled_back := Rolled} = lyn_migrator:rollback(Conn, migrations_dir(Cfg), 1),
    json(#{<<"ok">> => true, <<"rolledBack">> => Rolled, <<"migrations">> => migration_status(Conn, Cfg)}).

%% ---------------------------------------------------------------------------------------------
%% Activity: the Live Hub, scheduled tasks, sent mail. (This port has no durable workflows and no tracing.)

-define(PAYLOAD_SHOWN, 8192).
-define(PAYLOAD_SENT, 65536).
-define(PAYLOAD_DEPTH, 512).

live(_Req, _Project) ->
    #{transport := Transport, channels := Channels, events := Events} = lyn_live:overview(#{events => 50, channels => 200}),
    json(#{
        <<"transport">> => Transport, <<"scope">> => <<"process">>, <<"history">> => <<"all">>, <<"payloads">> => true, <<"error">> => null,
        <<"channels">> => [#{<<"name">> => N, <<"pattern">> => P, <<"subscribers">> => S} || {N, P, S} <- Channels],
        <<"events">> => [#{<<"id">> => Id, <<"channel">> => C, <<"event">> => null, <<"payload">> => payload_text(P), <<"createdAt">> => Ts div 1000}
                         || #{<<"id">> := Id, <<"channel">> := C, <<"payload">> := P, <<"ts">> := Ts} <- Events]
    }).

%% The JSON that a page following the channel gets
payload_text(Payload) ->
    Text = try lyn_json:encode(Payload) catch error:_ -> unicode:characters_to_binary(io_lib:format("~0tp", [Payload])) end,
    {Shown, _} = lyn_mask:start(Text, ?PAYLOAD_SHOWN),
    Shown.

live_send(Req, _Project) ->
    Body = lyn_dev_json:body(Req),
    Channel = lyn_dev_json:trimmed(<<"channel">>, Body),
    Text = lyn_dev_json:text(<<"payload">>, Body),
    Channel =:= <<>> andalso lyn_dev_json:refuse(400, <<"A channel is required">>),
    lyn_live:pattern(Channel) andalso
        lyn_dev_json:refuse(422, <<"\"", (lyn_mask:cut(Channel, 100))/binary, "\" stands for many channels: write the name of one">>),
    byte_size(Text) > ?PAYLOAD_SENT andalso lyn_dev_json:refuse(422, <<"\"payload\" is longer than 64 KiB">>),
    _ = lyn_live:publish(Channel, sent_payload(lyn_bytes:trim(Text))),
    json(#{<<"ok">> => true, <<"registered">> => lyn_live:registered(Channel)}).

sent_payload(<<>>) -> null;
sent_payload(Text) ->
    case lyn_json:within_depth(Text, ?PAYLOAD_DEPTH) andalso lyn_json:decode_safe(Text) of
        {ok, Payload} -> Payload;
        _ -> lyn_dev_json:refuse(422, <<"\"payload\" isn't valid JSON">>)
    end.

schedules(_Req, #{config := Cfg}) ->
    Prod = lyn_config:is_prod(Cfg),
    Runs = case Prod of true -> #{}; false -> lyn_activity:runs(lyn_activity:dir(Cfg)) end,
    Now = erlang:system_time(second),
    json(#{<<"scope">> => case Prod of true -> <<"process">>; false -> <<"shared">> end,
           <<"tasks">> => [begin
                               Known = maps:get(lyn_activity:task_key(Name), Runs, #{running => false, last => null}),
                               #{<<"id">> => Name, <<"name">> => Name, <<"description">> => Description, <<"expression">> => lyn_json:sanitize_utf8(Cron),
                                 <<"timezone">> => <<"UTC">>, <<"problem">> => lyn_schedule:problem(Cron), <<"nextRun">> => lyn_schedule:next_run(Cron, Now),
                                 %% (in production nothing notes that a task runs)
                                 <<"running">> => case Prod of true -> null; false -> maps:get(running, Known) end,
                                 <<"lastRun">> => maps:get(last, Known)}
                           end || #{name := Name, cron := Cron, description := Description} <- lyn_schedule:tasks()]}).

schedules_run(Req, #{config := Cfg}) ->
    Id = lyn_dev_json:text(<<"id">>, lyn_dev_json:body(Req)),
    string:trim(Id) =:= <<>> andalso lyn_dev_json:refuse(400, <<"An id is required">>),
    case [N || #{name := N} <- lyn_schedule:tasks(), lyn_dev_json:same_id(N, Id)] of
        [] -> error_json(<<"No task has this id">>, 404);
        [Name | _] ->
            #{status := Status, ms := Ms, error := Error} = lyn_run_now:run(Cfg, Name),
            json(#{<<"ok">> => Status =:= ran orelse Status =:= running, <<"status">> => atom_to_binary(Status), <<"durationMs">> => Ms, <<"error">> => Error})
    end.

mail(_Req, #{config := Cfg}) ->
    json(#{<<"scope">> => <<"shared">>,
           <<"messages">> => [maps:with([<<"id">>, <<"sentAt">>, <<"to">>, <<"recipients">>, <<"subject">>, <<"transport">>, <<"status">>, <<"error">>], M)
                              || M <- lyn_activity:mails(lyn_activity:dir(Cfg))]}).

mail_message(#lyn_req{query = Q}, #{config := Cfg}) ->
    case lyn_dev_json:text(<<"id">>, Q) of
        <<>> -> error_json(<<"An id is required">>, 400);
        Id ->
            case lyn_activity:mail(lyn_activity:dir(Cfg), Id) of
                undefined -> error_json(<<"This mail is no longer kept">>, 404);
                Mail -> json(Mail)
            end
    end.

mail_clear(_Req, #{config := Cfg}) ->
    lyn_activity:clear_mails(lyn_activity:dir(Cfg)),
    json(#{<<"ok">> => true}).

%% ---------------------------------------------------------------------------------------------
%% Queue and cache

queue(_Req, _Project) ->
    Empty = #{<<"jobs">> => [], <<"failed">> => [], <<"progress">> => []},
    case lyn_db:is_connected() of
        false ->
            json(Empty#{<<"connected">> => false, <<"initialized">> => false, <<"stats">> => null});
        true ->
            case lists:member(<<"lyn_jobs">>, lyn_db:tables()) of
                false ->
                    json(Empty#{<<"connected">> => true, <<"initialized">> => false,
                                <<"stats">> => #{<<"pending">> => 0, <<"delayed">> => 0, <<"reserved">> => 0, <<"failed">> => 0, <<"queues">> => #{}}});
                true ->
                    json(#{<<"connected">> => true, <<"initialized">> => true, <<"stats">> => lyn_queue:stats(),
                           <<"jobs">> => lyn_queue:active(50), <<"failed">> => lyn_queue:failed(50), <<"progress">> => lyn_queue:recent_progress(25)})
            end
    end.

queue_work(Req, _Project) ->
    need_db(),
    Body = lyn_dev_json:body(Req),
    Queues = case [string:trim(X) || X <- binary:split(lyn_dev_json:text(<<"queue">>, Body), <<",">>, [global]), string:trim(X) =/= <<>>] of
        [] ->
            case maps:keys(maps:get(<<"queues">>, lyn_queue:stats())) of
                [] -> [<<"default">>];
                Qs -> Qs
            end;
        Named -> Named
    end,
    Max = lyn_dev_json:number(<<"maxJobs">>, Body, 25, 1, 100),
    Processed = lyn_queue:work_some(Queues, Max),
    json(#{<<"ok">> => true, <<"processed">> => Processed, <<"stats">> => lyn_queue:stats()}).

queue_retry(Req, _Project) ->
    case failed_jobs(Req) of
        all -> json(#{<<"ok">> => true, <<"retried">> => lyn_queue:retry_all(), <<"stats">> => lyn_queue:stats()});
        Id ->
            case lyn_queue:retry(Id) of
                {ok, JobId} ->
                    json(#{<<"ok">> => true, <<"retried">> => 1, <<"jobId">> => lyn_dev_json:cell(JobId), <<"stats">> => lyn_queue:stats()});
                {error, not_failed} -> no_failed_job(Id)
            end
    end.

queue_forget(Req, _Project) ->
    case failed_jobs(Req) of
        all -> json(#{<<"ok">> => true, <<"removed">> => lyn_queue:flush_failed(), <<"stats">> => lyn_queue:stats()});
        Id ->
            case lyn_queue:forget(Id) of
                true -> json(#{<<"ok">> => true, <<"removed">> => 1, <<"stats">> => lyn_queue:stats()});
                false -> no_failed_job(Id)
            end
    end.

%% `{"id": 7}` or `{"all": true}`
failed_jobs(Req) ->
    need_db(),
    Body = lyn_dev_json:body(Req),
    case lyn_dev_json:flag(<<"all">>, Body) of
        true -> all;
        false ->
            case lyn_dev_json:row_id(Body) of
                null -> lyn_dev_json:refuse(400, <<"Specify a failed job id or all=true">>);
                Id -> Id
            end
    end.

no_failed_job(Id) ->
    lyn_dev_json:refuse(404, <<"There is no failed job ", (integer_to_binary(Id))/binary, ": it was retried or removed already">>).

%% The keys of the cache, not the values: those may be what one visitor saw
cache(_Req, _Project) ->
    Base = #{<<"store">> => lyn_cache:store(), <<"now">> => erlang:system_time(second)},
    case lyn_cache:entries(200) of
        {ok, Entries} -> json(Base#{<<"listed">> => true, <<"error">> => null, <<"entries">> => Entries});
        {error, Why} -> json(Base#{<<"listed">> => false, <<"entries">> => [], <<"error">> => lyn_mask:reason(Why)});
        unlisted -> json(Base#{<<"listed">> => false, <<"entries">> => [], <<"error">> => null})
    end.

cache_forget(Req, _Project) ->
    case lyn_dev_json:text(<<"key">>, lyn_dev_json:body(Req)) of
        <<>> -> error_json(<<"Missing key">>, 422);
        Key -> cache_done(lyn_cache:try_forget(Key))
    end.

cache_done(ok) -> json(#{<<"ok">> => true});
cache_done({error, Why}) -> error_json(lyn_mask:reason(Why), 500).

%% ---------------------------------------------------------------------------------------------
%% UI kit, shared components, CRUD generator

ui_catalog(_Req, #{config := Cfg} = Project) ->
    Catalog = [(maps:with([<<"name">>, <<"version">>, <<"category">>, <<"description">>, <<"tags">>], C))
                   #{<<"installed">> => lyn_ui_kit:installed(Cfg, maps:get(<<"name">>, C))} || C <- lyn_ui_kit:catalog()],
    Tables = case lyn_db:is_connected() of
        true -> [T || T <- safe(fun lyn_db:tables/0, []), not is_internal_table(T)];
        false -> []
    end,
    json(#{<<"catalog">> => Catalog, <<"componentsDir">> => components_dir(Cfg),
           <<"componentsNamespace">> => lyn_ui_kit:components_module(Cfg), <<"tables">> => Tables,
           <<"files">> => lists:sort([rel(Cfg, F) || F <- project_files(Project)])}).

is_internal_table(T) ->
    string:prefix(T, <<"lyn_">>) =/= nomatch orelse string:prefix(T, <<"_lyn_">>) =/= nomatch.

components_dir(Cfg) -> rel(Cfg, lyn_ui_kit:components_dir(Cfg)).

project_files(#{files := Files}) -> Files.

repo_branch(Fields) ->
    Repo = case lyn_dev_json:trimmed(<<"repo">>, Fields) of <<>> -> lyn_ui_kit:default_repo(); R -> R end,
    Branch = case lyn_dev_json:trimmed(<<"branch">>, Fields) of <<>> -> <<"main">>; B -> B end,
    {Repo, Branch}.

installed_safe(Cfg, Name) ->
    try lyn_ui_kit:installed(Cfg, Name) catch _:_ -> false end.

ui_remote(#lyn_req{query = Q}, #{config := Cfg}) ->
    {Repo, Branch} = repo_branch(Q),
    CacheDir = unicode:characters_to_list(lyn_config:resolve_path(Cfg, Cfg#lyn_config.cache_dir)),
    Data = lyn_ui_kit:remote_list(Repo, Branch, CacheDir, maps:get(<<"refresh">>, Q, <<"0">>) =:= <<"1">>),
    Items = [I#{<<"installed">> => installed_safe(Cfg, maps:get(<<"name">>, I))} || I <- maps:get(<<"items">>, Data)],
    json(Data#{<<"items">> => Items, <<"componentsDir">> => components_dir(Cfg),
               <<"componentsNamespace">> => lyn_ui_kit:components_module(Cfg)}).

ui_remote_preview(#lyn_req{query = Q}, _Project) ->
    {Repo, Branch} = repo_branch(Q),
    case lyn_dev_json:trimmed(<<"file">>, Q) of
        <<>> -> error_json(<<"File parameter is required">>, 400);
        File -> json(maps:remove(<<"raw">>, lyn_ui_kit:remote_preview(File, Repo, Branch)))
    end.

%% A remote component with its demo as a page, for the sandboxed frame in Studio's page. Their code never runs in this
%% process: see lyn_remote_demo.
ui_remote_demo(#lyn_req{query = Q}, _Project) ->
    Answer = fun(Text, Status, Type) ->
        lyn_response:new(Text, Status, (lyn_remote_demo:headers())#{<<"content-type">> => <<Type/binary, "; charset=utf-8">>})
    end,
    try
        {Repo, Branch} = repo_branch(Q),
        File = lyn_dev_json:trimmed(<<"file">>, Q),
        Demo = lyn_dev_json:trimmed(<<"demo">>, Q),
        (File =:= <<>> orelse Demo =:= <<>>) andalso
            lyn_dev_json:refuse(400, <<"Both file and demo parameters are required">>),
        #{<<"source">> := Component, <<"commit">> := Commit} = lyn_ui_kit:remote_preview(File, Repo, Branch),
        %% (the demo as it is at the component's commit, wherever the branch points by now)
        #{<<"source">> := DemoSource} = lyn_ui_kit:remote_preview(Demo, Repo, Commit),
        Title = <<(lyn_source_file:name(File))/binary, " Demo">>,
        Answer(lyn_remote_demo:render(Component, DemoSource, Title), 200, <<"text/html">>)
    catch
        throw:{bad_request, Status, Message} -> Answer(Message, Status, <<"text/plain">>);
        error:{ui_kit, Message} -> Answer(lyn_mask:message(Message), 500, <<"text/plain">>)
    end.

ui_remote_install(Req, #{config := Cfg}) ->
    Body = lyn_dev_json:body(Req),
    {Repo, Branch} = repo_branch(Body),
    File = lyn_dev_json:trimmed(<<"file">>, Body),
    Force = lyn_dev_json:flag(<<"force">>, Body),
    File =:= <<>> andalso lyn_dev_json:refuse(400, <<"Component file is required">>),
    %% The commit the user looked at, not whatever the branch points to by now
    Commit = case lyn_dev_json:text(<<"commit">>, Body) of
        <<>> -> undefined;
        C ->
            case re:run(C, <<"^(?:[0-9a-f]{40}|[0-9a-f]{64})\\z">>) of
                {match, _} -> C;
                nomatch -> lyn_dev_json:refuse(422, <<"\"commit\" must be a full commit id (40 or 64 hexadecimal digits)">>)
            end
    end,
    Installed = lyn_ui_kit:remote_install(File, Repo, Branch, Commit, {Cfg, Force}),
    json(#{<<"ok">> => true, <<"path">> => rel(Cfg, maps:get(<<"path">>, Installed)),
           <<"namespace">> => lyn_ui_kit:components_module(Cfg),
           <<"commit">> => maps:get(<<"commit">>, Installed), <<"sha256">> => maps:get(<<"sha256">>, Installed)}).

ui_add(Req, #{config := Cfg}) ->
    Body = lyn_dev_json:body(Req),
    Force = lyn_dev_json:flag(<<"force">>, Body),
    case lyn_dev_json:trimmed(<<"name">>, Body) of
        <<>> -> error_json(<<"Component name is required">>, 400);
        Name ->
            Path = lyn_ui_kit:add(Name, Cfg, Force),
            json(#{<<"ok">> => true, <<"path">> => rel(Cfg, Path), <<"namespace">> => lyn_ui_kit:components_module(Cfg)})
    end.

ui_crud(Req, #{config := Cfg}) ->
    Body = lyn_dev_json:body(Req),
    Options = #{
        fields => lyn_dev_json:trimmed(<<"fields">>, Body),
        virtual => lyn_dev_json:flag(<<"virtual">>, Body),
        auth => lyn_dev_json:flag(<<"auth">>, Body),
        public => lyn_dev_json:flag(<<"public">>, Body),
        force => lyn_dev_json:flag(<<"force">>, Body)
    },
    case lyn_dev_json:trimmed(<<"model">>, Body) of
        <<>> -> error_json(<<"Model or table name is required">>, 400);
        Model ->
            Res = lyn_crud:generate(Model, Cfg, Options),
            json(#{<<"ok">> => true, <<"path">> => rel(Cfg, maps:get(path, Res)), <<"component">> => maps:get(component, Res),
                   <<"table">> => maps:get(table, Res), <<"route">> => maps:get(route, Res), <<"mode">> => maps:get(mode, Res)})
    end.

%% Only the project's own source files
ui_export(Req, #{config := Cfg} = Project) ->
    Body = lyn_dev_json:body(Req),
    Meta = maps:from_list([{K, V} || {K, Key} <- [{name, <<"name">>}, {version, <<"version">>}, {author, <<"author">>}, {description, <<"description">>}],
                                     V <- [lyn_dev_json:trimmed(Key, Body)], V =/= <<>>]),
    RelFile = string:trim(lyn_dev_json:trimmed(<<"file">>, Body), leading, "/\\"),
    (RelFile =:= <<>> orelse binary:match(RelFile, [<<"..">>, <<0>>]) =/= nomatch)
        andalso lyn_dev_json:refuse(400, <<"Valid project .lyne or .lerl file is required">>),
    Root = filename:absname(unicode:characters_to_list(Cfg#lyn_config.root)),
    Abs = filename:absname(filename:join(Root, unicode:characters_to_list(RelFile))),
    Known = [filename:absname(unicode:characters_to_list(to_bin(F))) || F <- project_files(Project)],
    %% (the name as the project has it, when the system takes small and capital letters, or both ways to write an accent,
    %% for the same)
    case [F || F <- Known, F =:= Abs orelse string:equal(F, Abs, true, nfc), {ok, This} <- [plain_file(F)], F =:= Abs orelse {ok, This} =:= plain_file(Abs)] of
        [] -> error_json(<<"Only .lyne and .lerl files inside configured project sources can be exported">>, 404);
        [Found | _] -> json(#{<<"ok">> => true, <<"bundle">> => lyn_ui_kit:export(Found, Meta)})
    end.

%% A file of its own, not a link (to a file outside the project), and still there: which one it is
plain_file(Path) ->
    case file:read_link_info(Path) of
        {ok, #file_info{type = regular, major_device = Disk, inode = N}} -> {ok, {Disk, N}};
        _ -> none
    end.

ui_install(Req, #{config := Cfg}) ->
    Body = lyn_dev_json:body(Req),
    Force = lyn_dev_json:flag(<<"force">>, Body),
    case lyn_dev_json:trimmed(<<"bundle">>, Body) of
        <<>> -> error_json(<<"Paste a .lyn-ui.json bundle to install">>, 400);
        Json ->
            Path = lyn_ui_kit:install(Json, Cfg, Force),
            json(#{<<"ok">> => true, <<"path">> => rel(Cfg, Path), <<"namespace">> => lyn_ui_kit:components_module(Cfg)})
    end.

diagnostics(_Req, #{config := Cfg}) ->
    #{total := Total, files := Files, errors := Errors} = lyn_project:check_all(Cfg),
    Problems = [#{<<"message">> => lyn_mask:secrets(to_text(maps:get(message, E, <<>>))), <<"file">> => rel(Cfg, to_bin(maps:get(file, E, F))),
                  <<"line">> => maps:get(line, E, 0), <<"column">> => maps:get(column, E, 0)} || {F, E} <- Errors],
    %% One row for each file, and one for any other that a problem names (lyn.json, app/bootstrap.erl)
    Counts = lists:foldl(fun(#{<<"file">> := F}, Acc) -> maps:update_with(F, fun(N) -> N + 1 end, 1, Acc) end,
                         maps:from_list([{rel(Cfg, F), 0} || F <- Files]), Problems),
    Checked = lists:sort(fun({F1, N1}, {F2, N2}) -> {-N1, F1} =< {-N2, F2} end, maps:to_list(Counts)),
    json(#{<<"files">> => Total, <<"problems">> => Problems,
           <<"checked">> => [#{<<"file">> => F, <<"errors">> => N, <<"warnings">> => 0} || {F, N} <- Checked]}).

%% ---------------------------------------------------------------------------------------------

json(Map) ->
    lyn_response:new(lyn_json:encode(Map), 200, headers()).

%% (every message goes through the one function that takes secrets out)
error_json(Msg, Status) ->
    lyn_response:new(lyn_json:encode(#{<<"error">> => lyn_mask:message(Msg)}), Status, headers()).

headers() ->
    #{<<"content-type">> => <<"application/json; charset=utf-8">>, <<"cache-control">> => <<"no-store">>,
      <<"x-content-type-options">> => <<"nosniff">>}.

safe(Fun, Default) ->
    try Fun() catch _:_ -> Default end.

%% (a query's value is text)
int(V, D) -> try binary_to_integer(string:trim(V)) catch _:_ -> D end.

rel(#lyn_config{root = Root0}, Path0) ->
    Root = unicode:characters_to_binary(filename:absname(unicode:characters_to_list(Root0))),
    Path = unicode:characters_to_binary(filename:absname(Path0)),
    case string:prefix(Path, <<Root/binary, "/">>) of
        nomatch -> to_bin(Path0);
        R -> R
    end.

to_text(B) when is_binary(B) -> B;
to_text(I) when is_integer(I) -> integer_to_binary(I).

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).
