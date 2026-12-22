-module(lyn_http_app).

%% Central HTTP request dispatcher for Lyn Erlang:
%%   1. Session hydration + CSRF token setup + Profiler start
%%   2. `/_lyn/health`, `/_lyn/runtime.js`, `/_lyn/nav.js`, `/_lyn/hmr.js`
%%   3. `/_lyn/hmr` (SSE), `/_lyn/live` (real SSE push + polling JSON fallback)
%%   4. `/_lyn/rpc`: same-site calls to functions that browser code uses, and signed calls from other services
%%   5. `/_lyn/studio*` (development, this computer only), `/_lyn/admin*` (permission-gated)
%%   6. `/_lyn/oauth/*`, `/_lyn/files/*` (signed storage URLs), `/_lyn/upload`
%%   7. Static files in `public/` (dotfile, path-traversal, and symlink protected!)
%%   8. Custom `-route(...)` JSON/multipart endpoints
%%   9. File-based & `-page(...)` `.lyne` pages + nested layouts + custom 404

-include("lyn.hrl").

-export([answer/2, handle/2, try_static/3]).

-define(MIME_TYPES, #{
    <<".html">> => <<"text/html; charset=utf-8">>,
    <<".css">> => <<"text/css; charset=utf-8">>,
    <<".js">> => <<"application/javascript; charset=utf-8">>,
    <<".mjs">> => <<"application/javascript; charset=utf-8">>,
    <<".json">> => <<"application/json; charset=utf-8">>,
    <<".svg">> => <<"image/svg+xml">>,
    <<".png">> => <<"image/png">>,
    <<".jpg">> => <<"image/jpeg">>,
    <<".jpeg">> => <<"image/jpeg">>,
    <<".gif">> => <<"image/gif">>,
    <<".webp">> => <<"image/webp">>,
    <<".ico">> => <<"image/x-icon">>,
    <<".woff2">> => <<"font/woff2">>,
    <<".woff">> => <<"font/woff">>,
    <<".txt">> => <<"text/plain; charset=utf-8">>,
    <<".xml">> => <<"application/xml; charset=utf-8">>,
    <<".pdf">> => <<"application/pdf">>,
    <<".csv">> => <<"text/csv; charset=utf-8">>
}).

%% What a server asks for: the project as it is now, or the page about what doesn't compile in it
answer(#lyn_req{path = Path} = Req, #{config := Cfg} = Project0) ->
    try lyn_project:for_request(Path, Project0) of
        Project -> handle(Req, Project)
    catch throw:{lyn_compile_error, Err} -> lyn_error_page:render_compile_error(Err, Cfg)
    end.

handle(#lyn_req{} = ReqIn, #{config := Cfg} = Project) ->
    Req0 = lyn_request:apply_proxies(ReqIn, Cfg),
    lyn_state:clear_req(),
    %% (Studio shows it: nothing is kept where there is no Studio)
    lyn_config:is_prod(Cfg) orelse lyn_profiler:start_request(Req0),
    {Req1, OrigSid} = lyn_auth:hydrate_request(Req0, Cfg),
    lyn_page:set_request(Req1),
    Res0 = guarded(Req1, Cfg, fun() ->
        case Req1#lyn_req.path of
            %% Development tools come before the app's middleware, so that a permissive CORS there can't open them
            <<"/_lyn/studio", _/binary>> -> lyn_studio:handle(Req1, Project);
            <<"/_lyn/hmr">> -> handle_hmr(Req1, Cfg);
            _ -> lyn_pipeline:run(Cfg#lyn_config.middlewares, Req1, fun(R) -> dispatch(R, Project) end)
        end
    end),
    Res1 = lyn_auth:persist_request_session(Req1, Res0, OrigSid, Cfg),
    Res2 = lyn_response:with_security_headers(Res1, Req1#lyn_req.scheme, Cfg),
    lyn_profiler:finish_request(Req1, Res2),
    Res2.

guarded(Req, Cfg, Fun) ->
    try Fun() of
        #lyn_res{} = Res ->
            ok = lyn_response:valid_headers(Res),
            Res;
        Other ->
            error({not_a_response, Other})
    catch
        throw:{lyn_rpc_error, Status, Msg, Errors} ->
            lyn_response:json(#{<<"ok">> => false, <<"error">> => Msg, <<"errors">> => Errors}, Status);
        throw:{lyn_compile_error, Err} ->
            lyn_error_page:render_compile_error(Err, Cfg);
        Class:Reason:Stack ->
            lyn_profiler:record_error(Class, Reason, Stack),
            logger:error("~s ~s failed: ~p:~p~n~p", [Req#lyn_req.method, Req#lyn_req.path, Class, Reason, Stack]),
            case lyn_request:wants_json(Req) of
                true ->
                    Msg = case Cfg#lyn_config.debug of
                        true -> iolist_to_binary(io_lib:format("~p:~p", [Class, Reason]));
                        false -> <<"Internal server error">>
                    end,
                    lyn_response:json(#{<<"ok">> => false, <<"error">> => Msg}, 500);
                false ->
                    lyn_error_page:render_exception(Class, Reason, Stack, Req, Cfg)
            end
    end.

handle_hmr(Req, Cfg) ->
    case Cfg#lyn_config.hot_reload andalso not lyn_config:is_prod(Cfg) andalso lyn_origin:dev_access(Req) of
        true -> lyn_hmr:handle_sse(Req);
        false -> lyn_response:text(<<"Not found">>, 404)
    end.

dispatch(#lyn_req{method = Method, path = Path} = Req, #{config := Cfg, router := Router} = Project) ->
    case Path of
        <<"/_lyn/health">> ->
            lyn_response:json(#{<<"ok">> => true});

        <<"/_lyn/runtime.js">> ->
            serve_runtime_js(<<"lyn">>, Req);
        <<"/_lyn/nav.js">> ->
            serve_runtime_js(<<"nav">>, Req);
        <<"/_lyn/hmr.js">> ->
            serve_runtime_js(<<"hmr">>, Req);

        <<"/_lyn/live">> ->
            lyn_live:handle_http(Req, Cfg);

        <<"/_lyn/rpc">> when Method =:= <<"POST">> ->
            handle_rpc(Req, Cfg);
        <<"/_lyn/rpc">> ->
            lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Method not allowed">>}, 405);

        <<"/_lyn/oauth/", Rest/binary>> ->
            lyn_oauth:handle(Rest, Req, Cfg);

        <<"/_lyn/files/", Key/binary>> ->
            lyn_storage:handle_signed_download(Key, Req, Cfg);

        _ ->
            case lyn_admin:handles(Path) of
                true -> lyn_admin:handle(Req, Project);
                false -> dispatch_app(Req, Project, Cfg, Router)
            end
    end.

dispatch_app(#lyn_req{method = Method, path = Path} = Req, Project, Cfg, Router) ->
    %% 1. Static files in `public/`
    case (Method =:= <<"GET">> orelse Method =:= <<"HEAD">>) of
        true ->
            case try_static(Path, Cfg, Method =:= <<"HEAD">>) of
                {ok, StaticRes} -> StaticRes;
                none -> dispatch_dynamic(Req, Project, Router)
            end;
        false ->
            dispatch_dynamic(Req, Project, Router)
    end.

dispatch_dynamic(#lyn_req{method = Method, path = Path} = Req, Project, Router) ->
    %% 2. Custom `-route(...)` endpoints
    case lyn_router:match_endpoint(Method, Path, Router) of
        {ok, Ep, Params} ->
            handle_endpoint(Ep, Params, Req);
        none ->
            %% 3. `.lyne` pages (GET / HEAD)
            case Method =:= <<"GET">> orelse Method =:= <<"HEAD">> of
                true ->
                    case lyn_router:match_page(Path, Router) of
                        {ok, PageRoute, Params} ->
                            handle_page(PageRoute, Params, Req, Project);
                        none ->
                            {ok, Html404} = lyn_page_renderer:render_not_found(Req, Project),
                            lyn_response:html(Html404, 404)
                    end;
                false ->
                    lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Not found">>}, 404)
            end
    end.

serve_runtime_js(Part, #lyn_req{query = Q}) ->
    Ver = lyn_browser_runtime:version(),
    Code = lyn_browser_runtime:script(Part),
    CC = case maps:get(<<"v">>, Q, undefined) of
        Ver -> <<"public, max-age=31536000, immutable">>;
        _ -> <<"no-cache">>
    end,
    lyn_response:new(Code, 200, #{
        <<"content-type">> => <<"application/javascript; charset=utf-8">>,
        <<"cache-control">> => CC
    }).

%% Two ways in. Another service signs its request and reaches `-service` functions. Everything else is a browser:
%% JSON with `X-Lyn-Rpc: 1` from this site, and it reaches the functions that browser code calls.
handle_rpc(#lyn_req{json = Payload} = Req, Cfg) ->
    case lyn_service:verify_request(Req, Cfg) of
        {ok, SvcReq} ->
            call_fn(service, Payload, SvcReq);
        invalid ->
            lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Invalid service signature">>}, 401);
        none ->
            case {lyn_request:is_json(Req), lyn_request:header(Req, <<"x-lyn-rpc">>), lyn_origin:may_change(Req, sent_token(Req))} of
                {false, _, _} ->
                    lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"RPC requires application/json">>}, 415);
                {true, <<"1">>, true} ->
                    call_fn(browser, Payload, Req);
                _ ->
                    lyn_origin:refuse()
            end
    end.

call_fn(Via, #{<<"fn">> := Fqn} = Payload, Req) ->
    lyn_profiler:set_route(<<"rpc">>, <<"/_lyn/rpc">>, Fqn, #{}),
    lyn_server_registry:respond(Via, Fqn, maps:get(<<"args">>, Payload, []), Req);
call_fn(_, _, _) ->
    lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Invalid RPC payload">>}, 400).

sent_token(#lyn_req{form = Form} = Req) ->
    case lyn_request:header(Req, <<"x-csrf-token">>, <<>>) of
        <<>> -> case Form of #{<<"_csrf">> := T} when is_binary(T) -> T; _ -> <<>> end;
        T -> T
    end.

handle_endpoint(Ep, Params, #lyn_req{method = Method} = Req) ->
    case is_mutating(Method) andalso not lyn_origin:may_change(Req, sent_token(Req)) of
        true -> lyn_origin:refuse();
        false -> run_endpoint(Ep, Params, Req)
    end.

run_endpoint(Ep, Params, Req) ->
    lyn_profiler:set_route(<<"endpoint">>, maps:get(pattern, Ep, null), maps:get(fqn, Ep, null), Params),
    Mws = maps:get(middleware, Ep, []),
    lyn_pipeline:run(Mws, Req#lyn_req{params = Params}, fun(R) ->
        case lyn_server_registry:dispatch_endpoint(Ep, Params, R) of
            {ok, #lyn_res{} = Res} -> Res;
            {ok, Result} -> lyn_response:json(Result, 200);
            {error, Status, Msg, Errors} ->
                lyn_response:json(#{<<"ok">> => false, <<"error">> => Msg, <<"errors">> => Errors}, Status);
            {exception, Class, Reason, Stack} ->
                erlang:raise(Class, Reason, Stack)
        end
    end).

handle_page(Route, Params, Req, #{router := Router} = Project) ->
    lyn_profiler:set_route(<<"page">>, maps:get(pattern, Route, null), maps:get(fqn, Route, null), Params),
    %% The page's guards, and those of the layouts around it
    Parts = lyn_router:layouts_for(Route, Router) ++ [Route],
    case check_page_guards(Parts, Req) of
        {redirect, Url} ->
            lyn_response:redirect(Url, 302);
        {error, Status, Msg} ->
            lyn_response:html(<<"<h1>", (lyn_html:escape(Msg))/binary, "</h1>">>, Status);
        ok ->
            Mws = lists:flatmap(fun(P) -> maps:get(middleware, P, []) end, Parts),
            lyn_pipeline:run(Mws, Req#lyn_req{params = Params}, fun(R) ->
                case lyn_page_renderer:render_page(Route, Params, R, Project) of
                    {ok, Html} -> lyn_response:html(Html, 200);
                    {redirect, Status, Url} -> lyn_response:redirect(Url, Status);
                    {redirect_external, Status, Url} -> lyn_response:redirect_external(Url, Status)
                end
            end)
    end.

check_page_guards([], _Req) -> ok;
check_page_guards([Part | Rest], #lyn_req{user = User} = Req) ->
    case lyn_guard:check(Part, Req) of
        ok -> check_page_guards(Rest, Req);
        {error, 401, _, _} when not is_map(User) ->
            case maps:get(auth, Part, undefined) of
                #{redirect := U} -> {redirect, to_bin(U)};
                _ -> {redirect, <<"/login">>}
            end;
        {error, Status, Msg, _} -> {error, Status, Msg}
    end.

%% Static files from `public/`: no `..`, NUL, backslash or dotfile, and nothing a symlink leads to outside of it
try_static(Path, Cfg, HeadOnly) ->
    PubDir = unicode:characters_to_list(lyn_config:resolve_path(Cfg, Cfg#lyn_config.public_dir)),
    Segs = binary:split(Path, <<"/">>, [global, trim_all]),
    Fine = Segs =/= [] andalso binary:match(Path, [<<0>>, <<"\\">>]) =:= nomatch andalso not hidden(Segs),
    case Fine andalso real_file(PubDir, Segs) of
        {ok, Full} ->
            Ext = string:lowercase(unicode:characters_to_binary(filename:extension(Full))),
            {Body, Size} = case HeadOnly of
                true -> {<<>>, filelib:file_size(Full)};
                false ->
                    {ok, Bin} = file:read_file(Full),
                    {Bin, byte_size(Bin)}
            end,
            {ok, lyn_response:new(Body, 200, #{
                <<"content-type">> => maps:get(Ext, ?MIME_TYPES, <<"application/octet-stream">>),
                <<"content-length">> => integer_to_binary(Size),
                <<"cache-control">> => <<"public, max-age=300">>
            })};
        _ ->
            none
    end.

hidden([<<".well-known">> | Rest]) -> any_dot(Rest);
hidden(Segs) -> any_dot(Segs).

any_dot(Segs) -> lists:any(fun(<<".", _/binary>>) -> true; (_) -> false end, Segs).

real_file(PubDir, Segs) ->
    case unicode:characters_to_list(filename:join(Segs)) of
        Rel when is_list(Rel) -> lyn_path:inside(PubDir, Rel);
        _ -> error
    end.

is_mutating(<<"POST">>) -> true;
is_mutating(<<"PUT">>) -> true;
is_mutating(<<"PATCH">>) -> true;
is_mutating(<<"DELETE">>) -> true;
is_mutating(_) -> false.

to_bin(undefined) -> <<>>;
to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).
