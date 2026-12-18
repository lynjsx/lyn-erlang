-module(lyn_security_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

html_xss_and_url_hardening_test() ->
    ?assertEqual(<<"&lt;script&gt;alert(&#039;x&#039;)&lt;/script&gt;">>, lyn_html:escape(<<"<script>alert('x')</script>">>)),
    %% H-25: dangerous URL schemes blocked
    ?assertEqual(<<"about:blank">>, lyn_html:safe_url(<<"javascript:alert(1)">>, <<"href">>)),
    ?assertEqual(<<"about:blank">>, lyn_html:safe_url(<<"  JaVa\tScRiPt:alert(1)">>, <<"href">>)),
    ?assertEqual(<<"about:blank">>, lyn_html:safe_url(<<"vbscript:msgbox(1)">>, <<"href">>)),
    ?assertEqual(<<"about:blank">>, lyn_html:safe_url(<<"data:text/html,<script>alert(1)</script>">>, <<"src">>)),
    ?assertEqual(<<"about:blank">>, lyn_html:safe_url(<<"data:image/svg+xml,<svg onload=alert(1)>">>, <<"src">>)),
    ?assertEqual(<<"about:blank">>, lyn_html:safe_url(<<"data:image/png;base64,AAA">>, <<"href">>)),
    ?assertEqual(<<"data:image/png;base64,AAA">>, lyn_html:safe_url(<<"data:image/png;base64,AAA">>, <<"src">>)),
    ?assertEqual(<<"https://lynjsx.com">>, lyn_html:safe_url(<<"https://lynjsx.com">>, <<"href">>)),
    %% srcset checked URL-by-URL
    ?assertEqual(<<"about:blank">>, lyn_html:safe_url(<<"/ok.png 1x, javascript:evil 2x">>, <<"srcset">>)),
    %% Dynamic on* & srcdoc stripped
    El = lyn_html:render_children(lyn_html:element(<<"iframe">>, [{<<"srcdoc">>, <<"<script>1</script>">>}, {<<"onclick">>, <<"evil()">>}, {<<"title">>, <<"Safe">>}], [])),
    ?assertEqual(<<"<iframe title=\"Safe\"></iframe>">>, El).

safe_json_script_escaping_test() ->
    Safe = lyn_json:encode_safe_script(#{<<"html">> => <<"</script><img src=x onerror=alert('1') &">>} ),
    ?assertEqual(nomatch, binary:match(Safe, <<"</script>">>)),
    ?assertNotEqual(nomatch, binary:match(Safe, <<"\\u003c">>)),
    ?assertNotEqual(nomatch, binary:match(Safe, <<"\\u003e">>)),
    ?assertNotEqual(nomatch, binary:match(Safe, <<"\\u0026">>)).

password_hashing_and_jwt_test() ->
    Hash = lyn_auth:hash_password(<<"s3cr3t-erlang!">>),
    ?assertMatch(<<"pbkdf2_sha256$", _/binary>>, Hash),
    ?assertEqual(true, lyn_auth:verify_password(<<"s3cr3t-erlang!">>, Hash)),
    ?assertEqual(false, lyn_auth:verify_password(<<"wrong">>, Hash)),
    Secret = <<"super-secret-signing-key-for-tests-12345">>,
    Tok = lyn_auth:sign_token(#{<<"sub">> => 42}, Secret, #{iss => <<"lyn">>, aud => <<"web">>, typ => <<"access">>, ttl => 60}),
    {ok, Claims} = lyn_auth:verify_token(Tok, Secret, #{iss => <<"lyn">>, aud => <<"web">>, typ => <<"access">>}),
    ?assertEqual(42, maps:get(<<"sub">>, Claims)),
    ?assertEqual({error, invalid_audience}, lyn_auth:verify_token(Tok, Secret, #{aud => <<"mobile">>})),
    ?assertEqual({error, invalid_issuer}, lyn_auth:verify_token(Tok, Secret, #{iss => <<"other">>})),
    ?assertEqual({error, invalid_signature}, lyn_auth:verify_token(Tok, <<"wrong-secret">>)),
    ExpTok = lyn_auth:sign_token(#{<<"sub">> => 1, <<"exp">> => erlang:system_time(second) - 120}, Secret),
    ?assertEqual({error, expired}, lyn_auth:verify_token(ExpTok, Secret, #{leeway => 10})).

persistent_sessions_survive_reload_test() ->
    TmpDir = lyn_test:tmp_dir("sessions"),
    Cfg = #lyn_config{root = list_to_binary(TmpDir), secret = <<"0123456789abcdef0123456789abcdef">>, session_dir = <<"sessions">>},
    Req0 = lyn_request:new(#{method => <<"GET">>, path => <<"/">>}),
    {Req1, CookieMeta} = lyn_auth:hydrate_request(Req0, Cfg),
    lyn_auth:login(#{<<"id">> => 7, <<"name">> => <<"Joe">>}),
    Res1 = lyn_auth:persist_request_session(Req1, lyn_response:text(<<"ok">>), CookieMeta, Cfg),
    [SetCookie | _] = Res1#lyn_res.cookies,
    [CookiePair | _] = binary:split(SetCookie, <<";">>),
    [<<"lyn_session">>, SignedVal] = binary:split(CookiePair, <<"=">>),
    %% Clear all process state (simulating brand new request / server restart!)
    lyn_state:clear_req(),
    Req2 = lyn_request:new(#{method => <<"GET">>, path => <<"/">>, cookies => #{<<"lyn_session">> => SignedVal}}),
    {Req3, _} = lyn_auth:hydrate_request(Req2, Cfg),
    ?assertEqual(<<"Joe">>, maps:get(<<"name">>, Req3#lyn_req.user)),
    _ = file:del_dir_r(TmpDir).

rbac_permissions_and_policies_test() ->
    lyn_permissions:clear(),
    lyn_permissions:define_role(<<"editor">>, [<<"posts.*">>, <<"comments.read">>]),
    lyn_permissions:define_policy(<<"post.delete">>, fun(U, Post) ->
        maps:get(<<"id">>, U) =:= maps:get(<<"author_id">>, Post)
    end),
    Editor = #{<<"id">> => 5, <<"role">> => <<"editor">>},
    ?assertEqual(true, lyn_permissions:allowed(Editor, <<"posts.edit">>)),
    ?assertEqual(true, lyn_permissions:allowed(Editor, <<"comments.read">>)),
    ?assertEqual(false, lyn_permissions:allowed(Editor, <<"billing.refund">>)),
    ?assertEqual(true, lyn_permissions:allowed(Editor, <<"post.delete">>, #{<<"author_id">> => 5})),
    ?assertEqual(false, lyn_permissions:allowed(Editor, <<"post.delete">>, #{<<"author_id">> => 9})),
    lyn_permissions:clear().

rate_limit_test() ->
    Key = <<"test_rl_", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    ?assertMatch({ok, 1}, lyn_rate_limit:check(Key, 2, 60)),
    ?assertMatch({ok, 0}, lyn_rate_limit:check(Key, 2, 60)),
    ?assertMatch({denied, _}, lyn_rate_limit:check(Key, 2, 60)).

ssrf_outbound_blocking_test() ->
    ?assertMatch({error, {ssrf_blocked, _}}, lyn_outbound:get(<<"http://127.0.0.1:8080/secret">>)),
    ?assertMatch({error, {ssrf_blocked, _}}, lyn_outbound:get(<<"http://169.254.169.254/latest/meta-data/">>)),
    ?assertMatch({error, {ssrf_blocked, _}}, lyn_outbound:get(<<"http://10.0.0.1/internal">>)),
    ?assertMatch({error, {ssrf_blocked, _}}, lyn_outbound:get(<<"http://192.168.1.1/">>)),
    ?assertMatch({error, {ssrf_blocked, _}}, lyn_outbound:get(<<"file:///etc/passwd">>)).

upload_validation_and_magic_bytes_test() ->
    PngBytes = <<16#89, "PNG\r\n", 16#1A, "\n", 0, 0, 0, 13>>,
    Good = lyn_uploaded_file:new(<<"avatar">>, <<"../../pic.png">>, <<"image/png">>, PngBytes),
    ?assertEqual(<<"pic.png">>, Good#lyn_upload.filename),
    ?assertEqual(ok, lyn_uploaded_file:validate(Good, #{max_bytes => 1024, extensions => [<<"png">>], mimes => [<<"image/png">>]})),
    Spoofed = lyn_uploaded_file:new(<<"avatar">>, <<"evil.png">>, <<"image/png">>, <<"%PDF-1.4 fake">>),
    ?assertMatch({error, _}, lyn_uploaded_file:validate(Spoofed, #{mimes => [<<"image/png">>]})).

oauth_pkce_test() ->
    {V, C} = lyn_oauth:pkce_pair(),
    ?assert(byte_size(V) >= 32),
    ?assert(byte_size(C) >= 32),
    ?assertNotEqual(V, C),
    #{url := Url} = lyn_oauth:authorization_url(<<"github">>, #{client_id => <<"cid">>, redirect_uri => <<"https://app.test/cb">>}),
    ?assertNotEqual(nomatch, binary:match(Url, <<"code_challenge_method=S256">>)).

rpc_csrf_and_cross_site_refusal_test() ->
    application:ensure_all_started(lyn),
    Client = lyn_test:new(<<"examples/board">>),
    %% Missing X-Lyn-Rpc and CSRF -> refused 403
    R1 = lyn_test:post_json(Client, <<"/_lyn/rpc">>, #{<<"fn">> => <<"board_team:owner_name">>, <<"args">> => [1]}),
    ?assertEqual(403, maps:get(status, R1)),
    %% Sec-Fetch-Site: cross-site -> refused 403 even with X-Lyn-Rpc
    R2 = lyn_test:post_json(Client, <<"/_lyn/rpc">>, #{<<"fn">> => <<"board_team:owner_name">>, <<"args">> => [1]},
        #{headers => #{<<"x-lyn-rpc">> => <<"1">>, <<"sec-fetch-site">> => <<"cross-site">>}}),
    ?assertEqual(403, maps:get(status, R2)),
    %% A function that browser code doesn't call -> 404, the same as for one that isn't there
    R3 = lyn_test:rpc(Client, <<"board_team:points_label">>, [5]),
    ?assertEqual(404, maps:get(status, R3)),
    ?assertEqual(maps:get(body, R3), maps:get(body, lyn_test:rpc(Client, <<"board_team:not_there">>, [5]))),
    %% Valid RPC call -> 200
    R4 = lyn_test:rpc(Client, <<"board_team:owner_name">>, [1]),
    ?assertEqual(200, maps:get(status, R4)),
    ?assertEqual(<<"Ada Lovelace">>, maps:get(<<"result">>, maps:get(json, R4))).
