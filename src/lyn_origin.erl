-module(lyn_origin).

%% Where a request comes from: another website, this one, or this computer.
%%
%% Browsers say it themselves, with `Sec-Fetch-Site` and `Origin`; a page can't change either header. Requests that
%% change something need that word (or the session's CSRF token) as soon as they carry a session cookie, because the
%% cookie travels along whoever sends the form.

-include("lyn.hrl").

-export([cross_site/1, may_change/2, dev_access/1, refuse/0]).

%% Does a browser say that another site (or another port or scheme of this host) sent this?
-spec cross_site(#lyn_req{}) -> boolean().
cross_site(Req) ->
    Site = header(Req, <<"sec-fetch-site">>),
    Origin = header(Req, <<"origin">>),
    (Site =/= <<>> andalso Site =/= <<"same-origin">> andalso Site =/= <<"none">>)
        orelse (Origin =/= <<>> andalso not same_origin(Origin, Req)).

%% May this request change something? `Token` is the CSRF token it carries, or `<<>>`.
-spec may_change(#lyn_req{}, binary()) -> boolean().
may_change(Req, Token) ->
    case cross_site(Req) of
        true -> false;
        false ->
            header(Req, <<"sec-fetch-site">>) =:= <<"same-origin">>
                orelse header(Req, <<"origin">>) =/= <<>>
                orelse lyn_auth:verify_csrf(Req, Token)
                orelse not has_session(Req)
    end.

%% No session: nothing that a browser adds by itself, so nothing to borrow
has_session(#lyn_req{session_id = Sid}) -> Sid =/= undefined.

same_origin(Origin, #lyn_req{scheme = Scheme} = Req) ->
    case uri_string:parse(Origin) of
        #{scheme := OS, host := OH} = O when OH =/= <<>> ->
            Default = case OS of <<"https">> -> 443; _ -> 80 end,
            (OS =:= <<"https">> orelse (OS =:= <<"http">> andalso Scheme =/= <<"https">>))
                andalso {OH, maps:get(port, O, Default)} =:= host_port(Req, Default);
        _ ->
            false
    end.

host_port(#lyn_req{host = Host0}, Default) ->
    case uri_string:parse(<<"x://", (lowercase(Host0))/binary>>) of
        #{host := H} = U -> {H, maps:get(port, U, Default)};
        _ -> none
    end.

%% Tools for development (hot reload) answer only this computer (lyn_devguard:local/1: not for a tunnel's or a proxy's
%% visitors), under one of its names (not another one, as DNS rebinding would), and not for another site's page.
-spec dev_access(#lyn_req{}) -> boolean().
dev_access(Req) ->
    lyn_devguard:local(Req) andalso lyn_devguard:asks_for_this_computer(Req) andalso not cross_site(Req).

refuse() ->
    lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Cross-site request refused">>}, 403).

header(Req, Key) ->
    lowercase(string:trim(lyn_request:header(Req, Key, <<>>))).

%% (ASCII letters only in a value that isn't UTF-8)
lowercase(B) ->
    try string:lowercase(B) catch error:_ -> << <<(if C >= $A, C =< $Z -> C + 32; true -> C end)>> || <<C>> <= B >> end.
