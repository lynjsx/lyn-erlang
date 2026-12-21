-module(lyn_devguard).

%% The checks that Studio (`/_lyn/studio`) and the Admin Console (`/_lyn/admin`) make before anything else, the same
%% as in every Lyn port (docs/studio-api.md):
%%   - Host: DNS rebinding re-points a site's own name at 127.0.0.1, so its pages reach the tools from a loopback
%%     address and count as same-origin. Only the Host header gives it away, so the tools answer only to names that
%%     can't be re-pointed (localhost, *.localhost, IP addresses) and to names the developer allowed.
%%   - Origin: an Origin other than `null` must be this host.

-include("lyn.hrl").

-export([host_name/1, host_header/1, allowed_hosts/2, host_problem/3, origin_problem/1, cross_site/1,
         loopback/1, proxied/1, is_ip/1]).

%% The name in a Host header, lowercased, without its port or IPv6 brackets: "[::1]:8080" is "::1"
-spec host_name(binary()) -> binary() | undefined.
host_name(Raw) ->
    Host = string:lowercase(string:trim(Raw)),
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
            case string:trim(Raw) of
                %% Every browser sends Host, so a request without one isn't a rebinding page
                <<>> -> ok;
                _ ->
                    Name = host_name(Raw),
                    Local = Name =/= undefined andalso
                        (Name =:= <<"localhost">> orelse suffix(Name, <<".localhost">>) orelse is_ip(Name)),
                    case (Name =/= undefined andalso lists:member(Name, Allowed)) orelse (Open andalso Local) of
                        true -> ok;
                        false -> {refused, case Name of undefined -> string:trim(Raw); _ -> Name end}
                    end
            end
    end.

%% A browser says another site sent this
cross_site(Req) ->
    string:lowercase(string:trim(lyn_request:header(Req, <<"sec-fetch-site">>, <<>>))) =:= <<"cross-site">>.

%% An Origin (other than `null`) whose host:port isn't the Host's (80 or 443 by the Origin's scheme when Host has none)
-spec origin_problem(#lyn_req{}) -> boolean().
origin_problem(Req) ->
    case lyn_request:header(Req, <<"origin">>, <<>>) of
        <<>> -> false;
        <<"null">> -> false;
        Origin ->
            Host = string:lowercase(host_header(Req)),
            case origin_host(Origin) of
                undefined -> true;
                _ when Host =:= <<>> -> true;
                OHost -> OHost =/= normalize_host(Host, Origin)
            end
    end.

origin_host(Origin) ->
    case uri_string:parse(Origin) of
        #{host := H} = U when H =/= <<>> ->
            Scheme = string:lowercase(maps:get(scheme, U, <<"http">>)),
            Port = maps:get(port, U, case Scheme of <<"https">> -> 443; _ -> 80 end),
            Host = string:lowercase(H),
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
            Scheme = case uri_string:parse(Origin) of #{scheme := S} -> string:lowercase(S); _ -> <<"http">> end,
            <<Host/binary, ":", (case Scheme of <<"https">> -> <<"443">>; _ -> <<"80">> end)/binary>>
    end.

%% 127.0.0.0/8, ::1 and ::ffff:127.x
loopback(Ip0) ->
    Ip = string:trim(to_bin(Ip0), both, "[]"),
    case inet:parse_address(binary_to_list(Ip)) of
        {ok, {127, _, _, _}} -> true;
        {ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true;
        {ok, {0, 0, 0, 0, 0, 16#FFFF, A, _}} -> A bsr 8 =:= 127;
        _ -> Ip =:= <<"localhost">>
    end.

%% A proxy passed it on: the peer address is the proxy's, not the visitor's
proxied(#lyn_req{headers = H}) ->
    lists:any(fun(K) -> maps:is_key(K, H) end,
              [<<"x-forwarded-for">>, <<"x-forwarded-host">>, <<"forwarded">>, <<"x-real-ip">>]).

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
