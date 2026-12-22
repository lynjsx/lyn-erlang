-module(lyn_cowboy).

%% Host Framework Integration Adapter for Cowboy (and Elli):
%% Mount any Lyn Erlang project inside an existing Cowboy router:
%%   {"/[...]", lyn_cowboy, #{project => Project}}
%% Or inside Elli via `lyn_cowboy:handle_elli/2`.

-include("lyn.hrl").

-define(MAX_BODY_BYTES, 16 * 1024 * 1024).

-export([
    init/2,
    handle_elli/2
]).

%% Cowboy handler callback (`cowboy_handler`)
init(CowboyReq0, #{project := #{config := Cfg}} = State) ->
    lyn_activity:keep_in(Cfg),
    case read_cowboy_body(CowboyReq0, <<>>) of
        {ok, Body, CowboyReq1} -> answer(Body, CowboyReq1, State);
        {too_large, CowboyReq1} -> {ok, cowboy_req:reply(413, #{}, <<"Payload Too Large">>, CowboyReq1), State}
    end.

answer(Body, CowboyReq0, #{project := Project} = State) ->
    Method = cowboy_req:method(CowboyReq0),
    Path = cowboy_req:path(CowboyReq0),
    Qs = cowboy_req:qs(CowboyReq0),
    RawPath = case Qs of <<>> -> Path; _ -> <<Path/binary, "?", Qs/binary>> end,
    Headers = cowboy_req:headers(CowboyReq0),
    {PeerIp, _} = cowboy_req:peer(CowboyReq0),
    Req = lyn_request:new(#{
        method => Method,
        path => RawPath,
        headers => Headers,
        body => Body,
        scheme => cowboy_req:scheme(CowboyReq0),
        remote_ip => list_to_binary(inet:ntoa(PeerIp))
    }),
    #lyn_res{status = Status, headers = Hdrs0, cookies = Cookies, body = RespBody} =
        without_stream(lyn_http_app:answer(Req, Project)),
    %% Cowboy writes a list of cookies as one header line each
    Hdrs1 = case Cookies of
        [] -> Hdrs0;
        _ -> Hdrs0#{<<"set-cookie">> => Cookies}
    end,
    CowboyReq2 = cowboy_req:reply(Status, Hdrs1, RespBody, CowboyReq0),
    {ok, CowboyReq2, State}.

%% An event stream needs the connection itself, which these servers keep. Pages ask for live updates without one.
without_stream(#lyn_res{sse = Fun}) when is_function(Fun) ->
    lyn_response:text(<<"No event stream here: ask for JSON">>, 406);
without_stream(Res) -> Res.

read_cowboy_body(Req0, Acc) when byte_size(Acc) > ?MAX_BODY_BYTES -> {too_large, Req0};
read_cowboy_body(Req0, Acc) ->
    case cowboy_req:read_body(Req0) of
        {ok, Chunk, Req1} -> {ok, <<Acc/binary, Chunk/binary>>, Req1};
        {more, Chunk, Req1} -> read_cowboy_body(Req1, <<Acc/binary, Chunk/binary>>)
    end.

%% Elli handler helper
handle_elli(ElliReq, #{config := Cfg} = Project) ->
    lyn_activity:keep_in(Cfg),
    Method = elli_request:method(ElliReq),
    RawPath = elli_request:raw_path(ElliReq),
    Headers = elli_request:headers(ElliReq),
    Body = elli_request:body(ElliReq),
    Req = lyn_request:new(#{
        method => Method,
        path => RawPath,
        headers => Headers,
        body => Body,
        scheme => elli_scheme(ElliReq),
        remote_ip => elli_peer(ElliReq, Headers)
    }),
    #lyn_res{status = Status, headers = Hdrs, cookies = Cookies, body = RespBody} =
        without_stream(lyn_http_app:answer(Req, Project)),
    OutHdrs = [{K, V} || {K, V} <- maps:to_list(Hdrs)] ++ [{<<"set-cookie">>, C} || C <- Cookies],
    {Status, OutHdrs, RespBody}.

%% The address that connected, from the connection itself. Elli's own `peer/1` believes X-Forwarded-For in some
%% versions, which anyone can send: it is asked only when the connection can't be, and not when a header names an
%% address in any spelling. An address it can't tell is 0.0.0.0, which keeps Studio shut and rate limits shared.
elli_peer(ElliReq, Headers) ->
    case socket_peer(ElliReq) of
        {ok, Ip} -> Ip;
        error ->
            Named = lists:any(fun({K, _}) -> lyn_devguard:names_address(K) end, Headers),
            case Named orelse elli_request:peer(ElliReq) of
                Ip when is_binary(Ip) -> Ip;
                _ -> <<"0.0.0.0">>
            end
    end.

socket(ElliReq) -> try proplists:get_value(socket, elli_request:to_proplist(ElliReq)) catch _:_ -> undefined end.

%% (a page's own calls and its session's cookie depend on it)
elli_scheme(ElliReq) -> case socket(ElliReq) of {ssl, _} -> <<"https">>; _ -> <<"http">> end.

socket_peer(ElliReq) ->
    try
        Peer = case socket(ElliReq) of
            {plain, S} -> inet:peername(S);
            {ssl, S} -> ssl:peername(S);
            S when is_port(S) -> inet:peername(S)
        end,
        {ok, {Address, _}} = Peer,
        {ok, list_to_binary(inet:ntoa(Address))}
    catch _:_ -> error
    end.
