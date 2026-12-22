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
         loopback/1, is_ip/1, local/1, remote_header/1, reason/1, local_host/1, asks_for_this_computer/1,
         header_name/1, names_address/1]).

%% Headers in which proxies and tunnels name the visitor's address, the ones they are likeliest to write first. lyn-php
%% (src/Http/LocalVisitor.php) and lyn-hmr read the same ones.
-define(ADDRESS_HEADERS, [<<"x-forwarded-for">>, <<"x-real-ip">>, <<"cf-connecting-ip">>, <<"true-client-ip">>,
                          <<"x-client-ip">>, <<"x-cluster-client-ip">>, <<"fly-client-ip">>]).

%% ---------------------------------------------------------------------------------------------
%% This computer

%% Whether a request comes from this computer, for what only the developer may use.
%%
%% A connection from 127.0.0.1 isn't enough: a tunnel (ngrok, cloudflared) or a reverse proxy runs on this computer too,
%% and connects from 127.0.0.1 for a visitor anywhere. Most say whom they connect for in a header, so every address in
%% such a header has to be this computer's as well, and X-Forwarded-Host, when sent, a name of this computer or the
%% Host itself. Headers can only make a visitor less local: one who connects from elsewhere and sends
%% `X-Forwarded-For: 127.0.0.1` stays remote. The address that connected is the peer, never one that trustedProxies
%% took from a header.
%%
%% What passes on no address can't be told from a browser here: raw TCP (`ssh -R`, `ngrok tcp`, a router's port
%% forward), and a proxy that isn't set to send X-Forwarded-For, such as nginx with only `proxy_pass`.
-spec local(#lyn_req{}) -> boolean().
local(#lyn_req{} = Req) ->
    loopback(peer(Req)) andalso remote_header(Req) =:= undefined.

peer(#lyn_req{peer = undefined, remote_ip = Ip}) -> Ip;
peer(#lyn_req{peer = Peer}) -> Peer.

%% The first header that says the request was made for someone elsewhere, as "Name: value", or `undefined`. Every
%% spelling of a name counts (X_Forwarded_For, X.Forwarded.For: other servers fold them into X-Forwarded-For), and
%% every header sent under it. In a fixed order, the plain spelling first.
-spec remote_header(#lyn_req{}) -> binary() | undefined.
remote_header(#lyn_req{headers = Headers} = Req) ->
    Host = host_name(host_header(Req)),
    Named = lists:sort([{rank(N), Raw =/= N, Raw, N, V} || {Raw0, V} <- maps:to_list(Headers), is_binary(V),
                        Raw <- [to_bin(Raw0)], N <- [header_name(Raw)]]),
    first_remote(Named, Host).

first_remote([], _Host) -> undefined;
first_remote([{_, _, Raw, N, V0} | Rest], Host) ->
    V = lyn_bytes:trim(V0, " \t"),
    %% (no header has a name with a space: a server that made one of a folded line and the header after it)
    Remote = V =/= <<>> andalso (has_space(Raw) orelse check(N, V, Host)),
    case Remote of
        true -> <<(shown_name(N))/binary, ": ", (shown_value(V))/binary>>;
        false -> first_remote(Rest, Host)
    end.

check(<<"forwarded">>, V, _Host) -> has_remote(forwarded_for(V));
%% A tunnel that asks for localhost here tells in this one the name the visitor used
check(<<"x-forwarded-host">>, V, Host) -> has_other_host(binary:split(V, <<",">>, [global]), Host);
check(N, V, _Host) -> names_address(N) andalso has_remote(binary:split(V, <<",">>, [global])).

%% Whether a header of this name names the visitor's address: one of ADDRESS_HEADERS, also glued to what a server
%% read before it (a line without a colon, then X-Forwarded-For), or Forwarded
-spec names_address(binary() | string()) -> boolean().
names_address(Name) ->
    N = header_name(to_bin(Name)),
    N =:= <<"forwarded">> orelse lists:any(fun(H) -> suffix_or_same(N, H) end, ?ADDRESS_HEADERS).

suffix_or_same(N, H) -> N =:= H orelse suffix(N, H).

rank(N) ->
    case lists:search(fun({H, _}) -> suffix_or_same(N, H) end, lists:zip(?ADDRESS_HEADERS, lists:seq(1, length(?ADDRESS_HEADERS)))) of
        {value, {_, I}} -> I;
        false ->
            case N of
                <<"forwarded">> -> 8;
                <<"x-forwarded-host">> -> 9;
                _ -> 10
            end
    end.

%% A header's name as servers that fold names see it: lowercase, and every character but a letter or a digit is `-`
-spec header_name(binary()) -> binary().
header_name(Name) ->
    << <<(if C >= $A, C =< $Z -> C + 32; C >= $a, C =< $z; C >= $0, C =< $9 -> C; true -> $- end)>> || <<C>> <= Name >>.

has_space(Raw) -> re:run(Raw, <<"\\s">>) =/= nomatch.

%% Addresses, maybe with a port; anything else ("unknown", "_hidden", more than an address) counts as remote
has_remote(Hops) ->
    lists:any(fun(Hop0) ->
        Hop = lyn_bytes:trim(Hop0, " \t\""),
        Address = case re:run(Hop, <<"^(?|\\[([^\\[\\]]+)\\]|([^:\\[\\]]+))(?::\\d+)?\\z">>, [{capture, all_but_first, binary}]) of
            {match, [A]} -> A;
            %% (a bare IPv6 address, or no address)
            nomatch -> Hop
        end,
        Hop =/= <<>> andalso not loopback(Address)
    end, Hops).

has_other_host(Names, Host) ->
    lists:any(fun(Name0) ->
        Name = lyn_bytes:trim(Name0, " \t\""),
        Name =/= <<>> andalso not local_host(Name) andalso host_name(Name) =/= Host
    end, Names).

%% The for= values of a Forwarded header (RFC 7239). A quote the visitor left open takes in what comes after it, the
%% proxy's own element too, and then isn't an address.
forwarded_for(V) ->
    case re:run(V, <<"(?:^|[;,])\\s*for\\s*=\\s*(\"[^\"]*\"|[^;,\\s]*)">>, [caseless, global, {capture, [1], binary}]) of
        {match, Found} -> [F || [F] <- Found];
        nomatch -> []
    end.

%% For a refusal: which header told, when one did. Otherwise nothing.
-spec reason(#lyn_req{}) -> binary().
reason(Req) ->
    case remote_header(Req) of
        undefined -> <<>>;
        Header ->
            Why = case suffix(Header, <<": unknown">>) of
                true -> <<"which gave another host name or hid the address">>;
                false -> Header
            end,
            <<". This request is from another computer, or came through a proxy or tunnel (", Why/binary,
              "): open it at localhost, on the port `lyne dev` shows">>
    end.

shown_name(N) ->
    iolist_to_binary(lists:join(<<"-">>, [capitalize(P) || P <- binary:split(N, <<"-">>, [global])])).

capitalize(<<C, Rest/binary>>) when C >= $a, C =< $z -> <<(C - 32), Rest/binary>>;
capitalize(P) -> P.

%% At most 100 characters of it, and only printable ASCII: it goes into a JSON message
shown_value(V) ->
    Part = binary:part(V, 0, min(100, byte_size(V))),
    << <<(if C >= 32, C < 127 -> C; true -> $? end)>> || <<C>> <= Part >>.

%% Whether a Host header names this computer: localhost, *.localhost, 127.0.0.1 or [::1], with any port
-spec local_host(binary()) -> boolean().
local_host(Host) ->
    case host_name(Host) of
        undefined -> false;
        Name -> Name =:= <<"localhost">> orelse suffix(Name, <<".localhost">>) orelse loopback(Name)
    end.

%% Every browser and tunnel sends Host; a request without one is a program's on this computer. A name the developer
%% allowed (LYN_ADMIN_HOSTS) doesn't count: it may be a tunnel's.
-spec asks_for_this_computer(#lyn_req{}) -> boolean().
asks_for_this_computer(Req) ->
    case lyn_bytes:trim(host_header(Req), " \t") of
        <<>> -> true;
        Host -> local_host(Host)
    end.

%% ---------------------------------------------------------------------------------------------
%% Host and Origin

%% The name in a Host header, lowercased, without its port or IPv6 brackets: "[::1]:8080" is "::1"
-spec host_name(binary()) -> binary() | undefined.
host_name(Raw) ->
    Host = lyn_bytes:lowercase(lyn_bytes:trim(Raw, " \t")),
    case Host of
        <<>> -> undefined;
        <<"[", Rest/binary>> ->
            case binary:split(Rest, <<"]">>) of
                [<<>>, _] -> undefined;
                [Name, _] -> Name;
                [_] -> undefined
            end;
        _ ->
            case length(binary:matches(Host, <<":">>)) of
                0 -> Host;
                1 -> case hd(binary:split(Host, <<":">>)) of <<>> -> undefined; N -> N end;
                _ -> Host %% a bare IPv6 address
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
            case lyn_bytes:trim(Raw, " \t") of
                %% Every browser sends Host, so a request without one isn't a rebinding page
                <<>> -> ok;
                _ ->
                    Name = host_name(Raw),
                    Local = Name =/= undefined andalso
                        (Name =:= <<"localhost">> orelse suffix(Name, <<".localhost">>) orelse is_ip(Name)),
                    case (Name =/= undefined andalso lists:member(Name, Allowed)) orelse (Open andalso Local) of
                        true -> ok;
                        false -> {refused, case Name of undefined -> lyn_bytes:trim(Raw); _ -> Name end}
                    end
            end
    end.

%% A browser says another site sent this, or Sec-Fetch-Site (or one of several) has a value that no browser sends
cross_site(Req) ->
    not lists:all(fun(S) -> lists:member(lyn_bytes:trim(S, " \t"), [<<>>, <<"same-origin">>, <<"same-site">>, <<"none">>]) end,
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

suffix(Bin, Suffix) ->
    S = byte_size(Suffix),
    byte_size(Bin) > S andalso binary:part(Bin, byte_size(Bin) - S, S) =:= Suffix.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).
