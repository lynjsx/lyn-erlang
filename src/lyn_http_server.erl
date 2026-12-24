-module(lyn_http_server).

%% Concurrent OTP `gen_tcp` HTTP/1.1 server: one Erlang process per connection, one request per connection.
%%
%% Limits (lyn.json, under "limits"):
%%   maxBodyBytes         16 MB   a request body, also when it comes in chunks; `/_lyn/rpc` takes 1 MB (maxRpcBytes)
%%   maxConnections       4096    open connections in all; more get 503
%%   maxConnectionsPerIp  256     from one address (not for this computer and trusted proxies)
%%   headerTimeout        10 s    for all headers together, however they dribble in
%%   bodyTimeout          60 s    for the whole body
%% Anything unclear about where a request ends (two lengths, a length and chunks, a bad chunk size) is a 400.

-include("lyn.hrl").

-export([
    start/1,
    start_link/1,
    stop/1,
    sse_send/3
]).

-define(MAX_HEADER_BYTES, 65536).
-define(MAX_HEADERS, 100).

start(#{config := #lyn_config{port = Wanted}} = Project) ->
    Other = answers_already(Wanted),
    {ok, Pid, Port} = case start_link(Project) of
        {error, Why} -> error({cannot_start, Why});
        Started -> Started
    end,
    #{config := #lyn_config{host = Host, hot_reload = Hot, studio = Studio, admin = Admin} = Cfg} = Project,
    HotStr = case Hot of true -> "on"; false -> "off" end,
    io:format("[lyn-erlang] Listening on http://~s:~p (hot reload: ~s)~n", [Host, Port, HotStr]),
    [io:format("[lyn-erlang] ~s: http://~s:~p~s~n", [Name, Host, Port, Path])
        || {Name, Path, true} <- [{"Studio", "/_lyn/studio", Studio}, {"Admin", "/_lyn/admin", Admin andalso not lyn_config:is_prod(Cfg)}]],
    Other andalso io:format("[lyn-erlang] Another server answered at port ~p before this one started: it listens on other addresses of this "
                            "computer, and a browser may get either. Stop it, or start this one with --port=.~n", [Port]),
    Ref = monitor(process, Pid),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    end.

%% macOS lets a server listen on 127.0.0.1 although another one has the same port on all addresses, and the other way
%% round: only asking tells
answers_already(0) -> false;
answers_already(Port) ->
    case gen_tcp:connect({127, 0, 0, 1}, Port, [], 300) of
        {ok, Sock} -> gen_tcp:close(Sock), true;
        {error, _} -> false
    end.

start_link(#{config := Cfg} = Project) ->
    case lyn_config:check_production(Cfg) of
        ok -> listen(Project);
        {error, _} = Err -> Err
    end.

listen(#{config := #lyn_config{host = HostBin, port = Port}} = Project) ->
    Ip = parse_ip(HostBin),
    Opts = [
        binary,
        {ip, Ip},
        {packet, raw},
        {active, false},
        {reuseaddr, true},
        {send_timeout, 30000},
        {send_timeout_close, true},
        {backlog, 1024}
    ],
    case gen_tcp:listen(Port, Opts) of
        {ok, LSock} ->
            {ok, ActualPort} = inet:port(LSock),
            case Project of
                #{config := #lyn_config{studio = true} = Cfg} -> lyn_activity:start(Cfg);
                #{config := Cfg} -> lyn_activity:keep_in(Cfg)
            end,
            Pid = spawn_link(fun() -> accept_loop(LSock, Project, ActualPort, #{}) end),
            {ok, Pid, ActualPort};
        {error, Reason} ->
            {error, Reason}
    end.

stop(Pid) when is_pid(Pid) ->
    Pid ! stop,
    ok.

sse_send(Sock, EventName, DataBin) ->
    Frame = case EventName of
        undefined -> <<"data: ", (to_bin(DataBin))/binary, "\n\n">>;
        <<>> -> <<"data: ", (to_bin(DataBin))/binary, "\n\n">>;
        Ev -> <<"event: ", (to_bin(Ev))/binary, "\ndata: ", (to_bin(DataBin))/binary, "\n\n">>
    end,
    gen_tcp:send(Sock, Frame).

%% `Open` maps each connection's monitor to its address
accept_loop(LSock, Project, Port, Open0) ->
    case drain(Open0) of
        stop ->
            gen_tcp:close(LSock),
            ok;
        Open ->
            case gen_tcp:accept(LSock, 500) of
                {ok, Sock} ->
                    accept_loop(LSock, Project, Port, take(Sock, Project, Port, Open));
                {error, timeout} ->
                    accept_loop(LSock, Project, Port, Open);
                {error, closed} ->
                    ok;
                {error, _} ->
                    %% Out of file descriptors, usually: wait for some to come back
                    timer:sleep(50),
                    accept_loop(LSock, Project, Port, Open)
            end
    end.

drain(Open) ->
    receive
        stop -> stop;
        {'DOWN', Ref, process, _, _} -> drain(maps:remove(Ref, Open))
    after 0 -> Open
    end.

take(Sock, #{config := Cfg} = Project, Port, Open) ->
    Ip = peer_ip(Sock),
    Full = map_size(Open) >= limit(<<"maxConnections">>, 4096, Cfg) orelse
        (counts(Ip, Cfg) andalso
            length([I || I <- maps:values(Open), I =:= Ip]) >= limit(<<"maxConnectionsPerIp">>, 256, Cfg)),
    case Full of
        true ->
            _ = gen_tcp:send(Sock, <<"HTTP/1.1 503 Service Unavailable\r\ncontent-length: 0\r\nconnection: close\r\n\r\n">>),
            _ = gen_tcp:close(Sock),
            Open;
        false ->
            {Pid, Ref} = spawn_monitor(fun() ->
                receive go -> handle_conn(Sock, Ip, Project, Port) after 5000 -> ok end
            end),
            _ = gen_tcp:controlling_process(Sock, Pid),
            Pid ! go,
            Open#{Ref => Ip}
    end.

%% Behind a proxy on this computer every visitor has the same address
counts(<<"127.", _/binary>>, _) -> false;
counts(<<"::1">>, _) -> false;
counts(Ip, #lyn_config{trusted_proxies = Trusted}) -> not lists:member(Ip, Trusted).

limit(Key, Default, #lyn_config{extra = Extra}) ->
    case maps:get(<<"limits">>, Extra, #{}) of
        #{Key := N} when is_integer(N), N > 0 -> N;
        _ -> Default
    end.

peer_ip(Sock) ->
    case inet:peername(Sock) of
        {ok, {Addr, _}} -> list_to_binary(inet:ntoa(Addr));
        _ -> <<"0.0.0.0">>
    end.

handle_conn(Sock, RemoteIp, #{config := Cfg} = Project, Port) ->
    try
        case read_http_request(Sock, RemoteIp, Port, Cfg) of
            {ok, Req} ->
                case lyn_http_app:answer(Req#lyn_req{socket = Sock}, Project) of
                    #lyn_res{sse = SseFun} = Res when is_function(SseFun, 1) ->
                        _ = send_sse_headers(Sock, Res),
                        SseFun(Sock);
                    Res ->
                        send_response(Sock, Req#lyn_req.method, Res)
                end;
            {refuse, Status} ->
                _ = send_response(Sock, <<"GET">>, lyn_response:text(lyn_response:reason_phrase(Status), Status)),
                linger(Sock);
            {error, _} ->
                ok
        end
    catch
        Class:Reason:Stack ->
            logger:error("Lyn: the request failed outside the app: ~ts ~p", [lyn_mask:reason(Class, Reason), lyn_mask:stack(Stack)]),
            try send_response(Sock, <<"GET">>, lyn_response:text(<<"Internal Server Error">>, 500)) catch _:_ -> ok end
    after
        lyn_state:clear_req(),
        gen_tcp:close(Sock)
    end.

%% Closing while the client still sends resets the connection, and the answer is lost: read a little on first
linger(Sock) ->
    _ = gen_tcp:shutdown(Sock, write),
    linger(Sock, deadline(1000), 1024 * 1024).
linger(_, _, Left) when Left =< 0 -> ok;
linger(Sock, Until, Left) ->
    case gen_tcp:recv(Sock, 0, remaining(Until)) of
        {ok, D} -> linger(Sock, Until, Left - byte_size(D));
        _ -> ok
    end.

deadline(Ms) -> erlang:monotonic_time(millisecond) + Ms.
remaining(Until) -> max(0, Until - erlang:monotonic_time(millisecond)).

read_http_request(Sock, RemoteIp, Port, Cfg) ->
    case read_headers_buf(Sock, <<>>, deadline(limit(<<"headerTimeout">>, 10, Cfg) * 1000)) of
        {ok, HeaderBin, RestBuf} ->
            case parse_head(HeaderBin) of
                {ok, Method, Target, Headers} ->
                    Max = case Target of
                        <<"/_lyn/rpc", _/binary>> -> limit(<<"maxRpcBytes">>, 1024 * 1024, Cfg);
                        _ -> limit(<<"maxBodyBytes">>, 16 * 1024 * 1024, Cfg)
                    end,
                    _ = maps:get(<<"expect">>, Headers, <<>>) =/= <<>> andalso
                        gen_tcp:send(Sock, <<"HTTP/1.1 100 Continue\r\n\r\n">>),
                    Until = deadline(limit(<<"bodyTimeout">>, 60, Cfg) * 1000),
                    case read_body(body_kind(Headers), Sock, RestBuf, Max, Until) of
                        {ok, Body} ->
                            {ok, lyn_request:new(#{
                                method => Method,
                                path => Target,
                                headers => Headers,
                                body => Body,
                                remote_ip => RemoteIp,
                                port => Port
                            })};
                        Other -> Other
                    end;
                error -> {refuse, 400}
            end;
        Other ->
            Other
    end.

read_headers_buf(Sock, Buf, Until) ->
    case binary:split(Buf, <<"\r\n\r\n">>) of
        [Hdrs, _] when byte_size(Hdrs) > ?MAX_HEADER_BYTES -> {refuse, 431};
        [Hdrs, Rest] -> {ok, Hdrs, Rest};
        [_] when byte_size(Buf) > ?MAX_HEADER_BYTES -> {refuse, 431};
        [_] ->
            case recv(Sock, Until) of
                {ok, Data} -> read_headers_buf(Sock, <<Buf/binary, Data/binary>>, Until);
                {refuse, _} when Buf =:= <<>> -> {error, idle};
                Other -> Other
            end
    end.

recv(Sock, Until) ->
    case gen_tcp:recv(Sock, 0, remaining(Until)) of
        {error, timeout} -> {refuse, 408};
        R -> R
    end.

parse_head(HeaderBin) ->
    [ReqLine | Lines] = binary:split(HeaderBin, <<"\r\n">>, [global]),
    case re:run(ReqLine, <<"^([A-Za-z]{1,20}) (/[^\\s]*) HTTP/1\\.[01]\\z">>, [{capture, all_but_first, binary}]) of
        {match, [Method, Target]} when length(Lines) =< ?MAX_HEADERS ->
            case parse_header_lines(Lines, #{}) of
                {ok, Headers} -> {ok, Method, Target, Headers};
                error -> error
            end;
        _ -> error
    end.

parse_header_lines([], Acc) ->
    {ok, Acc};
parse_header_lines([Line | Rest], Acc) ->
    case re:run(Line, <<"^([A-Za-z0-9!#$%&'*+.^_`|~-]+):[ \\t]*([^\\x00-\\x08\\x0a-\\x1f\\x7f]*)\\z">>, [{capture, all_but_first, binary}]) of
        {match, [Name, Val0]} ->
            K = lyn_bytes:lowercase(Name),
            Val = lyn_bytes:trim(Val0, " \t"),
            case Acc of
                #{K := _} when K =:= <<"content-length">>; K =:= <<"transfer-encoding">>; K =:= <<"host">>;
                               K =:= <<"origin">>; K =:= <<"authorization">> ->
                    error;
                #{<<"cookie">> := Prev} when K =:= <<"cookie">> ->
                    parse_header_lines(Rest, Acc#{K => <<Prev/binary, "; ", Val/binary>>});
                #{K := Prev} ->
                    parse_header_lines(Rest, Acc#{K => <<Prev/binary, ", ", Val/binary>>});
                _ ->
                    parse_header_lines(Rest, Acc#{K => Val})
            end;
        nomatch -> error
    end.

body_kind(#{<<"transfer-encoding">> := _, <<"content-length">> := _}) -> bad;
body_kind(#{<<"transfer-encoding">> := TE}) ->
    case lyn_bytes:lowercase(TE) of <<"chunked">> -> chunked; _ -> bad end;
body_kind(#{<<"content-length">> := CL}) ->
    case re:run(CL, <<"^[0-9]{1,15}\\z">>) of nomatch -> bad; _ -> {bytes, binary_to_integer(CL)} end;
body_kind(_) -> {bytes, 0}.

read_body(bad, _, _, _, _) -> {refuse, 400};
read_body({bytes, N}, _, _, Max, _) when N > Max -> {refuse, 413};
read_body({bytes, N}, Sock, Buf, _, Until) ->
    case take_bytes(Sock, Buf, N, Until) of
        {ok, Body, _} -> {ok, Body};
        Other -> Other
    end;
read_body(chunked, Sock, Buf, Max, Until) ->
    read_chunks(Sock, Buf, [], Max, Until).

take_bytes(Sock, Buf, N, Until) -> take_bytes(Sock, [Buf], byte_size(Buf), N, Until).
take_bytes(Sock, Acc, Have, N, Until) when Have < N ->
    case recv(Sock, Until) of
        {ok, D} -> take_bytes(Sock, [D | Acc], Have + byte_size(D), N, Until);
        Other -> Other
    end;
take_bytes(_, Acc, _, N, _) ->
    <<Bytes:N/binary, Rest/binary>> = iolist_to_binary(lists:reverse(Acc)),
    {ok, Bytes, Rest}.

take_line(Sock, Buf, Until) ->
    case binary:split(Buf, <<"\r\n">>) of
        [Line, Rest] -> {ok, Line, Rest};
        [_] when byte_size(Buf) > 1024 -> {refuse, 400};
        [_] ->
            case recv(Sock, Until) of
                {ok, D} -> take_line(Sock, <<Buf/binary, D/binary>>, Until);
                Other -> Other
            end
    end.

read_chunks(Sock, Buf, Acc, Left, Until) ->
    case take_line(Sock, Buf, Until) of
        {ok, Line, Rest} ->
            case re:run(Line, <<"^([0-9A-Fa-f]{1,8})[ \\t]*(;.*)?\\z">>, [{capture, [1], binary}]) of
                nomatch -> {refuse, 400};
                {match, [Hex]} ->
                    case binary_to_integer(Hex, 16) of
                        0 -> read_trailers(Sock, Rest, Acc, 20, Until);
                        %% Refused by its stated size, before any of it is read
                        N when N > Left -> {refuse, 413};
                        N ->
                            case take_bytes(Sock, Rest, N + 2, Until) of
                                {ok, <<Chunk:N/binary, "\r\n">>, Rest1} ->
                                    read_chunks(Sock, Rest1, [Chunk | Acc], Left - N, Until);
                                {ok, _, _} -> {refuse, 400};
                                Other -> Other
                            end
                    end
            end;
        Other -> Other
    end.

read_trailers(_, _, _, 0, _) -> {refuse, 400};
read_trailers(Sock, Buf, Acc, Left, Until) ->
    case take_line(Sock, Buf, Until) of
        {ok, <<>>, _} -> {ok, iolist_to_binary(lists:reverse(Acc))};
        {ok, _, Rest} -> read_trailers(Sock, Rest, Acc, Left - 1, Until);
        Other -> Other
    end.

send_response(Sock, Method, #lyn_res{status = Status, headers = Hdrs0, cookies = Cookies, body = BodyIo}) ->
    Body = iolist_to_binary(BodyIo),
    Hdrs1 = Hdrs0#{<<"connection">> => <<"close">>},
    %% HEAD answers with the length that GET would have, if the app knows it
    Hdrs = case Method =:= <<"HEAD">> andalso maps:is_key(<<"content-length">>, Hdrs1) of
        true -> Hdrs1;
        false -> Hdrs1#{<<"content-length">> => integer_to_binary(byte_size(Body))}
    end,
    Phrase = lyn_response:reason_phrase(Status),
    StatusLine = <<"HTTP/1.1 ", (integer_to_binary(Status))/binary, " ", Phrase/binary, "\r\n">>,
    HdrLines = [<<K/binary, ": ", V/binary, "\r\n">> || {K, V} <- maps:to_list(Hdrs)],
    CookieLines = [<<"set-cookie: ", C/binary, "\r\n">> || C <- Cookies],
    Payload = case Method of
        <<"HEAD">> -> [StatusLine, HdrLines, CookieLines, <<"\r\n">>];
        _ -> [StatusLine, HdrLines, CookieLines, <<"\r\n">>, Body]
    end,
    gen_tcp:send(Sock, Payload).

send_sse_headers(Sock, #lyn_res{status = Status, headers = Hdrs, cookies = Cookies}) ->
    Phrase = lyn_response:reason_phrase(Status),
    StatusLine = <<"HTTP/1.1 ", (integer_to_binary(Status))/binary, " ", Phrase/binary, "\r\n">>,
    HdrLines = [<<K/binary, ": ", V/binary, "\r\n">> || {K, V} <- maps:to_list(Hdrs)],
    CookieLines = [<<"set-cookie: ", C/binary, "\r\n">> || C <- Cookies],
    gen_tcp:send(Sock, [StatusLine, HdrLines, CookieLines, <<"\r\n">>]).

parse_ip(HostBin) ->
    Str = binary_to_list(HostBin),
    case inet:parse_address(Str) of
        {ok, Ip} -> Ip;
        _ ->
            case inet:getaddr(Str, inet) of
                {ok, Ip} -> Ip;
                _ -> {127, 0, 0, 1}
            end
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).
