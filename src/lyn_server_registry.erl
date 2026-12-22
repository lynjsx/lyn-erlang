-module(lyn_server_registry).

%% Server function & RPC registry:
%%   - `/_lyn/rpc` answers only functions that are marked `-rpc.`/`-server.` AND that some component calls from
%%     browser code. Anything else (not called, plain, route, admin, service, or not there) gets the same 404.
%%   - `-auth`, `-permission`, `-rate_limit` and `-middleware` apply to every way in
%%   - Microservice forwarding (`-service(...)` with a remote URL), and the way in for signed calls from other
%%     services, which reaches `-service` functions only
%%   - Custom JSON/multipart `-route(...)` endpoint registry

-include("lyn.hrl").

-export([
    register_module/1,
    allow_rpc/1,
    is_allowed_rpc/1,
    callable/1,
    get_fn/1,
    all_fns/0,
    all_rpc_fns/0,
    all_admin_fns/0,
    all_endpoints/0,
    clear/0,
    dispatch_rpc/3,
    dispatch_endpoint/3,
    respond/4,
    invoke/3,
    args_from_map/2,
    snake/1
]).

-define(NS_FN, server_fns).
-define(NS_ALLOW, rpc_allowlist).
-define(NS_EP, endpoints).

register_module(Mod) when is_atom(Mod) ->
    case erlang:function_exported(Mod, '__lyn_meta__', 0) of
        false -> ok;
        true ->
            Meta = Mod:'__lyn_meta__'(),
            lists:foreach(
                fun(#{fqn := Fqn, route := Route} = FnMeta) ->
                    Entry = FnMeta#{module => Mod},
                    lyn_state:put_global(?NS_FN, Fqn, Entry),
                    case Route of
                        #{method := Method, path := Path} ->
                            lyn_state:put_global(?NS_EP, {Method, Path}, Entry);
                        _ -> ok
                    end
                end,
                maps:get(server_functions, Meta, [])
            ),
            lists:foreach(fun allow_rpc/1, maps:get(rpc_calls, Meta, [])),
            ok
    end.

%% The compiler found a call to this function in browser code
allow_rpc(Fqn) ->
    lyn_state:put_global(?NS_ALLOW, to_bin(Fqn), true).

is_allowed_rpc(Fqn) ->
    callable(Fqn) =/= undefined.

callable(Fqn) when is_binary(Fqn) ->
    case lyn_state:get_global(?NS_ALLOW, Fqn, false) of
        true ->
            case get_fn(Fqn) of
                #{rpc := true} = Entry -> Entry;
                _ -> undefined
            end;
        _ -> undefined
    end;
callable(Fqn) when is_atom(Fqn); is_list(Fqn) -> callable(to_bin(Fqn));
callable(_) -> undefined.

get_fn(Fqn) ->
    lyn_state:get_global(?NS_FN, to_bin(Fqn)).

all_fns() ->
    [V || {_K, V} <- lyn_state:list_global(?NS_FN)].

all_rpc_fns() ->
    [V || #{fqn := Fqn} = V <- all_fns(), is_allowed_rpc(Fqn)].

all_admin_fns() ->
    [V || #{admin := A} = V <- all_fns(), A =/= undefined].

all_endpoints() ->
    [V || {_K, V} <- lyn_state:list_global(?NS_EP)].

clear() ->
    lyn_state:clear_global(?NS_FN),
    lyn_state:clear_global(?NS_ALLOW),
    lyn_state:clear_global(?NS_EP),
    ok.

%% For code that wants the bare result: `{ok, Result}`, `{error, Status, Message, Errors}` or
%% `{exception, Class, Reason, Stack}`. Runs the function's guards, not its middleware (see respond/4).
dispatch_rpc(Fqn, Args, #lyn_req{} = Req) ->
    case callable(Fqn) of
        undefined -> not_found();
        Entry -> invoke_entry(Entry, Args, Req)
    end.

not_found() -> {error, 404, <<"Not found">>, #{}}.

%% One function call from outside, as a JSON response: middleware, guards, the call.
%% `Via` says which way in, and so which functions are there at all:
%%   browser  functions called from browser code
%%   service  `-service` functions (the request carries another service's signature)
%%   admin    `-admin` functions (the request passed the console's checks)
%%   studio   every function with an annotation (development on this computer)
respond(Via, Fqn, Args, #lyn_req{} = Req) ->
    case find_for(Via, Fqn) of
        undefined ->
            rpc_response(not_found());
        Entry0 ->
            Entry = Entry0,
            Args1 = case is_map(Args) of true -> args_from_map(Entry, Args); false -> Args end,
            Given = case Via =:= admin andalso is_list(Args1) andalso length(Args1) < maps:get(arity, Entry) of
                true -> pad_or_trim_args(Args1, maps:get(arity, Entry));
                false -> Args1
            end,
            lyn_pipeline:run(maps:get(middleware, Entry, []), Req, fun(R) ->
                rpc_response(invoke_entry(Entry, Given, R))
            end)
    end.

find_for(browser, Fqn) ->
    callable(Fqn);
find_for(Via, Fqn) when is_binary(Fqn) ->
    case {Via, get_fn(Fqn)} of
        {service, #{service := #{name := Name}} = E} ->
            %% Only as the service that the signature names; and it runs here, it isn't passed on again
            case lyn_state:get_req(service_target) =:= Name of
                true -> E#{service => undefined};
                false -> undefined
            end;
        {admin, #{admin := A} = E} when A =/= undefined -> E;
        {studio, #{} = E} -> E;
        _ -> undefined
    end;
find_for(_, _) -> undefined.

rpc_response({ok, #lyn_res{} = Res}) ->
    Res;
rpc_response({ok, Result}) ->
    lyn_response:json(#{<<"ok">> => true, <<"result">> => Result}, 200);
rpc_response({error, Status, Msg, Errors}) ->
    Res = lyn_response:json(#{<<"ok">> => false, <<"error">> => Msg, <<"errors">> => Errors}, Status),
    case Errors of
        #{<<"retry_after">> := S} -> lyn_response:with_header(Res, <<"retry-after">>, S);
        _ -> Res
    end;
rpc_response({exception, Class, Reason, Stack}) ->
    erlang:raise(Class, Reason, Stack).

%% Runs a function's guards and the function itself (not its middleware): `{ok, Result}`, `{error, ...}`, `{exception, ...}`
invoke(Entry, Args, Req) ->
    invoke_entry(Entry, Args, Req).

%% Named arguments (`{"title": ..., "dry_run": ...}`, as the Admin Console sends them) in the function's order: each
%% name is its argument's variable name in snake_case (`DryRun` is `dry_run`), or the variable name itself
args_from_map(#{params := Names, arity := Arity}, Map) when length(Names) =:= Arity ->
    [case maps:find(snake(N), Map) of
         {ok, V} -> V;
         error -> maps:get(N, Map, undefined)
     end || N <- Names];
args_from_map(#{arity := Arity}, _Map) ->
    lists:duplicate(Arity, undefined).

%% `DryRun` -> `dry_run`, `_Req` -> `req`
snake(Name0) ->
    Name = string:trim(to_bin(Name0), leading, "_"),
    S = re:replace(re:replace(Name, <<"([a-z0-9])([A-Z])">>, <<"\\1_\\2">>, [global, {return, binary}]),
                   <<"([A-Z]+)([A-Z][a-z])">>, <<"\\1_\\2">>, [global, {return, binary}]),
    string:lowercase(S).

dispatch_endpoint(Entry, Params, #lyn_req{} = Req) ->
    Arity = maps:get(arity, Entry, 0),
    invoke_entry(Entry, build_endpoint_args(Arity, Params, Req), Req).

invoke_entry(#{arity := Arity, fqn := Fqn} = Entry, Args, Req) when is_list(Args), length(Args) =:= Arity ->
    case lyn_guard:check(Entry, Req) of
        ok ->
            case maybe_forward_service(Entry, Args, Req) of
                {forwarded, Result} -> Result;
                local -> call(Entry, Fqn, Args)
            end;
        Refusal ->
            Refusal
    end;
invoke_entry(#{arity := Arity}, _Args, _Req) ->
    {error, 400, iolist_to_binary(io_lib:format("This function takes ~p argument(s)", [Arity])), #{}}.

call(#{module := Mod, fun_atom := FnAtom}, Fqn, Args) ->
    Start = erlang:monotonic_time(microsecond),
    Took = fun() -> erlang:monotonic_time(microsecond) - Start end,
    try apply(Mod, FnAtom, Args) of
        Res ->
            lyn_profiler:record_rpc(Fqn, Took(), ok),
            {ok, Res}
    catch
        throw:{lyn_rpc_error, Status, Msg, Errors} ->
            lyn_profiler:record_rpc(Fqn, Took(), error),
            {error, Status, Msg, Errors};
        Class:Reason:Stack ->
            lyn_profiler:record_rpc(Fqn, Took(), error),
            {exception, Class, Reason, Stack}
    end.

maybe_forward_service(#{service := #{name := SvcName}, fqn := Fqn}, Args, #lyn_req{user = User}) ->
    case lyn_service:remote_url(SvcName) of
        undefined -> local;
        Url -> {forwarded, lyn_service:call(SvcName, Url, Fqn, Args, User)}
    end;
maybe_forward_service(_, _, _) ->
    local.

build_endpoint_args(0, _Params, _Req) -> [];
build_endpoint_args(1, Params, #lyn_req{json = Json, form = Form, query = Query} = Req) ->
    Merged = maps:merge(maps:merge(Query, Form), Params),
    Arg = case is_map(Json) of
        true -> maps:merge(Merged, Json);
        false -> Merged
    end,
    case maps:size(Arg) > 0 of
        true -> [Arg];
        false -> [Req]
    end;
build_endpoint_args(2, Params, Req) ->
    [Params, Req];
build_endpoint_args(N, Params, Req) ->
    pad_or_trim_args([Params, Req], N).

pad_or_trim_args(Args, Arity) when length(Args) > Arity -> lists:sublist(Args, Arity);
pad_or_trim_args(Args, Arity) -> Args ++ lists:duplicate(Arity - length(Args), undefined).

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(I) when is_integer(I) -> integer_to_binary(I);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
