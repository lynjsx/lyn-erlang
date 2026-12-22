-module(lyn_devguard).

%% The checks that Studio (`/_lyn/studio`) and the Admin Console (`/_lyn/admin`) make before anything else, the same
%% as in every Lyn port (docs/studio-api.md):
%%   - Host: DNS rebinding re-points a site's own name at 127.0.0.1, so its pages reach the tools from a loopback
%%     address and count as same-origin. Only the Host header gives it away, so the tools answer only to names that
%%     can't be re-pointed (localhost, *.localhost, IP addresses) and to names the developer allowed.
%%   - Origin: an Origin other than `null` must be this host.
%%   - This computer (local/1): for Studio without a guard, the Admin Console when nothing else decides who gets in, its
%%     quick sign-in, and hot reloading.

-include("lyn.hrl").

-export([host_name/1, host_header/1, allowed_hosts/2, host_problem/3, origin_problem/1, cross_site/1, fetch_site/1, own_page/1,
         loopback/1, is_ip/1, local/1, developer/1, remote_header/1, reason/1, local_host/1, asks_for_this_computer/1,
         header_name/1, names_address/1]).

%% How the names of the headers end in which tunnels and proxies pass on the visitor's address (X-Forwarded-For,
%% X-Original-Forwarded-For, CF-Connecting-IP...), in the order they are looked at. Forwarded and X-Forwarded-Host are
%% read apart. lyn-php (src/Http/LocalVisitor.php) and lyn-hmr read the same ones.
-define(ADDRESS_HEADERS, [<<"forwarded-for">>, <<"real-ip">>, <<"connecting-ip">>, <<"client-ip">>]).

%% ---------------------------------------------------------------------------------------------
%% This computer

%% From this computer, under one of its names: another name may be a website's that points here (DNS rebinding).
-spec developer(#lyn_req{}) -> boolean().
developer(Req) -> local(Req) andalso asks_for_this_computer(Req).

%% Whether a request comes from this computer, for what only the developer may use.
%%
%% A connection from 127.0.0.1 isn't enough: a tunnel (ngrok, cloudflared) or a reverse proxy runs on this computer too,
%% and connects from there for visitors anywhere. Most say in a header whom they connect for, so every address in such a
%% header has to be this computer's as well. Headers only ever make a visitor less local, and trustedProxies has no say:
%% what counts is the address that connected. Without a known one nobody can say who it is.
%%
%% What passes on no address can't be told from a browser here: raw TCP (`ssh -R`, `ngrok tcp`, a port forwarded in a
%% router), and a proxy that isn't set to send X-Forwarded-For, such as nginx with only `proxy_pass`.
-spec local(#lyn_req{}) -> boolean().
local(#lyn_req{peer = Peer} = Req) ->
    is_binary(Peer) andalso loopback(Peer) andalso remote_header(Req) =:= undefined.

%% The first header that says the request was made for someone elsewhere, as "Name: value", or `undefined`. Every
%% spelling of a name counts, and every header sent under it, in a fixed order, the plain spelling first.
-spec remote_header(#lyn_req{}) -> binary() | undefined.
remote_header(#lyn_req{headers = Headers} = Req) ->
    Host = host_name(host_header(Req)),
    Sent = lists:sort([{rank(header_name(Raw)), Raw, V} || {Raw, V} <- maps:to_list(Headers)]),
    case [shown(header_name(Raw), V) || {_, Raw, V} <- Sent, trim(V) =/= <<>>, is_remote(Raw, header_name(Raw), V, Host)] of
        [First | _] -> First;
        [] -> undefined
    end.

is_remote(Raw, Name, V, Host) ->
    %% (no header has a name with a space: a server that made one of a folded line and the header after it)
    re:run(Raw, <<"\\s">>) =/= nomatch orelse case Name of
        <<"forwarded">> -> forwarded_elsewhere(V, Host);
        %% A tunnel that asks for localhost here says in this one which name the visitor used
        <<"x-forwarded-host">> -> has_other_host(list(V), Host);
        _ -> names_address(Name) andalso has_remote(list(V))
    end.

%% Whether a header of this name tells the visitor's address
-spec names_address(binary() | string() | atom()) -> boolean().
names_address(Name0) ->
    Name = header_name(to_bin(Name0)),
    Name =:= <<"forwarded">> orelse rank(Name) =< length(?ADDRESS_HEADERS).

%% Its place among ADDRESS_HEADERS; the others come after them
rank(Name) -> 1 + length(lists:takewhile(fun(End) -> not ends_with(Name, End) end, ?ADDRESS_HEADERS)).

%% A header's name as servers that fold names see it: X_Forwarded_For and X.Forwarded.For are X-Forwarded-For to them
-spec header_name(binary()) -> binary().
header_name(Name) ->
    << <<(if C >= $A, C =< $Z -> C + 32; C >= $a, C =< $z; C >= $0, C =< $9 -> C; true -> $- end)>> || <<C>> <= Name >>.

list(V) -> binary:split(V, <<",">>, [global]).

%% A list of addresses, each maybe with a port and in quotes. Anything else ("unknown", "_hidden", two addresses) counts
%% as remote; an empty place says nothing.
has_remote(Hops) ->
    lists:any(fun(Raw) ->
        Hop = unquoted(Raw),
        Address = case re:run(Hop, <<"^(?|\\[([^\\[\\]]+)\\]|([^:\\[\\]]+))(?::\\d+)?\\z">>, [{capture, [1], binary}]) of
            {match, [A]} -> A;
            nomatch -> Hop %% (a bare IPv6 address, or no address)
        end,
        Hop =/= <<>> andalso not loopback(Address)
    end, Hops).

has_other_host(Names, Host) ->
    lists:any(fun(Raw) ->
        Name = unquoted(Raw),
        Name =/= <<>> andalso not local_host(Name) andalso (Host =:= undefined orelse host_name(Name) =/= Host)
    end, Names).

%% Forwarded (RFC 7239) has to read from end to end as name=value pairs. A visitor sends the first part of it and the
%% proxy adds the rest, so text after a value, a quote left open or a `for=` after a space could hide the proxy's part.
forwarded_elsewhere(V, Host) ->
    case forwarded_pairs(V, []) of
        error -> true;
        Pairs ->
            %% (`for=` and nothing: a proxy that hides the address)
            For = [case unquoted(A) of <<>> -> <<"unknown">>; _ -> A end || {<<"for">>, A} <- Pairs],
            has_remote(For) orelse has_other_host([H || {<<"host">>, H} <- Pairs], Host)
    end.

forwarded_pairs(<<>>, Pairs) -> Pairs;
forwarded_pairs(V, Pairs) ->
    Pair = <<"^[ \\t;,]*(?:([\\w!#$%&'*+.^`|~-]+)[ \\t]*=[ \\t]*(\"(?:[^\"\\\\]|\\\\.)*\"|[^\\s;,\"\\\\]+)[ \\t]*(?=[;,]|\\z)|\\z)">>,
    case re:run(V, Pair) of
        {match, [{0, _}]} -> Pairs;
        {match, [{0, Len}, N, A]} ->
            Name = lyn_bytes:lowercase(binary:part(V, N)),
            Given = re:replace(binary:part(V, A), <<"\\\\(.)">>, <<"\\1">>, [global, {return, binary}]),
            forwarded_pairs(binary:part(V, Len, byte_size(V) - Len), [{Name, Given} | Pairs]);
        nomatch -> error
    end.

%% Without the blanks around it and one pair of quotes. A quote that has no other stays: that is no address.
unquoted(Raw) ->
    Text = trim(Raw),
    case Text of
        <<$", Rest/binary>> when Rest =/= <<>> ->
            Inner = byte_size(Rest) - 1,
            case Rest of
                <<In:Inner/binary, $">> -> trim(In);
                _ -> Text
            end;
        _ -> Text
    end.

trim(V) -> lyn_bytes:trim(V, " \t").

%% For a refusal: which header told, when one did. Otherwise nothing.
-spec reason(#lyn_req{}) -> binary().
reason(Req) ->
    case remote_header(Req) of
        undefined -> <<>>;
        Header ->
            <<". This request is from another computer, or came through a tunnel or proxy (", Header/binary,
              "): open it at localhost, on the port that `lyne dev` shows">>
    end.

%% At most 100 characters of the value, and only printable ASCII: it goes into a message
shown(Name, V) ->
    Words = [[string:uppercase(<<C>>), Rest] || <<C, Rest/binary>> <- binary:split(Name, <<"-">>, [global])],
    Text = trim(V),
    Part = binary:part(Text, 0, min(100, byte_size(Text))),
    iolist_to_binary([lists:join($-, Words), ": ", [if C >= 32, C < 127 -> C; true -> $? end || <<C>> <= Part]]).

%% Whether a Host header names this computer: localhost, *.localhost, 127.0.0.1 or [::1], with any port
-spec local_host(binary()) -> boolean().
local_host(Host) ->
    case host_name(Host) of
        undefined -> false;
        Name -> Name =:= <<"localhost">> orelse ends_with(Name, <<".localhost">>) orelse loopback(Name)
    end.

%% Every browser and tunnel sends Host; a request without one is a program's on this computer. A name the developer
%% allowed (LYN_ADMIN_HOSTS) doesn't count: it may be a tunnel's.
-spec asks_for_this_computer(#lyn_req{}) -> boolean().
asks_for_this_computer(Req) ->
    case trim(host_header(Req)) of
        <<>> -> true;
        Host -> local_host(Host)
    end.

%% ---------------------------------------------------------------------------------------------
%% Host and Origin

%% The name in a Host header, lowercased, without its port or IPv6 brackets: "[::1]:8080" is "::1". `undefined` when it
%% is no name with maybe a port: what is left of `localhost:80@evil.example` or `[::1].evil.example` names nothing.
-spec host_name(binary()) -> binary() | undefined.
host_name(Raw) ->
    Host = lyn_bytes:lowercase(trim(Raw)),
    case re:run(Host, <<"^(?:\\[([^\\[\\]]*)\\](?::\\d*)?|(.*:.*:.*))\\z">>, [{capture, [1, 2], binary}]) of
        {match, [Bracketed, Bare]} ->
            Address = <<Bracketed/binary, Bare/binary>>,
            case inet:parse_ipv6strict_address(binary_to_list(Address)) of
                {ok, _} -> Address;
                _ -> undefined
            end;
        nomatch ->
            case re:run(Host, <<"^([\\w\\-\\x80-\\xff][\\w.\\-\\x80-\\xff]*)(?::\\d*)?\\z">>, [{capture, [1], binary}]) of
                {match, [Name]} -> Name;
                nomatch -> undefined
            end
    end.

%% The Host header as the browser sent it (`<<>>` without one)
host_header(#lyn_req{headers = H}) ->
    case maps:get(<<"host">>, H, <<>>) of
        V when is_binary(V) -> V;
        _ -> <<>>
    end.

%% The host names allowed besides localhost, *.localhost and IP addresses: `EnvVar` (comma-separated, from .env or
%% the process environment) and `Extra`
-spec allowed_hosts(string(), [binary() | string()]) -> [binary()].
allowed_hosts(EnvVar, Extra) ->
    FromEnv = case os:getenv(EnvVar) of
        false -> [];
        V -> binary:split(unicode:characters_to_binary(V), <<",">>, [global])
    end,
    Names = [host_name(to_bin(H)) || H <- Extra ++ FromEnv],
    lists:usort([N || N <- Names, N =/= undefined]).

%% `ok`, or the name refused. `Open`: whether localhost, *.localhost and IP addresses count (they don't for a tool
%% behind a guard or a password, which checks only the allowed names, and only when there are some).
-spec host_problem(#lyn_req{}, [binary()], boolean()) -> ok | {refused, binary()}.
host_problem(Req, Allowed, Open) ->
    Raw = host_header(Req),
    case {Open, Allowed} of
        {false, []} -> ok;
        _ ->
            %% (blanks only: a NUL is part of the name, and no name has one)
            case trim(Raw) of
                %% Every browser sends Host, so a request without one isn't a rebinding page
                <<>> -> ok;
                _ ->
                    Name = host_name(Raw),
                    Local = Name =/= undefined andalso
                        (Name =:= <<"localhost">> orelse ends_with(Name, <<".localhost">>) orelse is_ip(Name)),
                    case (Name =/= undefined andalso lists:member(Name, Allowed)) orelse (Open andalso Local) of
                        true -> ok;
                        false -> {refused, case Name of undefined -> lyn_bytes:trim(Raw); _ -> Name end}
                    end
            end
    end.

%% A browser says another site sent this, or Sec-Fetch-Site (or one of several) has a value that no browser sends
cross_site(Req) ->
    not lists:all(fun(S) -> lists:member(trim(S), [<<>>, <<"same-origin">>, <<"same-site">>, <<"none">>]) end,
                  binary:split(fetch_site(Req), <<",">>, [global])).

%% Sec-Fetch-Site in lowercase, `<<>>` without one
-spec fetch_site(#lyn_req{}) -> binary().
fetch_site(Req) ->
    lyn_bytes:lowercase(lyn_bytes:trim(lyn_request:header(Req, <<"sec-fetch-site">>, <<>>))).

%% For a call of the tools' own pages: nothing says that another site (or another port of this host) sent it
-spec own_page(#lyn_req{}) -> boolean().
own_page(#lyn_req{headers = Headers} = Req) ->
    not maps:is_key(<<"sec-fetch-site">>, Headers) orelse lists:member(fetch_site(Req), [<<"same-origin">>, <<"none">>]).

%% An Origin (other than `null`) whose host:port isn't the Host's (80 or 443 by the Origin's scheme when Host has none)
-spec origin_problem(#lyn_req{}) -> boolean().
origin_problem(Req) ->
    case lyn_request:header(Req, <<"origin">>, <<>>) of
        <<>> -> false;
        <<"null">> -> false;
        Origin ->
            Host = lyn_bytes:lowercase(host_header(Req)),
            case origin_host(Origin) of
                undefined -> true;
                _ when Host =:= <<>> -> true;
                OHost -> OHost =/= normalize_host(Host, Origin)
            end
    end.

origin_host(Origin) ->
    case lyn_bytes:parse_uri(Origin) of
        #{host := H} = U when H =/= <<>> ->
            Scheme = lyn_bytes:lowercase(maps:get(scheme, U, <<"http">>)),
            Port = maps:get(port, U, case Scheme of <<"https">> -> 443; _ -> 80 end),
            Host = lyn_bytes:lowercase(H),
            Shown = case binary:match(Host, <<":">>) of nomatch -> Host; _ -> <<"[", Host/binary, "]">> end,
            <<Shown/binary, ":", (integer_to_binary(Port))/binary>>;
        _ -> undefined
    end.

normalize_host(Host, Origin) ->
    HasPort = case Host of
        <<"[", _/binary>> -> re:run(Host, <<"\\]:\\d+$">>) =/= nomatch;
        _ -> re:run(Host, <<":\\d+$">>) =/= nomatch
    end,
    case HasPort of
        true -> Host;
        false ->
            Scheme = case lyn_bytes:parse_uri(Origin) of #{scheme := S} -> lyn_bytes:lowercase(S); _ -> <<"http">> end,
            <<Host/binary, ":", (case Scheme of <<"https">> -> <<"443">>; _ -> <<"80">> end)/binary>>
    end.

%% Whether an address is this computer's: 127.0.0.0/8 or ::1, also written ::ffff:127.0.0.1, or `localhost`. Only a
%% whole address counts: not 127.1, 2130706433 or [::1].
-spec loopback(binary() | string() | atom()) -> boolean().
loopback(Ip0) ->
    Ip = lyn_bytes:lowercase(lyn_bytes:trim(to_bin(Ip0), " \t")),
    case inet:parse_strict_address(binary_to_list(Ip)) of
        {ok, {127, _, _, _}} -> true;
        {ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true;
        {ok, {0, 0, 0, 0, 0, 16#FFFF, A, _}} -> A bsr 8 =:= 127;
        _ -> Ip =:= <<"localhost">>
    end.

is_ip(Name) ->
    case inet:parse_address(binary_to_list(Name)) of
        {ok, _} -> true;
        _ -> false
    end.

ends_with(Bin, End) ->
    byte_size(Bin) >= byte_size(End) andalso binary:part(Bin, byte_size(Bin), -byte_size(End)) =:= End.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).
