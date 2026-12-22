-module(lyn_devguard).

%% Whether a visitor is the developer, at this computer: Lyn Studio, hot reloading and source maps are for nobody else.
%%
%% A connection from 127.0.0.1 isn't enough: a tunnel (ngrok, cloudflared) or a reverse proxy runs on this computer too,
%% and connects from there for visitors anywhere. Most say in a header whom they connect for, so every address in such a
%% header has to be this computer's as well. Headers only ever make a visitor less local, and trustedProxies has no say:
%% what counts is the address that connected.
%%
%% What passes on no address can't be told from a browser here: raw TCP (`ssh -R`, `ngrok tcp`, a port forwarded in a
%% router), and a proxy that isn't set to send X-Forwarded-For, such as nginx with only `proxy_pass`.

-include("lyn.hrl").

-export([local/1, developer/1, remote_header/1, reason/1, names_address/1, loopback/1, local_host/1, trim/1, lowercase/1]).

%% How the names of the headers end in which tunnels and proxies pass on the visitor's address (X-Forwarded-For,
%% X-Original-Forwarded-For...), in the order they are looked at. Forwarded and X-Forwarded-Host are read apart.
-define(ADDRESS_HEADERS, [<<"forwarded-for">>, <<"x-real-ip">>, <<"cf-connecting-ip">>, <<"true-client-ip">>,
                          <<"x-client-ip">>, <<"x-cluster-client-ip">>, <<"fly-client-ip">>]).

%% From this computer, under one of its names: another name may be a website's that points here (DNS rebinding).
%% Browsers and tunnels always send Host.
-spec developer(#lyn_req{}) -> boolean().
developer(Req) ->
    Host = host_header(Req),
    local(Req) andalso (Host =:= <<>> orelse local_host(Host)).

%% Without a known address nobody can say who it is
-spec local(#lyn_req{}) -> boolean().
local(#lyn_req{peer = Peer} = Req) ->
    is_binary(Peer) andalso loopback(Peer) andalso remote_header(Req) =:= undefined.

%% The first header that says the request was made for someone elsewhere, as "Name: value", or `undefined`
-spec remote_header(#lyn_req{}) -> binary() | undefined.
remote_header(#lyn_req{headers = Headers} = Req) ->
    Host = host_name(host_header(Req)),
    Sent = lists:sort([{rank(header_name(Raw)), Raw, header_name(Raw), V} || {Raw, V} <- maps:to_list(Headers)]),
    case [shown(Name, V) || {_, _, Name, V} <- Sent, is_remote(Name, V, Host)] of
        [First | _] -> First;
        [] -> undefined
    end.

is_remote(<<"forwarded">>, V, _) -> lists:any(fun remote_hop/1, forwarded_for(V));
%% A tunnel that asks for localhost here says in this one which name the visitor used
is_remote(<<"x-forwarded-host">>, V, Host) -> lists:any(fun(Name) -> other_host(Name, Host) end, list(V));
is_remote(Name, V, _) -> names_address(Name) andalso lists:any(fun remote_hop/1, list(V)).

%% Whether a header of this name tells the visitor's address
-spec names_address(binary() | string() | atom()) -> boolean().
names_address(Name0) ->
    Name = header_name(lyn:to_bin(Name0)),
    Name =:= <<"forwarded">> orelse rank(Name) =< length(?ADDRESS_HEADERS).

%% Its place among ADDRESS_HEADERS; the others come after them
rank(Name) -> 1 + length(lists:takewhile(fun(End) -> not ends_with(Name, End) end, ?ADDRESS_HEADERS)).

%% X_Forwarded_For and X.Forwarded.For are X-Forwarded-For to servers that fold names
header_name(Name) ->
    << <<(if C >= $a, C =< $z; C >= $0, C =< $9 -> C; true -> $- end)>> || <<C>> <= lowercase(Name) >>.

list(V) -> binary:split(V, <<",">>, [global]).

%% The for= values of a Forwarded header (RFC 7239), each up to the next separator, in quotes or not: what else stands
%% there makes the address unreadable. A quote the visitor left open can't hide what the proxy adds after it.
forwarded_for(V) ->
    case re:run(V, <<"(?:^|[;,])\\s*for\\s*=\\s*([^;,]*)">>, [caseless, global, {capture, [1], binary}]) of
        {match, Found} -> lists:append(Found);
        nomatch -> []
    end.

%% One address, maybe with a port and in quotes. Anything else ("unknown", "_hidden", two addresses) counts as remote;
%% an empty place in a list says nothing.
remote_hop(Raw) ->
    Hop = trim(re:replace(trim(Raw), <<"^\"([^\"]*)\"\\z">>, <<"\\1">>, [{return, binary}])),
    Hop =/= <<>> andalso not loopback(without_port(Hop, <<":\\d+">>)).

other_host(Raw, Host) ->
    Name = trim(binary:replace(Raw, <<"\"">>, <<>>, [global])),
    Name =/= <<>> andalso not local_host(Name) andalso (Host =:= <<>> orelse host_name(Name) =/= Host).

%% Whether an address is this computer's: 127.0.0.0/8 or ::1, also written ::ffff:127.0.0.1, or `localhost`. Only a
%% whole address is one, not 127.1 or 127.example.com.
-spec loopback(binary()) -> boolean().
loopback(Ip) ->
    case inet:parse_strict_address(binary_to_list(Ip)) of
        {ok, {127, _, _, _}} -> true;
        {ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true;
        {ok, {0, 0, 0, 0, 0, 16#FFFF, A, _}} -> A bsr 8 =:= 127;
        _ -> lowercase(Ip) =:= <<"localhost">>
    end.

%% Whether a Host header names this computer: localhost, *.localhost, 127.0.0.1 or [::1], with any port
-spec local_host(binary()) -> boolean().
local_host(Host) ->
    Name = host_name(Host),
    ends_with(Name, <<".localhost">>) orelse loopback(Name).

host_header(#lyn_req{headers = Headers}) -> trim(maps:get(<<"host">>, Headers, <<>>)).

host_name(Host) -> without_port(lowercase(Host), <<":\\d*">>).

%% "[::1]:8080" is "::1"; a bare IPv6 address, and what is no address or name, stays whole
without_port(Text, Port) ->
    case re:run(Text, <<"^(?|\\[([^\\[\\]]+)\\]|([^:\\[\\]]+))(?:", Port/binary, ")?\\z">>, [{capture, [1], binary}]) of
        {match, [Name]} -> Name;
        nomatch -> Text
    end.

%% For a refusal: which header told, when one did. Otherwise nothing.
-spec reason(#lyn_req{}) -> binary().
reason(Req) ->
    case remote_header(Req) of
        undefined -> <<>>;
        Header ->
            <<". This request is from another computer, or came through a tunnel or proxy (", Header/binary,
              "): open it at localhost, on the port that `lyne dev` shows">>
    end.

%% At most 100 characters of the value, and only printable ASCII
shown(Name, V) ->
    Words = [[string:uppercase(<<C>>), Rest] || <<C, Rest/binary>> <- binary:split(Name, <<"-">>, [global])],
    Part = binary:part(V, 0, min(100, byte_size(V))),
    iolist_to_binary([lists:join($-, Words), ": ", [if C >= 32, C < 127 -> C; true -> $? end || <<C>> <= Part]]).

ends_with(Bin, End) ->
    byte_size(Bin) >= byte_size(End) andalso binary:part(Bin, byte_size(Bin), -byte_size(End)) =:= End.

%% Of a header, whose bytes may not be UTF-8: string:trim/1 and string:lowercase/1 stop with an error on those
-spec trim(binary()) -> binary().
trim(V) -> re:replace(V, <<"^[ \\t]+|[ \\t]+\\z">>, <<>>, [global, {return, binary}]).

-spec lowercase(binary()) -> binary().
lowercase(V) -> << <<(if C >= $A, C =< $Z -> C + 32; true -> C end)>> || <<C>> <= V >>.
