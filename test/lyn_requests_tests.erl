-module(lyn_requests_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% What comes in (headers, cookies, bodies, uploaded files) and what goes out (headers, cookies, redirects, markup,
%% error pages), also when it isn't what it should be.

%% ---------------------------------------------------------------------------------------------
%% Requests

headers_and_cookies_test() ->
    R = lyn_request:new(#{method => get, path => "/a%20b?x=1&y=%C3%A9+z&flag&=e",
                          headers => [{"Cookie", "a=1; b = 2 "}, {<<"COOKIE">>, <<"c=x=y; junk">>}, {<<"X-A">>, 1}, {<<"x-a">>, <<"2">>}]}),
    ?assertMatch(#lyn_req{method = <<"GET">>, path = <<"/a b">>, query = #{<<"x">> := <<"1">>, <<"y">> := <<"é z"/utf8>>, <<"flag">> := <<>>}}, R),
    ?assertEqual(<<"1, 2">>, lyn_request:header(R, "X-A")),
    ?assertEqual({<<"1">>, <<"2">>, <<"x=y">>, undefined, none}, {lyn_request:cookie(R, <<"a">>), lyn_request:cookie(R, b), lyn_request:cookie(R, "c"),
                                                                 lyn_request:cookie(R, <<"junk">>), lyn_request:cookie(R, <<"z">>, none)}),
    ?assertEqual({undefined, 5}, {lyn_request:header(R, <<"no">>), lyn_request:header(R, <<"no">>, 5)}),
    %% Escapes that aren't: as they were sent, never a crash
    [?assertEqual({P, P}, {P, (lyn_request:parse_raw(<<"GET">>, P, #{}))#lyn_req.path}) || P <- [<<"/%zz">>, <<"/%">>, <<"/a%2">>]],
    ?assertMatch(#lyn_req{query = #{<<"a">> := <<"%zz">>}}, lyn_request:new(#{path => <<"/?a=%zz">>})),
    ?assert(is_binary((lyn_request:new(#{path => <<"/%FF%00">>}))#lyn_req.path)),
    ?assertEqual({true, true, false}, {lyn_request:wants_json(lyn_request:new(#{headers => #{<<"accept">> => <<"text/html, application/JSON">>}})),
                                       lyn_request:wants_json(lyn_request:new(#{headers => #{<<"content-type">> => <<"application/problem+json">>}})),
                                       lyn_request:wants_json(lyn_request:new(#{}))}).

json_and_form_bodies_test() ->
    Json = fun(B) -> (lyn_request:new(#{body => B, headers => #{<<"content-type">> => <<"application/json; charset=utf-8">>}}))#lyn_req.json end,
    ?assertEqual([#{<<"a">> => 1}, undefined, undefined, undefined], [Json(B) || B <- [<<"{\"a\":1}">>, <<"{">>, <<>>, <<255>>]]),
    %% Nested too deep: not read at all
    ?assertEqual(undefined, Json(binary:copy(<<"[">>, 100000))),
    ?assertEqual(undefined, Json(<<(binary:copy(<<"[">>, 65))/binary, (binary:copy(<<"]">>, 65))/binary>>)),
    ?assertMatch(#lyn_req{form = #{<<"a b">> := <<"1+1">>}}, lyn_request:new(#{body => <<"a+b=1%2B1">>, headers => #{<<"content-type">> => <<"application/x-www-form-urlencoded">>}})),
    ?assertMatch(#lyn_req{json = undefined, form = F, files = F} when F =:= #{}, lyn_request:new(#{body => <<"a=1">>, headers => #{<<"content-type">> => <<"text/plain">>}})).

part(Headers, Data) -> [<<"--B0undary\r\n">>, Headers, <<"\r\n\r\n">>, Data, <<"\r\n">>].

multipart(Parts) -> multipart(Parts, <<"multipart/form-data; boundary=\"B0undary\"">>).
multipart(Parts, Type) ->
    lyn_request:new(#{method => <<"POST">>, body => iolist_to_binary([Parts, <<"--B0undary--\r\n">>]), headers => #{<<"content-type">> => Type}}).

uploads_test() ->
    Png = <<16#89, "PNG\r\n", 16#1A, "\n", 0, 1, 2>>,
    R = multipart([
        part(<<"Content-Disposition: form-data; name=\"title\"">>, <<"Tea\r\nand cake">>),
        part(<<"content-disposition: form-data; name=\"photo\"; filename=\"../../etc/my photo é.png\"\r\nContent-Type: image/png"/utf8>>, Png),
        part(<<"Content-Disposition: form-data; name=\"none\"; filename=\"\"">>, <<>>),
        part(<<"Content-Disposition: form-data; filename=\"nameless.txt\"">>, <<"x">>),
        <<"--B0undary\r\nno headers at all\r\n">>
    ]),
    ?assertEqual(#{<<"title">> => <<"Tea\r\nand cake">>}, R#lyn_req.form),
    #lyn_upload{filename = Name, content_type = <<"image/png">>, size = 11, data = Png} = Photo = lyn_request:upload(R, <<"photo">>),
    %% Never a path, never hidden, only plain characters
    ?assertEqual(match, re:run(Name, <<"^my_photo_+\\.png$">>, [{capture, none}])),
    ?assertEqual(undefined, lyn_request:upload(R, <<"title">>)),
    ?assertEqual([<<"none">>, <<"photo">>], lists:sort(maps:keys(R#lyn_req.files))),
    ?assertEqual(Photo, lyn_request:upload(R#lyn_req{files = #{<<"many">> => [Photo, other]}}, <<"many">>)),
    %% Another boundary than the body's, or none: nothing in it
    ?assertMatch(#lyn_req{form = E, files = E} when E =:= #{}, multipart([part(<<"Content-Disposition: form-data; name=\"a\"">>, <<"1">>)], <<"multipart/form-data; boundary=other">>)),
    ?assertMatch(#lyn_req{form = E} when E =:= #{}, multipart([part(<<"Content-Disposition: form-data; name=\"a\"">>, <<"1">>)], <<"multipart/form-data">>)),
    %% Only the first 1000 parts
    Many = multipart([part([<<"Content-Disposition: form-data; name=\"f">>, integer_to_binary(I), <<"\"">>], <<"1">>) || I <- lists:seq(1, 1500)]),
    ?assert(maps:size(Many#lyn_req.form) =< 1000).

upload_checks_test() ->
    New = fun(Name, Type, Data) -> lyn_uploaded_file:new(file, Name, Type, Data) end,
    Check = fun(U, O) -> case lyn_uploaded_file:validate(U, O) of ok -> ok; {error, <<_/binary>> = W} -> W end end,
    Gif = New("a.GIF", "image/gif", <<"GIF89a...">>),
    ?assertEqual(ok, Check(Gif, #{})),
    ?assertEqual([ok, <<"File exceeds maximum allowed size">>], [Check(Gif, #{max_bytes => N}) || N <- [9, 8]]),
    ?assertEqual([ok, ok, <<"File extension not allowed">>], [Check(Gif, #{extensions => E}) || E <- [[<<"gif">>], [".Gif", png], [<<"png">>]]]),
    %% The type that was said and the one that the bytes have
    ?assertEqual([ok, <<"File MIME type not allowed or does not match content">>], [Check(Gif, #{mimes => M}) || M <- [[<<"IMAGE/gif">>], [<<"image/png">>]]]),
    ?assertNotEqual(ok, Check(New("a.png", "image/png", <<"<script>alert(1)</script>">>), #{mimes => [<<"image/png">>]})),
    ?assertNotEqual(ok, Check(New("a.exe", "image/png", <<"GIF89a">>), #{max_bytes => 100, extensions => [<<"png">>], mimes => [<<"image/png">>]})),
    ?assertEqual([<<"image/png">>, <<"image/jpeg">>, <<"image/gif">>, <<"image/webp">>, <<"application/pdf">>, <<"application/zip">>, <<"application/gzip">>, <<"text/plain">>, unknown, unknown],
                 [lyn_uploaded_file:detect_mime(B) || B <- [<<16#89, "PNG\r\n", 16#1A, "\n">>, <<255, 216, 255, 0>>, <<"GIF87a">>, <<"RIFF", 0:32, "WEBPVP8">>, <<"%PDF-1.7">>,
                                                            <<"PK", 3, 4>>, <<31, 139, 8>>, <<"hello">>, <<"a", 0>>, <<>>]]),
    ?assertEqual([<<"upload.bin">>, <<"f.htaccess">>, <<"f..">>, <<"c.txt">>, <<"a_b.txt">>], [lyn_uploaded_file:safe_filename(N) || N <- [<<>>, <<".htaccess">>, <<"a/..">>, <<"C:\\x\\c.txt">>, <<"a\0b.txt">>]]),
    ?assertEqual({200, <<".txt">>}, begin L = lyn_uploaded_file:safe_filename(<<(binary:copy(<<"a">>, 500))/binary, ".txt">>), {byte_size(L), binary:part(L, 196, 4)} end),
    %% Kept where it was asked to be, in a folder outside ASCII too
    Dir = filename:join(lyn_test:tmp_dir("uploads"), "café"),
    try
        ok = lyn_uploaded_file:save_to(Gif, unicode:characters_to_binary(filename:join(Dir, "in/a.gif"))),
        ?assertEqual({ok, <<"GIF89a...">>}, file:read_file(filename:join(Dir, "in/a.gif")))
    after file:del_dir_r(filename:dirname(Dir)) end.

proxies_test() ->
    Cfg = #lyn_config{trusted_proxies = [<<"10.0.0.0/8">>, <<"fd00::/8">>, <<"nonsense/8">>, <<"10.0.0.1/99">>]},
    Ip = fun(Peer, For) -> #lyn_req{remote_ip = R, peer = Peer} = lyn_request:apply_proxies(lyn_request:new(#{remote_ip => Peer, headers => #{<<"x-forwarded-for">> => For}}), Cfg), R end,
    ?assertEqual([<<"203.0.113.9">>, <<"203.0.113.9">>, <<"10.0.0.3">>, <<"10.0.0.2">>],
                 [Ip(<<"10.0.0.2">>, F) || F <- [<<"203.0.113.9">>, <<"6.6.6.6, 203.0.113.9, 10.0.0.3">>, <<"unknown, 10.0.0.3">>, <<"what">>]]),
    %% IPv6, and an IPv4 address on an IPv6 socket
    ?assertEqual([<<"203.0.113.9">>, <<"2001:db8::1">>, <<"203.0.113.9">>], [Ip(P, F) || {P, F} <- [{<<"fd00::2">>, <<"203.0.113.9">>}, {<<"fd00::2">>, <<"[2001:db8::1]">>}, {<<"::ffff:10.0.0.2">>, <<"203.0.113.9">>}]]),
    %% Not from a proxy we know: its headers count for nothing
    ?assertEqual([<<"203.0.113.5">>, <<"junk">>], [Ip(P, <<"127.0.0.1">>) || P <- [<<"203.0.113.5">>, <<"junk">>]]),
    Scheme = fun(V) -> (lyn_request:apply_proxies(lyn_request:new(#{remote_ip => <<"10.0.0.2">>, headers => #{<<"x-forwarded-proto">> => V}}), Cfg))#lyn_req.scheme end,
    ?assertEqual([<<"https">>, <<"http">>, <<"https">>, <<"http">>], [Scheme(V) || V <- [<<"https">>, <<"https, http">>, <<"http, HTTPS">>, <<"gopher">>]]).

%% ---------------------------------------------------------------------------------------------
%% Responses

headers_out_test() ->
    R = lyn_response:new(<<"x">>),
    ?assertMatch(#lyn_res{status = 200, body = <<"x">>, headers = H} when H =:= #{}, R),
    ?assertMatch(#lyn_res{status = 201}, lyn_response:new(<<"x">>, 201)),
    ?assertMatch(#lyn_res{headers = #{<<"content-type">> := <<"text/html", _/binary>>}}, lyn_response:html(<<"x">>)),
    ?assertMatch(#lyn_res{headers = #{<<"x-a">> := <<"5">>, <<"x-b">> := <<"é"/utf8>>}}, lyn_response:with_header(lyn_response:with_header(R, "X-A", 5), 'X-B', "é")),
    %% A line break would start another header, a space or colon in a name another one
    [?assertError({invalid_header_value, _}, lyn_response:with_header(R, <<"x-a">>, V)) || V <- [<<"a\r\nset-cookie: b=c">>, <<"a\nb">>, <<"a", 0>>, <<127>>]],
    [?assertError({invalid_header_name, _}, lyn_response:with_header(R, K, <<"v">>)) || K <- [<<"a b">>, <<"a:">>, <<>>, <<"a\r\n">>, <<"é"/utf8>>]],
    ?assertError({invalid_header_value, _}, lyn_response:valid_headers(R#lyn_res{headers = #{<<"x">> => <<"a\r\nb">>}})),
    ?assertError({invalid_header_value, _}, lyn_response:valid_headers(R#lyn_res{cookies = [<<"a=b\r\nx: y">>]})),
    %% Cookies: kept from scripts unless asked otherwise, and no value that ends the cookie
    ?assertMatch(#lyn_res{cookies = [<<"a=1; Path=/; HttpOnly; SameSite=Lax">>]}, lyn_response:with_cookie(R, a, 1)),
    ?assertEqual(<<"a=1; Path=/x; Max-Age=60; SameSite=Strict; Secure">>,
                 lyn_response:format_cookie(<<"a">>, "1", #{path => <<"/x">>, max_age => 60, http_only => false, same_site => 'Strict', secure => true})),
    [?assertError({invalid_cookie_value, _}, lyn_response:format_cookie(<<"a">>, V, #{})) || V <- [<<"1; Domain=x">>, <<"a b">>, <<"a,b">>]],
    ?assertError({invalid_header_name, _}, lyn_response:format_cookie(<<"a=b">>, <<"1">>, #{})).

security_headers_test() ->
    R = lyn_response:html(<<"x">>),
    Headers = fun(Scheme, Cfg) -> (lyn_response:with_security_headers(R, Scheme, Cfg))#lyn_res.headers end,
    ?assertMatch(#{<<"x-content-type-options">> := <<"nosniff">>, <<"x-frame-options">> := <<"SAMEORIGIN">>}, (lyn_response:with_security_headers(R, #lyn_config{}))#lyn_res.headers),
    ?assertEqual([undefined, undefined, <<"default-src 'self'">>], [maps:get(<<"content-security-policy">>, Headers(<<"http">>, #lyn_config{csp = C}), undefined) || C <- [undefined, <<>>, <<"default-src 'self'">>]]),
    %% Only over HTTPS, and only in production: a browser keeps to it for a year
    ?assertEqual([false, false, true], [maps:is_key(<<"strict-transport-security">>, Headers(S, #lyn_config{env = E})) || {S, E} <- [{<<"http">>, <<"production">>}, {<<"https">>, <<"dev">>}, {<<"https">>, <<"production">>}]]),
    ?assertEqual(<<"DENY">>, maps:get(<<"x-frame-options">>, (lyn_response:with_security_headers(lyn_response:with_header(R, <<"X-Frame-Options">>, <<"DENY">>), #lyn_config{}))#lyn_res.headers)).

redirects_test() ->
    ?assertMatch(#lyn_res{status = 302, headers = #{<<"location">> := <<"/a?b=c#d">>}}, lyn_response:redirect(<<"/a?b=c#d">>)),
    ?assertMatch(#lyn_res{status = 303, headers = #{<<"location">> := <<"next">>}}, lyn_response:redirect("next", 303)),
    %% Every way a browser reads another site into it
    [?assertError({external_redirect, _}, lyn_response:redirect(U)) || U <- [<<"https://evil.example">>, <<"//evil.example">>, <<"/\\evil.example">>, <<"\\\\evil.example">>, <<" https://evil.example">>, <<" //evil.example">>, <<"  /\\evil.example">>,
        <<"javascript:alert(1)">>, <<"/\t/evil.example">>, <<"/a\r\nx: y">>, <<" //evil.example">>,
        %% (`http:/x` is http://x, and browsers leave out tabs, line ends and the control characters before an address)
        <<"http:/evil.example">>, <<"HTTPS:evil.example">>, <<"/\n/evil.example">>, <<"\n//evil.example">>, <<1, "//evil.example">>, <<0, "https://evil.example">>,
        <<31, "\\/evil.example">>, <<"/ok", 0>>, <<"\\/evil.example">>, <<" \t//evil.example">>, "https:\\\\evil.example"]],
    ?assertMatch(#lyn_res{status = 302, headers = #{<<"location">> := <<"https://partner.example/x">>}}, lyn_response:redirect_external(<<"https://partner.example/x">>)),
    ?assertMatch(#lyn_res{headers = #{<<"location">> := <<"about:blank">>}}, lyn_response:redirect_external(<<"javascript:alert(1)">>)).

reasons_test() ->
    [?assertMatch({S, <<C, _/binary>>} when C >= $A andalso C =< $Z, {S, lyn_response:reason_phrase(S)})
     || S <- [200, 201, 204, 301, 302, 303, 304, 307, 308, 400, 401, 403, 404, 405, 408, 409, 413, 415, 419, 422, 429, 431, 500, 502, 503]],
    ?assertEqual({<<"Not Found">>, <<"Unknown">>}, {lyn_response:reason_phrase(404), lyn_response:reason_phrase(599)}).

%% ---------------------------------------------------------------------------------------------
%% Markup

escape_test() ->
    ?assertEqual(<<"&lt;a href=&quot;x&quot;&gt;&#039;&amp;">>, lyn_html:escape(<<"<a href=\"x\">'&">>)),
    ?assertEqual([<<>>, <<>>, <<>>, <<"true">>, <<"false">>, <<"5">>, <<"1.5">>, <<"&lt;a&gt;">>, <<"é&lt;"/utf8>>, <<"[1,0]">>, <<"{&lt;&lt;&quot;&lt;&quot;&gt;&gt;,1}">>],
                 [lyn_html:escape(V) || V <- [undefined, nil, null, true, false, 5, 1.5, '<a>', "é<", [1, 0], {<<"<">>, 1}]]),
    ?assertEqual([<<>>, <<>>, <<>>, <<>>, <<>>, <<"0">>, <<"<b>">>, <<"&lt;b&gt;">>, <<"a<b>&lt;">>],
                 [lyn_html:text(V) || V <- [undefined, nil, null, false, true, 0, lyn_raw_html:new(<<"<b>">>), <<"<b>">>, [<<"a">>, lyn_raw_html:new(["<", "b>"]), <<"<">>]]]),
    ?assertEqual([<<>>, <<>>, <<>>, <<"a&lt;">>, <<"ab">>], [lyn_html:render_children(V) || V <- [nil, null, [], "a<", [<<"a">>, null, [<<"b">>]]]]),
    ?assertEqual([<<>>, <<"{a}">>, <<"x">>, <<"x">>], [lyn_raw_html:to_binary(lyn_raw_html:new(V)) || V <- [undefined, {a}, #lyn_raw{html = <<"x">>}, <<"x">>]]),
    ?assertEqual({true, false, <<"x">>}, {lyn_raw_html:is_raw(#lyn_raw{}), lyn_raw_html:is_raw(<<"x">>), lyn_raw_html:to_binary(<<"x">>)}).

urls_test() ->
    Safe = fun(U) -> lyn_html:safe_url(U) =/= <<"about:blank">> end,
    ?assertEqual([], [U || U <- [<<"/a">>, <<"a/b">>, <<"./a">>, <<"?a">>, <<"#a">>, <<>>, <<"https://a.b">>, <<"mailto:a@b">>, <<"tel:1">>, <<"  ">>], not Safe(U)]),
    ?assertEqual([], [U || U <- [<<"javascript:alert(1)">>, <<" JavaScript:alert(1)">>, <<"java\nscript:alert(1)">>, <<1, "javascript:alert(1)">>, <<"data:text/html,<script>">>, <<"vbscript:x">>,
                                 <<"data:image/png;base64,AA">>], Safe(U)]),
    ?assertEqual({<<>>, <<>>}, {lyn_html:safe_url(undefined), lyn_html:safe_url(nil)}),
    %% Pictures may be data, but not a drawing that can hold scripts
    ?assertEqual([<<"data:image/png;base64,AA">>, <<"about:blank">>], [lyn_html:safe_url(U, <<"SRC">>) || U <- [<<"data:image/png;base64,AA">>, <<"data:image/svg+xml,<svg>">>]]),
    ?assertEqual([<<"/a.png 1x, /b.png 2x,">>, <<"about:blank">>], [lyn_html:safe_url(U, <<"srcset">>) || U <- [<<"/a.png 1x, /b.png 2x,">>, <<"/a.png 1x, javascript:x 2x">>]]).

element_test() ->
    E = fun(T, A, C) -> lyn_raw_html:to_binary(lyn_html:element(T, A, C)) end,
    ?assertEqual(<<"<p class=\"a\" for=\"b\">x</p>">>, E(p, [{className, <<"a">>}, {<<"htmlFor">>, "b"}], <<"x">>)),
    %% No attribute that runs code or that a value made up
    ?assertEqual(<<"<p>x</p>">>, E(<<"p">>, #{<<"onclick">> => <<"alert(1)">>, <<"srcdoc">> => <<"<script>">>, <<"a b">> => 1, <<"\"><script>">> => 1, <<"none">> => null, <<"no">> => nil, <<"off">> => false,
                                                <<"onClick">> => lyn_html:new_handler(<<"c">>, <<"h">>)}, <<"x">>)),
    ?assertEqual(<<"<a href=\"about:blank\">x</a>">>, E(<<"a">>, #{<<"href">> => <<"javascript:alert(1)">>}, <<"x">>)),
    ?assertEqual(<<"<a title=\"&quot;&gt;\" hidden>x</a>">>, E(<<"a">>, [{<<"title">>, <<"\">">>}, {<<"hidden">>, true}, {<<"disabled">>, 0}], <<"x">>)),
    ?assertEqual(<<"<br data-x>">>, E(<<"br">>, [{<<"data-x">>, true}], [])),
    ?assertEqual(<<"<p draggable=\"false\" aria-busy=\"true\" spellcheck=\"&lt;\">x</p>">>, E(<<"p">>, [{<<"draggable">>, false}, {<<"aria-busy">>, true}, {<<"spellcheck">>, <<"<">>}], <<"x">>)),
    %% Styles and classes as maps and lists: a value can't end the attribute, or start another rule
    ?assertEqual(<<"<p class=\"a b\">x</p>">>, E(<<"p">>, [{<<"class">>, [<<"a">>, {<<"b">>, true}, {<<"c">>, false}, null]}], <<"x">>)),
    ?assertEqual(<<"<p class=\"on\">x</p>">>, E(<<"p">>, [{<<"class">>, #{<<"on">> => 1, <<"off">> => <<>>}}], <<"x">>)),
    ?assertEqual(<<"<p>x</p>">>, E(<<"p">>, [{<<"class">>, #{}}, {<<"class">>, [null]}, {<<"style">>, #{<<"color">> => undefined}}], <<"x">>)),
    Style = E(<<"p">>, [{<<"style">>, #{<<"color">> => <<"red;background:url(x)\"">>}}], <<"x">>),
    ?assertEqual({nomatch, nomatch}, {binary:match(Style, <<";background">>), binary:match(Style, <<")\"\"">>)}),
    %% Its markup, a text box's text, the chosen option, a stylesheet
    ?assertEqual(<<"<p data-pe-html><b></b></p>">>, E(<<"p">>, [{<<"html">>, <<"<b></b>">>}], <<"x">>)),
    ?assertEqual([<<"<p data-pe-html></p>">>, <<"<p data-pe-html></p>">>, <<"<p data-pe-html><i></p>">>], [E(<<"p">>, [{<<"html">>, V}], <<"x">>) || V <- [undefined, nil, lyn_raw_html:new(<<"<i>">>)]]),
    ?assertEqual(<<"<textarea>&lt;/textarea&gt;</textarea>">>, E(<<"textarea">>, [{<<"value">>, <<"</textarea>">>}], [])),
    ?assertNotEqual(nomatch, binary:match(E(<<"select">>, [{<<"value">>, <<"b">>}], [lyn_html:element(<<"option">>, [{<<"value">>, V}], V) || V <- [<<"a">>, <<"b">>]]), <<"<option value=\"b\" selected">>)),
    ?assertEqual(<<"<style>a{}<\\/style></style>">>, E(<<"style">>, [], lyn_raw_html:new(<<"a{}</style>">>))),
    ?assertEqual(<<"<p>x</p>">>, E(<<"p">>, nothing, <<"x">>)).

classes_test() ->
    ?assertEqual(<<"a b c d e">>, lyn_html:classes([<<" a ">>, undefined, nil, false, <<>>, <<"  ">>, "b", "  ", {c, 1}, {<<"x">>, nil}, #{<<"d">> => true}, #{}, [<<"e">>], [null], 5])),
    ?assertEqual([<<"a">>, <<"b">>, <<>>], [lyn_html:classes(V) || V <- [#{a => true, z => 0}, <<" b ">>, 5]]),
    H = lyn_html:new_handler(<<"c1">>, <<"h2">>),
    ?assertEqual({true, false}, {lyn_html:is_handler(H), lyn_html:is_handler(<<"h">>)}),
    ?assertEqual([<<"c1:h2:click c1:h2:input">>, undefined], [lyn_html:handler_attr(L) || L <- [[{H, <<"click">>}, junk, {H, input}], [junk]]]).

%% What a page adds to its head
page_head_test() ->
    lyn_state:clear_req(),
    try
        <<"T">> = lyn_page:title("T"),
        ok = lyn_page:head(lyn_raw_html:new(<<"<base>">>)),
        ok = lyn_page:head(["<x", ">"]),
        ok = lyn_page:head(undefined),
        lyn_page:meta(<<"og:title">>, <<"\"><script>">>),
        lyn_page:meta(<<"article:tag">>, 5),
        lyn_page:meta(<<"description">>, "d"),
        lyn_page:link_tag(<<"canonical">>, <<"javascript:alert(1)">>),
        lyn_page:json_ld(#{<<"name">> => <<"</script><script>alert(1)">>}),
        Head = iolist_to_binary(lyn_page:head()),
        [?assertNotEqual({T, nomatch}, {T, binary:match(Head, T)}) || T <- [<<"<base>">>, <<"<x>">>, <<"property=\"og:title\" content=\"&quot;&gt;&lt;script&gt;\"">>,
            <<"property=\"article:tag\" content=\"5\"">>, <<"name=\"description\" content=\"d\"">>, <<"href=\"about:blank\"">>]],
        ?assertEqual(1, length(binary:matches(Head, <<"</script>">>))),
        ?assertEqual({undefined, #{}, none}, {lyn_page:param(<<"a">>), lyn_page:params(), lyn_page:query_param(a, none)}),
        lyn_page:set_request((lyn_request:new(#{path => <<"/p?q=1">>}))#lyn_req{params = #{<<"id">> => 7}}),
        ?assertEqual({7, 7, 0, <<"1">>, <<"/p">>}, {lyn_page:param(<<"id">>), lyn_page:param(id), lyn_page:param("no", 0), lyn_page:query_param(<<"q">>), lyn_page:path()})
    after lyn_state:clear_req() end.

%% ---------------------------------------------------------------------------------------------
%% Error pages: everything in development, nothing in production

error_pages_test() ->
    Dir = filename:join(lyn_test:tmp_dir("error page"), "é"),
    File = unicode:characters_to_binary(filename:join(Dir, "bad.lyne")),
    ok = filelib:ensure_dir(File),
    ok = file:write_file(File, <<"one\r\ntwo\nthree <script>\nfour\nfive\nsix\nseven">>),
    Err = #{message => <<"<b>wrong</b>">>, file => File, line => 3, column => 7},
    Req = lyn_request:new(#{path => <<"/<script>">>}),
    try
        #lyn_res{status = 500, body = Page} = lyn_error_page:render_compile_error(Err, #lyn_config{debug = true}),
        [?assertNotEqual({T, nomatch}, {T, binary:match(Page, T)}) || T <- [<<"&lt;b&gt;wrong&lt;/b&gt;">>, <<"bad.lyne:3:7">>, <<"<span class=\"hl\">3 | three &lt;script&gt;</span>">>, <<"6 | six">>]],
        ?assertEqual({nomatch, nomatch}, {binary:match(Page, <<"<script">>), binary:match(Page, <<"seven">>)}),
        #lyn_res{status = 500, body = NoFile} = lyn_error_page:render_compile_error(Err#{file => <<"/nowhere/at/all">>}, #lyn_config{debug = true}),
        ?assertNotEqual(nomatch, binary:match(NoFile, <<"<pre></pre>">>)),
        #lyn_res{status = 500, body = Crash} = lyn_error_page:render_exception(error, {bad, <<"<i>">>}, [{m, f, 1, []}], Req, #lyn_config{debug = true}),
        [?assertNotEqual({T, nomatch}, {T, binary:match(Crash, T)}) || T <- [<<"GET /&lt;script&gt;">>, <<"{m,f,1,[]}">>, <<"&lt;i&gt;">>]],
        [?assertMatch(#lyn_res{status = 500, body = <<"<h1>500 Internal Server Error</h1>">>}, R)
         || R <- [lyn_error_page:render_compile_error(Err, #lyn_config{debug = false}), lyn_error_page:render_exception(error, secret, [], Req, #lyn_config{debug = false})]]
    after file:del_dir_r(filename:dirname(Dir)) end.
