-module(lyn_request).

-include("lyn.hrl").

-export([
    new/1,
    parse_raw/3,
    header/2, header/3,
    cookie/2, cookie/3,
    upload/2,
    parse_query/1,
    parse_cookies/1,
    parse_multipart/2,
    is_json/1,
    wants_json/1,
    apply_proxies/2
]).

-define(MAX_PARTS, 1000).
-define(MAX_JSON_DEPTH, 64).

new(Map) when is_map(Map) ->
    Method = string:uppercase(to_bin(maps:get(method, Map, <<"GET">>))),
    RawPath = to_bin(maps:get(path, Map, <<"/">>)),
    {Path, QS0} = split_path_query(RawPath),
    QS = case maps:get(query_string, Map, <<>>) of <<>> -> QS0; Q -> to_bin(Q) end,
    Headers = normalize_headers(maps:get(headers, Map, #{})),
    CookieHdr = maps:get(<<"cookie">>, Headers, <<>>),
    Cookies = maps:merge(parse_cookies(CookieHdr), maps:get(cookies, Map, #{})),
    Body = to_bin(maps:get(body, Map, <<>>)),
    {Json, Form, Files} = parse_body(Headers, Body),
    Query = maps:merge(parse_query(QS), maps:get(query, Map, #{})),
    Peer = to_bin(maps:get(remote_ip, Map, <<"127.0.0.1">>)),
    #lyn_req{
        method = Method,
        path = Path,
        raw_path = RawPath,
        query_string = QS,
        query = Query,
        params = maps:get(params, Map, #{}),
        headers = Headers,
        cookies = Cookies,
        body = Body,
        json = maps:get(json, Map, Json),
        form = maps:merge(Form, maps:get(form, Map, #{})),
        files = maps:merge(Files, maps:get(files, Map, #{})),
        remote_ip = Peer,
        peer = Peer,
        scheme = to_bin(maps:get(scheme, Map, <<"http">>)),
        host = to_bin(maps:get(host, Map, maps:get(<<"host">>, Headers, <<"127.0.0.1">>))),
        port = maps:get(port, Map, 8080),
        start_us = erlang:monotonic_time(microsecond)
    }.

parse_raw(Method, RawTarget, Opts) ->
    new(Opts#{method => Method, path => RawTarget}).

header(#lyn_req{headers = H}, Key) ->
    header(#lyn_req{headers = H}, Key, undefined).

header(#lyn_req{headers = H}, Key, Default) ->
    maps:get(string:lowercase(to_bin(Key)), H, Default).

%% The file that a form field of this name sent, or `undefined`
upload(#lyn_req{files = Files}, Field) ->
    case maps:get(Field, Files, undefined) of
        #lyn_upload{size = 0, filename = <<>>} -> undefined;
        [First | _] -> First;
        Upload -> Upload
    end.

cookie(#lyn_req{cookies = C}, Key) ->
    cookie(#lyn_req{cookies = C}, Key, undefined).

cookie(#lyn_req{cookies = C}, Key, Default) ->
    maps:get(to_bin(Key), C, Default).

is_json(#lyn_req{} = Req) ->
    CT = string:lowercase(to_bin(header(Req, <<"content-type">>, <<>>))),
    binary:match(CT, <<"application/json">>) =/= nomatch orelse binary:match(CT, <<"+json">>) =/= nomatch.

wants_json(#lyn_req{} = Req) ->
    Accept = string:lowercase(to_bin(header(Req, <<"accept">>, <<>>))),
    is_json(Req) orelse binary:match(Accept, <<"application/json">>) =/= nomatch.

%% `X-Forwarded-For` and `X-Forwarded-Proto` count only when the connection comes from a proxy that `trustedProxies`
%% names (an address or a range such as 10.0.0.0/8). The client is then the last address that isn't such a proxy.
apply_proxies(#lyn_req{remote_ip = Peer} = Req, #lyn_config{trusted_proxies = Trusted}) ->
    case Trusted =/= [] andalso trusted(Peer, Trusted) of
        false -> Req;
        true ->
            Hops = lists:reverse([string:trim(P) || P <- binary:split(header(Req, <<"x-forwarded-for">>, <<>>), <<",">>, [global, trim_all])]),
            Scheme = case string:lowercase(string:trim(lists:last([<<>> | binary:split(header(Req, <<"x-forwarded-proto">>, <<>>), <<",">>, [global])]))) of
                S when S =:= <<"https">>; S =:= <<"http">> -> S;
                _ -> Req#lyn_req.scheme
            end,
            Req#lyn_req{remote_ip = client_ip(Hops, Peer, Trusted), scheme = Scheme}
    end.

client_ip([], Last, _Trusted) -> Last;
client_ip([Hop | Rest], Last, Trusted) ->
    case parse_ip(Hop) of
        {ok, Ip} ->
            case trusted(Hop, Trusted) of
                true -> client_ip(Rest, Hop, Trusted);
                false -> list_to_binary(inet:ntoa(Ip))
            end;
        _ -> Last
    end.

trusted(IpBin, Trusted) ->
    case parse_ip(IpBin) of
        {ok, Ip} -> lists:any(fun(T) -> in_range(Ip, T) end, Trusted);
        _ -> false
    end.

in_range(Ip, Range) ->
    {NetBin, Bits} = case binary:split(Range, <<"/">>) of
        [N, B] -> {N, try binary_to_integer(B) catch _:_ -> -1 end};
        [N] -> {N, full}
    end,
    case parse_ip(NetBin) of
        {ok, Net} when tuple_size(Net) =:= tuple_size(Ip) ->
            A = ip_bits(Ip), C = ip_bits(Net),
            Len = case Bits of full -> bit_size(A); _ -> Bits end,
            Len >= 0 andalso Len =< bit_size(A) andalso begin
                <<X:Len/bits, _/bits>> = A,
                <<Y:Len/bits, _/bits>> = C,
                X =:= Y
            end;
        _ -> false
    end.

ip_bits(T) when tuple_size(T) =:= 4 -> << <<B:8>> || B <- tuple_to_list(T) >>;
ip_bits(T) -> << <<B:16>> || B <- tuple_to_list(T) >>.

parse_ip(Bin) ->
    case inet:parse_strict_address(binary_to_list(string:trim(Bin, both, "[]"))) of
        %% An IPv4 address that arrived on an IPv6 socket
        {ok, {0, 0, 0, 0, 0, 16#FFFF, A, B}} -> {ok, {A bsr 8, A band 255, B bsr 8, B band 255}};
        R -> R
    end.

split_path_query(Raw) ->
    case binary:split(Raw, <<"?">>) of
        [P, Q] -> {decode_path(P), Q};
        [P] -> {decode_path(P), <<>>}
    end.

decode_path(P) ->
    case uri_string:percent_decode(P) of
        Bin when is_binary(Bin) -> Bin;
        _ -> P
    end.

parse_query(<<>>) -> #{};
parse_query(QS) ->
    Pairs = binary:split(QS, <<"&">>, [global, trim_all]),
    lists:foldl(
        fun(Pair, Acc) ->
            case binary:split(Pair, <<"=">>) of
                [K, V] -> Acc#{url_decode(K) => url_decode(V)};
                [K] -> Acc#{url_decode(K) => <<>>}
            end
        end,
        #{},
        Pairs
    ).

url_decode(Bin) ->
    PlusSpace = binary:replace(Bin, <<"+">>, <<" ">>, [global]),
    case uri_string:percent_decode(PlusSpace) of
        D when is_binary(D) -> D;
        _ -> PlusSpace
    end.

parse_cookies(<<>>) -> #{};
parse_cookies(Hdr) ->
    Parts = binary:split(Hdr, <<";">>, [global, trim_all]),
    lists:foldl(
        fun(Part, Acc) ->
            case binary:split(string:trim(Part), <<"=">>) of
                [K, V] -> Acc#{string:trim(K) => string:trim(V)};
                _ -> Acc
            end
        end,
        #{},
        Parts
    ).

parse_body(_Headers, <<>>) ->
    {undefined, #{}, #{}};
parse_body(Headers, Body) ->
    RawCT = maps:get(<<"content-type">>, Headers, <<>>),
    CT = string:lowercase(RawCT),
    case binary:match(CT, <<"application/json">>) =/= nomatch orelse binary:match(CT, <<"+json">>) =/= nomatch of
        true ->
            Json = case lyn_json:within_depth(Body, ?MAX_JSON_DEPTH) andalso lyn_json:decode_safe(Body) of
                {ok, Val} -> Val;
                _ -> undefined
            end,
            {Json, #{}, #{}};
        false ->
            case binary:match(CT, <<"application/x-www-form-urlencoded">>) =/= nomatch of
                true ->
                    {undefined, parse_query(Body), #{}};
                false ->
                    %% The boundary keeps its upper and lower case: it has to match the body
                    case re:run(RawCT, <<"multipart/form-data;.*boundary=\"?([^;\"]+)\"?">>, [caseless, {capture, [1], binary}]) of
                        {match, [Boundary]} ->
                            {Form, Files} = parse_multipart(Body, Boundary),
                            {undefined, Form, Files};
                        nomatch ->
                            {undefined, #{}, #{}}
                    end
            end
    end.

parse_multipart(Body, Boundary) ->
    Delim = <<"--", Boundary/binary>>,
    Parts = split_parts(Body, Delim, ?MAX_PARTS),
    lists:foldl(
        fun(Part0, {FormAcc, FileAcc}) ->
            Part = strip_leading_crlf(Part0),
            case Part of
                <<>> -> {FormAcc, FileAcc};
                <<"--", _/binary>> -> {FormAcc, FileAcc};
                _ ->
                    case binary:split(Part, <<"\r\n\r\n">>) of
                        [RawHdrs, RawData0] ->
                            RawData = strip_trailing_crlf(RawData0),
                            Hdrs = parse_part_headers(RawHdrs),
                            Disp = maps:get(<<"content-disposition">>, Hdrs, <<>>),
                            Field = extract_disp_param(Disp, <<"name">>),
                            FileName = extract_disp_param(Disp, <<"filename">>),
                            case {Field, FileName} of
                                {undefined, _} -> {FormAcc, FileAcc};
                                {F, undefined} -> {FormAcc#{F => RawData}, FileAcc};
                                {F, Fn} ->
                                    CT = maps:get(<<"content-type">>, Hdrs, <<"application/octet-stream">>),
                                    Upload = lyn_uploaded_file:new(F, Fn, CT, RawData),
                                    {FormAcc, FileAcc#{F => Upload}}
                            end;
                        _ ->
                            {FormAcc, FileAcc}
                    end
            end
        end,
        {#{}, #{}},
        Parts
    ).

%% What comes after the last allowed part is left unread
split_parts(_Body, _Delim, 0) -> [];
split_parts(Body, Delim, Left) ->
    case binary:split(Body, Delim) of
        [Part, Rest] -> [Part | split_parts(Rest, Delim, Left - 1)];
        [Last] -> [Last]
    end.

parse_part_headers(Raw) ->
    Lines = binary:split(Raw, <<"\r\n">>, [global, trim_all]),
    lists:foldl(
        fun(Line, Acc) ->
            case binary:split(Line, <<":">>) of
                [K, V] -> Acc#{string:lowercase(string:trim(K)) => string:trim(V)};
                _ -> Acc
            end
        end,
        #{},
        Lines
    ).

extract_disp_param(Disp, Name) ->
    case re:run(Disp, <<"(?:^|[;\\s])", Name/binary, "=\"([^\"]*)\"">>, [{capture, [1], binary}]) of
        {match, [Val]} -> Val;
        nomatch -> undefined
    end.

strip_leading_crlf(<<"\r\n", Rest/binary>>) -> Rest;
strip_leading_crlf(<<"\n", Rest/binary>>) -> Rest;
strip_leading_crlf(B) -> B.

strip_trailing_crlf(Bin) ->
    Sz = byte_size(Bin),
    if
        Sz >= 2 ->
            case binary:part(Bin, Sz - 2, 2) of
                <<"\r\n">> -> binary:part(Bin, 0, Sz - 2);
                _ -> Bin
            end;
        true -> Bin
    end.

%% Names in lowercase. A name sent more than once (a list, as Elli gives them, or names that differ in case only) keeps
%% every value, joined as HTTP joins them: a proxy's X-Forwarded-For must not be lost behind the visitor's.
normalize_headers(Map) when is_map(Map) ->
    normalize_headers(lists:sort(maps:to_list(Map)));
normalize_headers(List) when is_list(List) ->
    lists:foldl(
        fun({K0, V0}, Acc) ->
            K = lowercase(to_bin(K0)),
            V = to_bin(V0),
            case Acc of
                #{K := Prev} when K =:= <<"cookie">> -> Acc#{K => <<Prev/binary, "; ", V/binary>>};
                #{K := Prev} -> Acc#{K => <<Prev/binary, ", ", V/binary>>};
                _ -> Acc#{K => V}
            end
        end,
        #{},
        List
    ).

%% (a name that isn't UTF-8 has its ASCII letters lowercased)
lowercase(B) ->
    try string:lowercase(B) catch error:_ -> << <<(case C of _ when C >= $A, C =< $Z -> C + 32; _ -> C end)>> || <<C>> <= B >> end.

to_bin(undefined) -> <<>>;
to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(I) when is_integer(I) -> integer_to_binary(I).
