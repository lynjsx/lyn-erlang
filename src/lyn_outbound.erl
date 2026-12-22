-module(lyn_outbound).

%% Outbound HTTP/HTTPS for URLs that may come from outside (webhooks, avatars, feeds).
%%
%% The host name is looked up once, every address it has must be public, and the request goes to that very address:
%% a name that changes its answer in between (DNS rebinding) gains nothing. Refused: loopback, private, link-local
%% (cloud metadata), carrier-grade NAT, test, multicast and reserved ranges, IPv4 addresses dressed up as IPv6, and
%% names that don't resolve. Redirects aren't followed. HTTPS certificates are checked against the host name.
%%
%% Options: `timeout` (ms), `allow_private => true` for an address that your own configuration names,
%% `cacertfile` for a private certificate authority.

-export([
    get/1, get/2,
    post/2, post/3,
    request/4, request/5,
    validate_url/2,
    public_ip/1,
    tls_options/2
]).

get(Url) -> get(Url, #{}).
get(Url, Headers) -> request(get, Url, Headers, <<>>, #{}).

post(Url, Body) -> post(Url, Body, #{}).
post(Url, Body, Headers) -> request(post, Url, Headers, Body, #{}).

request(Method, Url, Headers, Body) ->
    request(Method, Url, Headers, Body, #{}).

request(Method, Url0, Headers, Body, Opts) ->
    case resolve(to_bin(Url0), maps:get(allow_private, Opts, false)) of
        {error, Reason} ->
            {error, {ssrf_blocked, Reason}};
        {ok, #{scheme := Scheme, host := Host} = Parts, Ip} ->
            {ok, _} = application:ensure_all_started([inets, ssl]),
            case [K || {K, V} <- maps:to_list(Headers), bad_header(to_bin(K)) orelse bad_header(to_bin(V))] of
                [_ | _] = Bad -> {error, {invalid_header, Bad}};
                [] ->
                    Url = binary_to_list(iolist_to_binary(uri_string:recompose(Parts#{host => list_to_binary(inet:ntoa(Ip))}))),
                    HostHdr = case Parts of
                        #{port := P} when is_integer(P) -> <<Host/binary, ":", (integer_to_binary(P))/binary>>;
                        _ -> Host
                    end,
                    Hdrs = [{"host", binary_to_list(HostHdr)} |
                            [{binary_to_list(to_bin(K)), binary_to_list(to_bin(V))} || {K, V} <- maps:to_list(Headers)]],
                    CT = binary_to_list(to_bin(maps:get(<<"content-type">>, Headers, <<"application/octet-stream">>))),
                    Req = case lists:member(Method, [get, head, delete]) of
                        true -> {Url, Hdrs};
                        false -> {Url, Hdrs, CT, to_bin(Body)}
                    end,
                    Timeout = maps:get(timeout, Opts, 15000),
                    Tls = case Scheme of
                        <<"https">> -> [{ssl, tls_options(binary_to_list(Host), Opts)}];
                        _ -> []
                    end,
                    case httpc:request(Method, Req, [{timeout, Timeout}, {connect_timeout, Timeout}, {autoredirect, false} | Tls], [{body_format, binary}]) of
                        {ok, {{_, Status, _}, RespHdrs, RespBody}} ->
                            HdrMap = maps:from_list([{string:lowercase(list_to_binary(K)), list_to_binary(V)} || {K, V} <- RespHdrs]),
                            {ok, #{status => Status, headers => HdrMap, body => RespBody}};
                        {error, Reason} ->
                            {error, Reason}
                    end
            end
    end.

bad_header(V) -> binary:match(V, [<<"\r">>, <<"\n">>, <<0>>]) =/= nomatch.

%% Certificate checks for a connection to `Host`, whatever address it goes to
tls_options(Host, Opts) ->
    Ca = case maps:get(cacertfile, Opts, undefined) of
        undefined -> {cacerts, public_key:cacerts_get()};
        File -> {cacertfile, binary_to_list(to_bin(File))}
    end,
    [{verify, verify_peer}, {depth, 10}, Ca, {server_name_indication, Host},
     {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}].

validate_url(Url, AllowPrivate) ->
    case resolve(to_bin(Url), AllowPrivate) of
        {ok, _, _} -> ok;
        Err -> Err
    end.

resolve(Url, AllowPrivate) ->
    case lyn_bytes:parse_uri(Url) of
        #{userinfo := _} -> {error, userinfo_in_url};
        #{scheme := Scheme0, host := Host0} = Parts when Host0 =/= <<>> ->
            Scheme = string:lowercase(Scheme0),
            Host = string:lowercase(Host0),
            case Scheme =:= <<"http">> orelse Scheme =:= <<"https">> of
                false -> {error, unsupported_scheme};
                true ->
                    case addresses(binary_to_list(Host)) of
                        [] -> {error, unresolvable_host};
                        Ips ->
                            case AllowPrivate =:= true orelse lists:all(fun public_ip/1, Ips) of
                                true -> {ok, maps:remove(fragment, Parts#{scheme => Scheme, host => Host}), pick(Ips)};
                                false -> {error, private_address}
                            end
                    end
            end;
        _ ->
            {error, invalid_url}
    end.

%% Every address of the name, IPv4 and IPv6
addresses(Host) ->
    case inet:parse_address(Host) of
        {ok, Ip} -> [Ip];
        _ -> lists:append([case inet:getaddrs(Host, F) of {ok, L} -> L; _ -> [] end || F <- [inet, inet6]])
    end.

pick(Ips) ->
    case [I || I <- Ips, tuple_size(I) =:= 4] of
        [V4 | _] -> V4;
        [] -> hd(Ips)
    end.

-spec public_ip(inet:ip_address()) -> boolean().
public_ip({A, B, C, _}) ->
    not (A =:= 0 orelse A =:= 10 orelse A =:= 127 orelse A >= 224
        orelse (A =:= 100 andalso B >= 64 andalso B =< 127)
        orelse (A =:= 169 andalso B =:= 254)
        orelse (A =:= 172 andalso B >= 16 andalso B =< 31)
        orelse (A =:= 192 andalso B =:= 168)
        orelse (A =:= 192 andalso B =:= 0 andalso (C =:= 0 orelse C =:= 2))
        orelse (A =:= 198 andalso (B =:= 18 orelse B =:= 19))
        orelse (A =:= 198 andalso B =:= 51 andalso C =:= 100)
        orelse (A =:= 203 andalso B =:= 0 andalso C =:= 113));
%% Global unicast only (2000::/3), without the documentation range and the ranges that carry an IPv4 address
public_ip({16#2002, _, _, _, _, _, _, _}) -> false;
public_ip({16#2001, B, _, _, _, _, _, _}) when B < 16#200; B =:= 16#DB8 -> false;
public_ip({A, _, _, _, _, _, _, _}) -> A >= 16#2000 andalso A =< 16#3FFF.

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
