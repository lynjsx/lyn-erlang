-module(lyn_response).

-include("lyn.hrl").

-export([
    new/1, new/2, new/3,
    html/1, html/2,
    json/1, json/2,
    text/1, text/2,
    redirect/1, redirect/2, redirect_external/1, redirect_external/2,
    sse/1,
    valid_headers/1, sendable/1,
    with_header/3,
    with_cookie/3, with_cookie/4,
    with_security_headers/2, with_security_headers/3,
    format_cookie/3,
    reason_phrase/1
]).

new(Body) -> new(Body, 200, #{}).
new(Body, Status) -> new(Body, Status, #{}).
new(Body, Status, Headers) ->
    #lyn_res{status = Status, headers = Headers, body = Body}.

html(Body) -> html(Body, 200).
html(Body, Status) ->
    #lyn_res{
        status = Status,
        headers = #{<<"content-type">> => <<"text/html; charset=utf-8">>},
        body = Body
    }.

json(Data) -> json(Data, 200).
json(Data, Status) ->
    #lyn_res{
        status = Status,
        headers = #{
            <<"content-type">> => <<"application/json; charset=utf-8">>,
            <<"cache-control">> => <<"no-store">>
        },
        body = lyn_json:encode(Data)
    }.

text(Body) -> text(Body, 200).
text(Body, Status) ->
    #lyn_res{
        status = Status,
        headers = #{<<"content-type">> => <<"text/plain; charset=utf-8">>},
        body = Body
    }.

%% To a page of this site: `/path`, `?query`, `#part` or a relative path. A URL that names a host or a scheme raises:
%% a `next` parameter must not send visitors elsewhere. Use redirect_external/1,2 to leave the site on purpose.
redirect(Url) -> redirect(Url, 302).
redirect(Url0, Status) ->
    Url = to_bin(Url0),
    case local_url(Url) of
        true -> location(Url, Status);
        false -> error({external_redirect, Url})
    end.

redirect_external(Url) -> redirect_external(Url, 302).
redirect_external(Url, Status) ->
    location(lyn_html:safe_url(to_bin(Url), <<"href">>), Status).

location(Url, Status) ->
    #lyn_res{status = Status, headers = #{<<"location">> => check_value(Url)}, body = <<>>}.

%% Browsers skip tabs and newlines in a URL, and spaces in front of it, and read a backslash as a slash. An address of
%% this site needs none of them, so one that has them isn't looked at a second time without them.
local_url(Url) ->
    not has_control(Url) andalso binary:match(Url, <<"\t">>) =:= nomatch
        andalso re:run(Url, <<"^(?:\\s|[a-z][a-z0-9+.-]*:|[/\\\\]{2})">>, [caseless]) =:= nomatch.

sse(StreamFun) when is_function(StreamFun, 1) ->
    #lyn_res{
        status = 200,
        headers = #{
            <<"content-type">> => <<"text/event-stream; charset=utf-8">>,
            <<"cache-control">> => <<"no-cache, no-transform">>,
            <<"connection">> => <<"keep-alive">>,
            <<"x-accel-buffering">> => <<"no">>
        },
        sse = StreamFun
    }.

with_header(#lyn_res{headers = H} = Res, Key, Val) ->
    Res#lyn_res{headers = H#{string:lowercase(check_name(to_bin(Key))) => check_value(to_bin(Val))}}.

%% A line break in a header would start a header of its own (H-08)
check_value(V) ->
    case has_control(V) of
        true -> error({invalid_header_value, V});
        false -> V
    end.

check_name(K) ->
    case re:run(K, <<"^[A-Za-z0-9!#$%&'*+.^_`|~-]+\\z">>) of
        nomatch -> error({invalid_header_name, K});
        _ -> K
    end.

has_control(V) ->
    lists:any(fun(C) -> (C < 32 andalso C =/= $\t) orelse C =:= 127 end, binary_to_list(V)).

valid_headers(Res) -> _ = sendable(Res), ok.

%% The response as it goes out, also for headers that were set without with_header/3: names and values that can't end
%% their line, as bytes (a character of a value is whole UTF-8), and an address to go to in ASCII.
-spec sendable(#lyn_res{}) -> #lyn_res{}.
sendable(#lyn_res{headers = H, cookies = Cs} = Res) ->
    lists:foreach(fun check_value/1, Cs),
    Res#lyn_res{headers = maps:from_list([begin
                                              Name = check_name(to_bin(K)),
                                              Value = check_value(to_bin(V)),
                                              {Name, case lyn_bytes:lowercase(Name) of <<"location">> -> ascii_address(Value); _ -> Value end}
                                          end || {K, V} <- maps:to_list(H)])}.

%% `/č` is `/%C4%8D`: some servers and proxies on the way write one byte of a character, and U+010A would be a line break
ascii_address(Url) ->
    << <<(case C > 32 andalso C < 127 of true -> <<C>>; false -> <<$%, (binary:encode_hex(<<C>>))/binary>> end)/binary>> || <<C>> <= lyn_bytes:trim(Url, " \t") >>.

with_cookie(Res, Name, Val) ->
    with_cookie(Res, Name, Val, #{}).

with_cookie(#lyn_res{cookies = Cs} = Res, Name, Val, Opts) ->
    Res#lyn_res{cookies = Cs ++ [format_cookie(Name, Val, Opts)]}.

format_cookie(Name, Val0, Opts) ->
    Val = to_bin(Val0),
    _ = check_name(to_bin(Name)),
    _ = case binary:match(check_value(Val), [<<";">>, <<",">>, <<" ">>]) of
        nomatch -> ok;
        _ -> error({invalid_cookie_value, Val})
    end,
    Base = <<(to_bin(Name))/binary, "=", (to_bin(Val))/binary>>,
    Path = <<"; Path=", (to_bin(maps:get(path, Opts, <<"/">>)))/binary>>,
    HttpOnly = case maps:get(http_only, Opts, true) of true -> <<"; HttpOnly">>; false -> <<>> end,
    SameSite = <<"; SameSite=", (to_bin(maps:get(same_site, Opts, <<"Lax">>)))/binary>>,
    Secure = case maps:get(secure, Opts, false) of true -> <<"; Secure">>; false -> <<>> end,
    MaxAge = case maps:get(max_age, Opts, undefined) of
        undefined -> <<>>;
        N when is_integer(N) -> <<"; Max-Age=", (integer_to_binary(N))/binary>>
    end,
    <<Base/binary, Path/binary, MaxAge/binary, HttpOnly/binary, SameSite/binary, Secure/binary>>.

%% Headers every response gets; a page that sets one of them itself keeps its own value
with_security_headers(Res, Cfg) -> with_security_headers(Res, <<"http">>, Cfg).
with_security_headers(#lyn_res{headers = H} = Res, Scheme, #lyn_config{csp = Csp} = Cfg) ->
    Base = #{
        <<"x-content-type-options">> => <<"nosniff">>,
        <<"x-frame-options">> => <<"SAMEORIGIN">>,
        <<"referrer-policy">> => <<"strict-origin-when-cross-origin">>,
        <<"cross-origin-opener-policy">> => <<"same-origin">>
    },
    H1 = case Csp of
        undefined -> Base;
        <<>> -> Base;
        Policy -> Base#{<<"content-security-policy">> => Policy}
    end,
    H2 = case Scheme =:= <<"https">> andalso lyn_config:is_prod(Cfg) of
        true -> H1#{<<"strict-transport-security">> => <<"max-age=31536000">>};
        false -> H1
    end,
    Res#lyn_res{headers = maps:merge(H2, H)}.

reason_phrase(200) -> <<"OK">>;
reason_phrase(201) -> <<"Created">>;
reason_phrase(204) -> <<"No Content">>;
reason_phrase(301) -> <<"Moved Permanently">>;
reason_phrase(302) -> <<"Found">>;
reason_phrase(304) -> <<"Not Modified">>;
reason_phrase(400) -> <<"Bad Request">>;
reason_phrase(401) -> <<"Unauthorized">>;
reason_phrase(403) -> <<"Forbidden">>;
reason_phrase(404) -> <<"Not Found">>;
reason_phrase(405) -> <<"Method Not Allowed">>;
reason_phrase(408) -> <<"Request Timeout">>;
reason_phrase(409) -> <<"Conflict">>;
reason_phrase(431) -> <<"Request Header Fields Too Large">>;
reason_phrase(303) -> <<"See Other">>;
reason_phrase(307) -> <<"Temporary Redirect">>;
reason_phrase(308) -> <<"Permanent Redirect">>;
reason_phrase(413) -> <<"Payload Too Large">>;
reason_phrase(415) -> <<"Unsupported Media Type">>;
reason_phrase(419) -> <<"Authentication Timeout">>;
reason_phrase(422) -> <<"Unprocessable Entity">>;
reason_phrase(429) -> <<"Too Many Requests">>;
reason_phrase(500) -> <<"Internal Server Error">>;
reason_phrase(502) -> <<"Bad Gateway">>;
reason_phrase(503) -> <<"Service Unavailable">>;
reason_phrase(_) -> <<"Unknown">>.

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(I) when is_integer(I) -> integer_to_binary(I).
