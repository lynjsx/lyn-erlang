-module(lyn_service).
-compile({no_auto_import, [register/2]}).

%% Microservices Architecture:
%%   - Register remote service endpoints (`register/2`)
%%   - Signed calls between services (`call/4,5`, `verify_request/2`). A signature covers the time, a number used
%%     once, the service it is meant for, the path, the signed-in user and the body, so it can't be sent again, to
%%     another service or for someone else. It opens `-service` functions of that service, nothing more.
%%   - Multi-process service orchestrator (`start_all/1`) that launches service workers automatically

-include("lyn.hrl").

-export([
    register/2,
    remote_url/1,
    all/0,
    call/4, call/5,
    sign/5,
    verify_request/2,
    start_all/1
]).

-define(NS, services).
-define(WINDOW, 60).
-define(PATH, <<"/_lyn/rpc">>).

register(Name, Url) ->
    lyn_state:put_global(?NS, to_bin(Name), to_bin(Url)),
    ok.

remote_url(Name0) ->
    Name = to_bin(Name0),
    case lyn_state:get_global(?NS, Name) of
        undefined ->
            case lyn_project:current() of
                #{config := #lyn_config{services = Svcs}} ->
                    case maps:find(Name, Svcs) of
                        {ok, U} when is_binary(U) -> U;
                        {ok, #{<<"url">> := U}} -> U;
                        _ -> undefined
                    end;
                _ -> undefined
            end;
        Url -> Url
    end.

all() ->
    Global = maps:from_list(lyn_state:list_global(?NS)),
    CfgSvcs = case lyn_project:current() of
        #{config := #lyn_config{services = S}} -> S;
        _ -> #{}
    end,
    maps:merge(CfgSvcs, Global).

%% The headers that sign `Body` for `Service`
sign(Service, Path, User, Body, Key) ->
    Ts = integer_to_binary(erlang:system_time(second)),
    Nonce = hex(crypto:strong_rand_bytes(16)),
    UserBin = case User of
        M when is_map(M) -> base64:encode(lyn_json:encode(M));
        _ -> <<>>
    end,
    #{
        <<"x-lyn-service">> => Service,
        <<"x-lyn-service-ts">> => Ts,
        <<"x-lyn-service-nonce">> => Nonce,
        <<"x-lyn-service-user">> => UserBin,
        <<"x-lyn-service-sig">> => signature(Key, Ts, Nonce, Service, Path, UserBin, Body)
    }.

signature(Key, Ts, Nonce, Service, Path, UserBin, Body) ->
    Parts = [<<"lyn-service-v2">>, Ts, Nonce, Service, Path, UserBin, hex(crypto:hash(sha256, Body))],
    hex(crypto:mac(hmac, sha256, Key, lists:join(<<"\n">>, Parts))).

%% `none`: no service signature on this request. `invalid`: one that doesn't hold.
%% `{ok, Req}`: the request with the user that the calling service passed on.
-spec verify_request(#lyn_req{}, #lyn_config{}) -> none | invalid | {ok, #lyn_req{}}.
verify_request(#lyn_req{body = Body, path = Path} = Req, Cfg) ->
    H = fun(K) -> to_bin(lyn_request:header(Req, K, <<>>)) end,
    case H(<<"x-lyn-service-sig">>) of
        <<>> -> none;
        Sig ->
            [Ts, Nonce, Service, UserBin] = [H(<<"x-lyn-service", K/binary>>) || K <- [<<"-ts">>, <<"-nonce">>, <<>>, <<"-user">>]],
            Key = lyn_config:service_key(Cfg),
            Holds = Key =/= undefined
                andalso recent(Ts)
                andalso byte_size(Nonce) =:= 32
                andalso Service =/= <<>>
                andalso lyn_auth:constant_time_eq(signature(Key, Ts, Nonce, Service, Path, UserBin, Body), Sig)
                andalso element(1, lyn_rate_limit:check(<<"service-nonce:", Nonce/binary>>, 1, 2 * ?WINDOW)) =:= ok,
            case Holds andalso decode_user(UserBin) of
                false -> invalid;
                {ok, User} ->
                    lyn_state:put_req(service_target, Service),
                    lyn_state:put_req(current_user, User),
                    {ok, Req#lyn_req{user = User}}
            end
    end.

recent(Ts) ->
    try abs(erlang:system_time(second) - binary_to_integer(Ts)) =< ?WINDOW
    catch _:_ -> false
    end.

decode_user(<<>>) -> {ok, undefined};
decode_user(B64) ->
    case lyn_json:decode_safe(base64:decode(B64)) of
        {ok, U} when is_map(U) -> {ok, U};
        _ -> {ok, undefined}
    end.

%% Calls a function of another service, as the user who is signed in here
call(Service, Fqn, Args, User) ->
    case remote_url(Service) of
        undefined -> {error, 502, <<"Unknown service">>, #{}};
        Url -> call(Service, Url, Fqn, Args, User)
    end.

call(Service0, BaseUrl, Fqn, Args, User) ->
    Service = to_bin(Service0),
    Key = case lyn_project:current() of
        #{config := Cfg} -> lyn_config:service_key(Cfg);
        _ -> undefined
    end,
    case Key of
        undefined ->
            logger:error("Lyn: calling the service ~s needs LYN_SERVICE_SECRET (32 characters or more)", [Service]),
            {error, 502, <<"Service call failed">>, #{}};
        _ ->
            Url = <<(string:trim(to_bin(BaseUrl), trailing, "/"))/binary, ?PATH/binary>>,
            Body = lyn_json:encode(#{<<"fn">> => to_bin(Fqn), <<"args">> => Args}),
            Hdrs = (sign(Service, ?PATH, User, Body, Key))#{<<"content-type">> => <<"application/json">>},
            answer(Service, lyn_outbound:request(post, Url, Hdrs, Body, #{allow_private => true}))
    end.

answer(Service, {ok, #{status := S, body := RBody}}) ->
    case lyn_json:decode_safe(RBody) of
        {ok, #{<<"ok">> := true, <<"result">> := Res}} when S < 300 -> {ok, Res};
        {ok, #{<<"error">> := Err} = J} when S >= 400, is_binary(Err) -> {error, S, Err, maps:get(<<"errors">>, J, #{})};
        _ ->
            logger:error("Lyn: the service ~s answered with status ~p and no Lyn result", [Service, S]),
            {error, 502, <<"Service call failed">>, #{}}
    end;
answer(Service, {error, Reason}) ->
    logger:error("Lyn: calling the service ~s failed: ~ts", [Service, lyn_mask:reason(Reason)]),
    {error, 502, <<"Service call failed">>, #{}}.

%% Starts an HTTP listener for each configured service that runs on this computer. One whose `url` is another
%% computer's isn't started: its calls go on going there.
start_all(#lyn_config{services = Svcs} = Cfg) ->
    Project = lyn_project:load(Cfg),
    Start = fun(SvcName, Port, Acc) ->
        SvcCfg = Cfg#lyn_config{port = Port, hot_reload = false, studio = false},
        {ok, Pid, ActualPort} = lyn_http_server:start_link(Project#{config => SvcCfg}),
        Url = <<"http://", (Cfg#lyn_config.host)/binary, ":", (integer_to_binary(ActualPort))/binary>>,
        register(SvcName, Url),
        Acc#{SvcName => #{pid => Pid, port => ActualPort, url => Url}}
    end,
    Started = maps:fold(
        fun(SvcName, Spec, Acc) when is_binary(Spec); is_map_key(<<"url">>, Spec) ->
            Url = case Spec of #{<<"url">> := U} -> U; _ -> Spec end,
            case port_here(Url) of
                {ok, UrlPort} -> Start(SvcName, case Spec of #{<<"port">> := P} -> P; _ -> UrlPort end, Acc);
                elsewhere -> Acc
            end;
           (SvcName, #{<<"port">> := P}, Acc) -> Start(SvcName, P, Acc);
           (SvcName, _, Acc) -> Start(SvcName, 0, Acc)
        end,
        #{},
        Svcs
    ),
    {ok, Started}.

%% The port of an address (0 when it names none: any free one), when it is one of this computer's
port_here(Url) ->
    case uri_string:parse(to_bin(Url)) of
        #{host := Host} = Parts when Host =/= <<>> ->
            Name = unicode:characters_to_list(string:trim(Host, both, "[]")),
            Of = [A || Family <- [inet, inet6], {ok, As} <- [inet:getaddrs(Name, Family)], A <- As],
            {ok, Ifs} = inet:getifaddrs(),
            Own = [A || {_, Opts} <- Ifs, {addr, A} <- Opts],
            Here = lists:any(fun({127, _, _, _}) -> true; ({0, 0, 0, 0}) -> true; (A) -> lists:member(A, Own) end, Of),
            case Here of
                true -> {ok, maps:get(port, Parts, 0)};
                false -> elsewhere
            end;
        _ -> elsewhere
    end.

hex(Bin) -> <<<<(hc(X bsr 4)), (hc(X band 15))>> || <<X>> <= Bin>>.
hc(N) when N < 10 -> $0 + N;
hc(N) -> $a + (N - 10).

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
