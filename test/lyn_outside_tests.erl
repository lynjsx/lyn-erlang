-module(lyn_outside_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").
-compile(nowarn_update_literal).
-export([with_http/2, asked/0]).

%% What the app says to other servers, and what it makes of their answers: an S3 bucket, a sign-in provider, another
%% Lyn service, Redis, Mercure. The other side is a small server in this test, which writes down what it was asked.

%% `Answer(#{method, path, headers, body})` gives `{Status, Body}` (or `close`)
with_http(Answer, Fun) ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}, {packet, http_bin}, {reuseaddr, true}]),
    {ok, Port} = inet:port(L),
    Me = self(),
    Server = spawn(fun() -> http_accept(L, Answer, Me) end),
    Gone = monitor(process, Server),
    ok = gen_tcp:controlling_process(L, Server),
    try Fun(<<"http://127.0.0.1:", (integer_to_binary(Port))/binary>>)
    after
        exit(Server, kill),
        receive {'DOWN', Gone, _, _, _} -> ok end,
        forget_asked()
    end.

http_accept(L, Answer, Me) ->
    {ok, S} = gen_tcp:accept(L),
    {ok, {http_request, Method, {abs_path, Path}, _}} = gen_tcp:recv(S, 0, 5000),
    Headers = http_headers(S, #{}),
    ok = inet:setopts(S, [{packet, raw}]),
    Body = case binary_to_integer(maps:get(<<"content-length">>, Headers, <<"0">>)) of
        0 -> <<>>;
        N -> {ok, B} = gen_tcp:recv(S, N, 5000), B
    end,
    Asked = #{method => case is_atom(Method) of true -> atom_to_binary(Method); false -> Method end, path => Path, headers => Headers, body => Body},
    case Answer(Asked) of
        close -> ok;
        {Status, Text} ->
            ok = gen_tcp:send(S, [<<"HTTP/1.1 ">>, integer_to_binary(Status), <<" X\r\nconnection: close\r\ncontent-length: ">>, integer_to_binary(iolist_size(Text)), <<"\r\n\r\n">>, Text])
    end,
    gen_tcp:close(S),
    Me ! {asked, Asked},
    http_accept(L, Answer, Me).

http_headers(S, Acc) ->
    case gen_tcp:recv(S, 0, 5000) of
        {ok, {http_header, _, K, _, V}} -> http_headers(S, Acc#{lyn_bytes:lowercase(case is_atom(K) of true -> atom_to_binary(K); false -> K end) => V});
        {ok, http_eoh} -> Acc
    end.

forget_asked() -> receive {asked, _} -> forget_asked() after 0 -> ok end.

asked() -> receive {asked, A} -> A after 5000 -> error(nothing_asked) end.

%% ---------------------------------------------------------------------------------------------
%% Files

local_files_test() ->
    Dir = lyn_test:tmp_dir("files é"),
    Cfg = #lyn_config{root = unicode:characters_to_binary(Dir), storage_dir = <<"storage">>, secret = <<"0123456789abcdef0123456789abcdef">>},
    try
        ?assertEqual({ok, <<"a/ž.txt"/utf8>>}, lyn_storage:put(<<"/../a/./ž.txt"/utf8>>, <<"x">>, Cfg)),
        ?assertEqual({ok, <<"x">>}, file:read_file(filename:join([Dir, "storage", "a", [$ž, ".txt"]]))),
        ?assertEqual({true, false}, {lyn_storage:exists("a/ž.txt", Cfg), lyn_storage:exists(<<"a">>, Cfg)}),
        %% What was sent, under a name of its own
        Upload = #lyn_upload{filename = <<"me.png">>, content_type = <<"image/png">>, size = 3, data = <<"png">>},
        {ok, K1} = lyn_storage:put_upload(<<"../faces">>, Upload, Cfg),
        {ok, K2} = lyn_storage:put_upload(<<"../faces">>, Upload, Cfg),
        ?assertNotEqual(K1, K2),
        ?assertEqual(match, re:run(K1, <<"^faces/[0-9a-f]{16}_me\\.png$">>, [{capture, none}])),
        ?assertEqual(ok, lyn_storage:delete(K1, Cfg)),
        ?assertEqual([{error, enoent}, {ok, <<"png">>}], [lyn_storage:get(K, Cfg) || K <- [K1, K2]]),
        %% A link that leads out of the folder: neither read, written nor deleted
        ok = file:write_file(filename:join(Dir, "secret.txt"), <<"s">>),
        ok = file:make_symlink(Dir, filename:join([Dir, "storage", "out"])),
        ?assertEqual({error, outside_storage}, lyn_storage:get(<<"out/secret.txt">>, Cfg)),
        ?assertEqual({error, outside_storage}, lyn_storage:put(<<"out/secret.txt">>, <<"changed">>, Cfg)),
        ?assertEqual({error, outside_storage}, lyn_storage:delete(<<"out/secret.txt">>, Cfg)),
        ?assertEqual(false, lyn_storage:exists(<<"out/secret.txt">>, Cfg)),
        ?assertEqual({ok, <<"s">>}, file:read_file(filename:join(Dir, "secret.txt"))),
        ?assertEqual({error, enoent}, lyn_storage:get(<<"..">>, Cfg)),
        %% Signed addresses
        Get = fun(Url) -> [Key, Q] = binary:split(binary:part(Url, 12, byte_size(Url) - 12), <<"?">>),
                          lyn_storage:handle_signed_download(uri_string:percent_decode(Key), #lyn_req{query = maps:from_list(uri_string:dissect_query(Q))}, Cfg) end,
        Url = lyn_storage:signed_url(<<"a/ž.txt"/utf8>>, 60, Cfg),
        ?assertMatch(#lyn_res{status = 200, body = <<"x">>, headers = #{<<"content-type">> := <<"application/octet-stream">>, <<"content-disposition">> := <<"attachment", _/binary>>,
                                                                        <<"content-security-policy">> := <<"default-src 'none'; sandbox">>}}, Get(Url)),
        ?assertMatch(#lyn_res{status = 403}, Get(lyn_storage:signed_url(<<"a/ž.txt"/utf8>>, -1, Cfg))),
        ?assertMatch(#lyn_res{status = 403}, Get(binary:replace(Url, <<"files/a/">>, <<"files/b/">>))),
        ?assertMatch(#lyn_res{status = 403}, Get(<<"/_lyn/files/a?expires=soon&sig=">>)),
        ?assertMatch(#lyn_res{status = 404}, Get(lyn_storage:signed_url(<<"no.txt">>, 60, Cfg))),
        [begin
             {ok, _} = lyn_storage:put(<<"f">>, Bytes, Cfg),
             #lyn_res{headers = H} = Get(lyn_storage:signed_url(<<"f">>, 60, Cfg)),
             ?assertEqual({Type, Show}, {maps:get(<<"content-type">>, H), hd(binary:split(maps:get(<<"content-disposition">>, H), <<";">>))})
         end || {Bytes, Type, Show} <- [{<<"GIF89a">>, <<"image/gif">>, <<"inline">>}, {<<"%PDF-1.7">>, <<"application/pdf">>, <<"attachment">>},
                                        {<<"<svg onload=alert(1)>">>, <<"application/octet-stream">>, <<"attachment">>}]]
    after file:del_dir_r(Dir) end.

%% The bucket checks the signature as S3 does: from what it was sent, with the secret key it has too
signature_holds(#{method := M, path := Path, headers := H, body := Body}, Secret) ->
    #{<<"host">> := Host, <<"x-amz-date">> := <<Day:8/binary, _/binary>> = Date, <<"x-amz-content-sha256">> := Hash, <<"authorization">> := Auth} = H,
    Hex = fun(B) -> binary:encode_hex(B, lowercase) end,
    Mac = fun(K, D) -> crypto:mac(hmac, sha256, K, D) end,
    Scope = <<Day/binary, "/eu-1/s3/aws4_request">>,
    Canonical = [M, "\n", Path, "\n\nhost:", Host, "\nx-amz-content-sha256:", Hash, "\nx-amz-date:", Date, "\n\nhost;x-amz-content-sha256;x-amz-date\n", Hash],
    Key = Mac(Mac(Mac(Mac(<<"AWS4", Secret/binary>>, Day), <<"eu-1">>), <<"s3">>), <<"aws4_request">>),
    Sig = Hex(Mac(Key, ["AWS4-HMAC-SHA256\n", Date, "\n", Scope, "\n", Hex(crypto:hash(sha256, Canonical))])),
    Hash =:= Hex(crypto:hash(sha256, Body)) andalso
        Auth =:= <<"AWS4-HMAC-SHA256 Credential=AK/", Scope/binary, ", SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=", Sig/binary>>.

bucket_test() ->
    Files = ets:new(files, [public]),
    Answer = fun(#{method := M, path := P} = Asked) ->
        case {signature_holds(Asked, <<"SK">>), M} of
            {false, _} -> {403, <<"SignatureDoesNotMatch">>};
            {_, <<"PUT">>} -> ets:insert(Files, {P, maps:get(body, Asked)}), {200, <<>>};
            {_, <<"DELETE">>} -> ets:delete(Files, P), {204, <<>>};
            _ -> case ets:lookup(Files, P) of [{_, B}] -> {200, B}; [] -> {404, <<"NoSuchKey">>} end
        end
    end,
    with_http(Answer, fun(Base) ->
        Cfg = fun(Secret, Driver) -> #lyn_config{storage = #{<<"driver">> => Driver, <<"endpoint">> => <<Base/binary, "/">>, <<"bucket">> => <<"b">>, <<"region">> => <<"eu-1">>,
                                                             <<"access_key">> => <<"AK">>, <<"secret_key">> => Secret}} end,
        [begin
             C = Cfg(<<"SK">>, D),
             ?assertEqual({ok, <<"a b/ž.txt"/utf8>>}, lyn_storage:put(<<"a b/ž.txt"/utf8>>, <<"hello">>, C)),
             ?assertMatch(#{path := <<"/b/a%20b/%C5%BE.txt">>}, asked()),
             ?assertEqual({ok, <<"hello">>}, lyn_storage:get(<<"a b/ž.txt"/utf8>>, C)),
             ?assertEqual([true, false], [lyn_storage:exists(K, C) || K <- [<<"a b/ž.txt"/utf8>>, <<"c">>]]),
             ?assertEqual(ok, lyn_storage:delete(<<"a b/ž.txt"/utf8>>, C)),
             ?assertMatch({error, {ok, #{status := 404}}}, lyn_storage:get(<<"a b/ž.txt"/utf8>>, C))
         end || D <- [<<"s3">>, <<"r2">>, <<"minio">>]],
        %% The bucket says no: that is an error, and nothing was kept
        ?assertMatch({error, {ok, #{status := 403}}}, lyn_storage:put(<<"k">>, <<"v">>, Cfg(<<"other">>, <<"s3">>))),
        ?assertEqual([], ets:tab2list(Files))
    end).

%% ---------------------------------------------------------------------------------------------
%% Signing in with a provider

with_app(Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    try lyn_db:close() catch _:_ -> ok end,
    Dir = lyn_test:tmp_dir("outside"),
    ok = filelib:ensure_dir(filename:join([Dir, "ui", "pages", "x"])),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"name\": \"Outside\"}">>),
    ok = file:write_file(filename:join([Dir, "ui", "pages", "index.lyne"]), <<"-module(outside_index).\n-page(\"/\").\nindex() -> <p>hi</p>.\n\n-service(\"billing\").\ntwice(N) -> N * 2.\n">>),
    #{project := #{config := Cfg}} = Client = lyn_test:new(Dir),
    lyn_state:put_req(config, Cfg),
    try Fun(Client, Cfg)
    after
        lyn_state:delete_global(oauth, callback_handler),
        lyn_state:clear_req(),
        file:del_dir_r(Dir)
    end.

oauth_test() ->
    with_app(fun(_, Cfg0) ->
        Token = {200, <<"{\"access_token\": \"tok\", \"token_type\": \"bearer\"}">>},
        Me = {200, <<"{\"id\": 7, \"login\": \"ann\", \"name\": \"Ann \\u00e9\", \"email\": \"public@example.test\", \"roles\": [\"admin\"]}">>},
        Emails = {200, <<"[{\"email\": \"old@example.test\", \"primary\": false, \"verified\": true}, {\"email\": \"Ann@Example.test\", \"primary\": true, \"verified\": true}]">>},
        Try = fun(Answers) ->
            with_http(fun(#{path := P}) -> maps:get(P, Answers, {404, <<"{}">>}) end, fun(Base) ->
                At = fun(P) -> <<Base/binary, P/binary>> end,
                Conf = #{<<"client_id">> => <<"cid">>, <<"client_secret">> => <<"cs é"/utf8>>, <<"redirect_uri">> => <<"https://app.test/é"/utf8>>,
                         token_url => At(<<"/token">>), userinfo_url => At(<<"/me">>), emails_url => At(<<"/emails">>), auth_url => At(<<"/auth">>), <<"allow_private">> => <<"true">>},
                Cfg = Cfg0#lyn_config{oauth = #{<<"github">> => Conf}},
                #lyn_res{status = 302, headers = #{<<"location">> := To}} = lyn_oauth:handle(<<"github/redirect">>, #lyn_req{}, Cfg),
                Q = maps:from_list(uri_string:dissect_query(maps:get(query, uri_string:parse(To)))),
                ?assertMatch(#{<<"redirect_uri">> := <<"https://app.test/é"/utf8>>, <<"client_id">> := <<"cid">>, <<"code_challenge_method">> := <<"S256">>, <<"state">> := _}, Q),
                Verifier = lyn_auth:session_get(<<"_oauth_verifier_github">>),
                ?assertEqual(maps:get(<<"code_challenge">>, Q), base64:encode(crypto:hash(sha256, Verifier), #{mode => urlsafe, padding => false})),
                Res = lyn_oauth:handle(<<"github/callback">>, #lyn_req{query = #{<<"code">> => <<"c&1">>, <<"state">> => maps:get(<<"state">>, Q)}}, Cfg),
                {Res, asked(), Verifier}
            end)
        end,
        Good = #{<<"/token">> => Token, <<"/me">> => Me, <<"/emails">> => Emails},
        {Res, #{method := <<"POST">>, path := <<"/token">>, body := Form}, Verifier} = Try(Good),
        ?assertMatch(#lyn_res{status = 302, headers = #{<<"location">> := <<"/">>}}, Res),
        ?assertMatch(#{<<"grant_type">> := <<"authorization_code">>, <<"code">> := <<"c&1">>, <<"client_secret">> := <<"cs é"/utf8>>, <<"code_verifier">> := Verifier}, maps:from_list(uri_string:dissect_query(Form))),
        %% The address that the provider checked, not the public one; and nothing about roles
        ?assertEqual(#{<<"id">> => <<"github:7">>, <<"provider">> => <<"github">>, <<"name">> => <<"Ann é"/utf8>>, <<"avatar">> => <<>>, <<"email">> => <<"ann@example.test">>}, lyn_auth:user()),
        %% The app's own handler
        lyn_oauth:set_callback_handler(fun(P, #{user := #{<<"id">> := Id}, token := #{<<"access_token">> := T}}) -> lyn_response:text([P, " ", Id, " ", T]) end),
        ?assertMatch({#lyn_res{body = _}, _, _}, Try(Good)),
        {#lyn_res{body = Said}, _, _} = Try(Good),
        ?assertEqual(<<"github github:7 tok">>, iolist_to_binary(Said)),
        lyn_state:delete_global(oauth, callback_handler),
        lyn_auth:logout(),
        %% The provider says no, says something else, or nothing: nobody is signed in
        [begin
             {R, _, _} = Try(maps:merge(Good, Other)),
             ?assertMatch({_, #lyn_res{status = 502}}, {Other, R}),
             ?assertEqual(nomatch, binary:match(iolist_to_binary(R#lyn_res.body), <<"tok">>)),
             ?assertEqual(undefined, lyn_auth:user())
         end || Other <- [#{<<"/token">> => {401, <<"{\"error\": \"tok\"}">>}}, #{<<"/token">> => {200, <<"{\"error\": \"bad_code\"}">>}}, #{<<"/token">> => {200, <<"<html>">>}},
                          #{<<"/token">> => close}, #{<<"/me">> => {500, <<>>}}, #{<<"/me">> => {200, <<"[1]">>}}, #{<<"/me">> => {200, <<"{\"login\": \"ann\"}">>}}]],
        %% The emails can't be read: signed in, without one
        {#lyn_res{status = 302}, _, _} = Try(Good#{<<"/emails">> => {403, <<"{}">>}}),
        ?assertNot(maps:is_key(<<"email">>, lyn_auth:user())),
        ?assertEqual([404, 404, 404], [(lyn_oauth:handle(P, #lyn_req{}, Cfg0))#lyn_res.status || P <- [<<"nope/redirect">>, <<"nope/callback">>, <<"github">>]])
    end).

providers_test() ->
    [begin
         #{auth_url := A, token_url := T, userinfo_url := U, scope := <<_/binary>>} = lyn_oauth:provider_defaults(P),
         [?assertMatch(<<"https://", _/binary>>, X) || X <- [A, T, U]]
     end || P <- [<<"google">>, <<"github">>, <<"discord">>, <<"microsoft">>]],
    ?assertEqual(#{}, lyn_oauth:provider_defaults(<<"own">>)),
    Mail = fun(P, I) -> maps:get(<<"email">>, lyn_oauth:profile(P, I#{<<"id">> => <<"1">>, <<"email">> => <<"A@b.test">>}), none) end,
    ?assertEqual([<<"a@b.test">>, none, none, none, none, <<"a@b.test">>],
                 [Mail(P, I) || {P, I} <- [{<<"discord">>, #{<<"verified">> => true}}, {<<"discord">>, #{<<"verified">> => <<"true">>}}, {<<"discord">>, #{}}, {<<"github">>, #{}},
                                           {<<"own">>, #{<<"email_verified">> => 1}}, {<<"own">>, #{<<"email_verified">> => true}}]]).

%% ---------------------------------------------------------------------------------------------
%% Other services

services_test_() ->
    {timeout, 60, fun() ->
        with_app(fun(_, Cfg0) ->
            Saved = lyn_state:list_global(services),
            [lyn_state:delete_global(services, N) || {N, _} <- Saved],
            Key = lyn_config:service_key(Cfg0),
            try
                %% Two services of this project, each on a port of its own
                Cfg = Cfg0#lyn_config{host = <<"127.0.0.1">>, services = #{<<"billing">> => #{}, <<"search">> => #{<<"port">> => 0}}},
                {ok, #{<<"billing">> := #{pid := P1, url := Url1}, <<"search">> := #{pid := P2, port := Port2}}} = lyn_service:start_all(Cfg),
                try
                    ?assert(is_integer(Port2) andalso Port2 > 0),
                    ?assertEqual({Url1, Url1}, {lyn_service:remote_url(billing), maps:get(<<"billing">>, lyn_service:all())}),
                    ?assertEqual({ok, 42}, lyn_service:call("billing", <<"outside_index:twice">>, [21], #{<<"id">> => 1})),
                    ?assertMatch({error, 404, _, _}, lyn_service:call(<<"billing">>, <<"outside_index:nothing">>, [], undefined)),
                    ?assertEqual({error, 502, <<"Unknown service">>, #{}}, lyn_service:call(<<"nope">>, <<"a:b">>, [], undefined))
                after
                    [begin unlink(P), lyn_http_server:stop(P) end || P <- [P1, P2]]
                end,
                %% One with an address elsewhere (192.0.2.7 is nobody's) isn't started here; one with an address of this
                %% computer is, on its `port` or the address's own
                [lyn_state:delete_global(services, N) || {N, _} <- lyn_state:list_global(services)],
                Free = fun() -> {ok, S} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]), {ok, N} = inet:port(S), ok = gen_tcp:close(S), N end,
                {Port3, Port4} = {Free(), Free()},
                Far = <<"http://192.0.2.7:9001">>,
                {ok, Some} = lyn_service:start_all(Cfg#lyn_config{services = #{
                    <<"far">> => #{<<"url">> => Far, <<"port">> => Port3}, <<"far2">> => Far,
                    <<"near">> => #{<<"url">> => <<"http://localhost:1">>, <<"port">> => Port3},
                    <<"near2">> => #{<<"url">> => <<"http://127.0.0.1:", (integer_to_binary(Port4))/binary, "/">>}}}),
                [begin unlink(P), lyn_http_server:stop(P) end || #{pid := P} <- maps:values(Some)],
                ?assertEqual(#{<<"near">> => Port3, <<"near2">> => Port4}, maps:map(fun(_, #{port := P}) -> P end, Some)),
                ?assertEqual([<<"near">>, <<"near2">>], lists:sort([N || {N, _} <- lyn_state:list_global(services)])),
                %% What the other side answers: a result, an error of its own, or nothing that a service says
                Said = fun(Answer) ->
                    with_http(fun(_) -> Answer end, fun(Base) ->
                        lyn_service:register(<<"other">>, <<Base/binary, "/">>),
                        R = lyn_service:call(<<"other">>, <<"m:f">>, [<<"é"/utf8>>], #{<<"id">> => 7}),
                        {R, asked()}
                    end)
                end,
                {{ok, #{<<"a">> := 1}}, #{path := <<"/_lyn/rpc">>, body := Body, headers := H}} = Said({200, <<"{\"ok\": true, \"result\": {\"a\": 1}}">>}),
                ?assertEqual({ok, #{<<"fn">> => <<"m:f">>, <<"args">> => [<<"é"/utf8>>]}}, lyn_json:decode_safe(Body)),
                ?assertMatch({ok, #lyn_req{user = #{<<"id">> := 7}}},
                             lyn_service:verify_request(#lyn_req{path = <<"/_lyn/rpc">>, body = Body, headers = H}, Cfg#lyn_config{service_secret = Key})),
                ?assertMatch({{error, 422, <<"Too much">>, #{<<"n">> := [_]}}, _}, Said({422, <<"{\"ok\": false, \"error\": \"Too much\", \"errors\": {\"n\": [\"x\"]}}">>})),
                [?assertMatch({_, {{error, 502, <<"Service call failed">>, _}, _}}, {A, Said(A)})
                 || A <- [{200, <<"<html>">>}, {200, <<"{\"ok\": false}">>}, {500, <<"{\"error\": 5}">>}, {302, <<"{\"ok\": true, \"result\": 1}">>}, close]],
                %% A function that is another service's is called there
                lyn_service:register(<<"gone">>, <<"http://127.0.0.1:1">>),
                ?assertEqual({error, 502, <<"Service call failed">>, #{}}, lyn_service:call(<<"gone">>, <<"m:f">>, [], undefined))
            after
                [lyn_state:delete_global(services, N) || {N, _} <- lyn_state:list_global(services)],
                [lyn_state:put_global(services, N, U) || {N, U} <- Saved]
            end
        end)
    end}.

%% Signed for somebody else, too old, twice, or with a user that isn't one
service_signature_test() ->
    with_app(fun(_, Cfg0) ->
        Key = lyn_config:service_key(Cfg0),
        Ask = fun(H, Body) -> lyn_service:verify_request(#lyn_req{path = <<"/_lyn/rpc">>, body = Body, headers = H}, Cfg0) end,
        Sign = fun(User) -> lyn_service:sign(<<"billing">>, <<"/_lyn/rpc">>, User, <<"{}">>, Key) end,
        ?assertEqual(none, Ask(#{}, <<"{}">>)),
        H = Sign(#{<<"id">> => 1}),
        ?assertMatch({ok, #lyn_req{user = #{<<"id">> := 1}}}, Ask(H, <<"{}">>)),
        ?assertEqual(invalid, Ask(H, <<"{}">>)),
        ?assertMatch({ok, #lyn_req{user = undefined}}, Ask(Sign(nobody), <<"{}">>)),
        [?assertEqual({K, invalid}, {K, Ask((Sign(undefined))#{K => V}, <<"{}">>)}) || {K, V} <- [
            {<<"x-lyn-service-ts">>, <<"soon">>}, {<<"x-lyn-service-ts">>, <<"1">>}, {<<"x-lyn-service-nonce">>, <<"short">>}, {<<"x-lyn-service">>, <<>>},
            {<<"x-lyn-service">>, <<"other">>}, {<<"x-lyn-service-user">>, base64:encode(<<"{\"id\":1,\"role\":\"admin\"}">>)}, {<<"x-lyn-service-sig">>, <<"00">>}]],
        ?assertEqual(invalid, Ask(Sign(undefined), <<"{\"fn\": \"other\"}">>)),
        %% Production without a key for services: no signature is good, and none is made
        Prod = Cfg0#lyn_config{env = <<"prod">>, secret = <<"0123456789abcdef0123456789abcdef">>, service_secret = <<>>},
        ?assertEqual(invalid, lyn_service:verify_request(#lyn_req{path = <<"/_lyn/rpc">>, body = <<"{}">>, headers = Sign(undefined)}, Prod))
    end).

%% ---------------------------------------------------------------------------------------------
%% Redis (a server that knows GET, SET, DEL and FLUSHDB, and sends its answers in small pieces)

redis(Fun) -> redis(<<"redis://127.0.0.1:">>, <<>>, fun(S) -> {gen_tcp, S} end, Fun).

redis(Before, After, Speak, Fun) ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}, {nodelay, true}, {backlog, 100}]),
    {ok, Port} = inet:port(L),
    Tab = ets:new(redis, [public]),
    Server = spawn(fun() -> redis_accept(L, Speak, Tab) end),
    ok = gen_tcp:controlling_process(L, Server),
    lyn_cache:use_driver({redis, <<Before/binary, (integer_to_binary(Port))/binary, After/binary>>}),
    try Fun(Tab) after exit(Server, kill), lyn_state:delete_global(cache, driver) end.

redis_accept(L, Speak, Tab) ->
    {ok, S} = gen_tcp:accept(L),
    case Speak(S) of
        none -> gen_tcp:close(S);
        Conn -> redis_answer(Conn, <<"0">>, Tab)
    end,
    redis_accept(L, Speak, Tab).

%% (the keys of another database than 0 are {Number, Key})
redis_answer({Mod, S} = Conn, Db, Tab) ->
    case redis_args(Conn) of
        closed -> Mod:close(S);
        [<<"AUTH">> | Login] ->
            ets:insert(Tab, {login, Login, []}),
            ok = Mod:send(S, <<"+OK\r\n">>),
            redis_answer(Conn, Db, Tab);
        [<<"SELECT">>, N] when N =:= <<"99">> -> ok = Mod:send(S, <<"-ERR DB index is out of range\r\n">>), redis_answer(Conn, Db, Tab);
        [<<"SELECT">>, N] -> ok = Mod:send(S, <<"+OK\r\n">>), redis_answer(Conn, N, Tab);
        Args ->
            redis_answer(Conn, fun(K) -> case Db of <<"0">> -> K; _ -> {Db, K} end end, Tab, Args),
            redis_answer(Conn, Db, Tab)
    end.

redis_answer({Mod, S}, At, Tab, Args) ->
    Bulk = fun(B) -> [<<"$">>, integer_to_binary(byte_size(B)), <<"\r\n">>, B, <<"\r\n">>] end,
    Answer = iolist_to_binary(case Args of
        [<<"PING">>] -> <<"+PONG\r\n">>;
        [<<"GET">>, <<"broken">>] -> <<"$abc">>;
        [<<"GET">>, <<"half">>] -> <<"$10\r\nabc">>;
        [<<"GET">>, <<"no">>] -> <<"-ERR no such luck\r\n">>;
        [<<"GET">>, <<"number">>] -> <<":7\r\n">>;
        [<<"GET">>, K] -> case ets:lookup(Tab, At(K)) of [{_, V, _}] -> Bulk(V); [] -> <<"$-1\r\n">> end;
        [<<"SET">>, K, V, <<"EX">>, Ex, <<"NX">>] -> ets:insert_new(Tab, {At(K), V, [<<"EX">>, Ex]}), <<"+OK\r\n">>;
        [<<"SET">>, K, V | More] -> ets:insert(Tab, {At(K), V, More}), <<"+OK\r\n">>;
        [<<"INCRBY">>, K, By] ->
            [{_, V, Kept}] = ets:lookup(Tab, At(K)),
            try integer_to_binary(binary_to_integer(V) + binary_to_integer(By)) of
                N -> ets:insert(Tab, {At(K), N, Kept}), [$:, N, <<"\r\n">>]
            catch error:badarg -> <<"-ERR value is not an integer or out of range\r\n">>
            end;
        [<<"DEL">>, K] -> ets:delete(Tab, At(K)), <<":1\r\n">>;
        [<<"FLUSHDB">>] -> [ets:delete(Tab, K) || {K, _, _} <- ets:tab2list(Tab), is_tuple(K) =/= is_binary(At(<<>>))], <<"+OK\r\n">>
    end),
    <<A:(byte_size(Answer) div 2)/binary, B/binary>> = Answer,
    _ = Mod:send(S, A),
    timer:sleep(5),
    _ = Mod:send(S, B).

redis_args({Mod, S}) ->
    Line = fun F(Acc) -> case Mod:recv(S, 1, 5000) of {ok, <<"\n">>} -> binary:part(Acc, 0, byte_size(Acc) - 1); {ok, C} -> F(<<Acc/binary, C/binary>>); _ -> closed end end,
    case Line(<<>>) of
        <<"*", N/binary>> ->
            [begin
                 <<"$", Digits/binary>> = Line(<<>>),
                 Size = binary_to_integer(Digits),
                 {ok, <<V:Size/binary, "\r\n">>} = Mod:recv(S, Size + 2, 5000),
                 V
             end || _ <- lists:seq(1, binary_to_integer(N))];
        _ -> closed
    end.

%% `/2` is a database of its own: nothing of another one is read, written or cleared
redis_database_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    redis(<<"redis://127.0.0.1:">>, <<"/2">>, fun(S) -> {gen_tcp, S} end, fun(Tab) ->
        ets:insert(Tab, {<<"k">>, <<"\"another app's\"">>, []}),
        ?assertEqual(none, lyn_cache:get(<<"k">>, none)),
        ok = lyn_cache:put(<<"k">>, 1, infinity),
        ?assertEqual({1, 3}, {lyn_cache:get(<<"k">>), lyn_cache:increment(<<"k">>, 2)}),
        ok = lyn_cache:flush(),
        ?assertEqual([{<<"k">>, <<"\"another app's\"">>, []}], ets:tab2list(Tab)),
        %% One that the server doesn't have: the command isn't sent to database 0 instead
        {redis, Url} = lyn_state:get_global(cache, driver),
        lyn_cache:use_driver({redis, <<Url/binary, "?">>}),
        ?assertEqual(ok, lyn_cache:try_flush()),
        lyn_cache:use_driver({redis, binary:replace(Url, <<"/2">>, <<"/99">>)}),
        ?assertEqual({error, <<"ERR DB index is out of range">>}, lyn_cache:try_flush()),
        [begin
             lyn_cache:use_driver({redis, binary:replace(Url, <<"/2">>, Bad)}),
             ?assertMatch({Bad, {error, <<"Not a Redis address", _/binary>>}}, {Bad, lyn_cache:try_flush()})
         end || Bad <- [<<"/name">>, <<"/2/3">>, <<"/-1">>, <<"/2x">>]],
        ?assertEqual([{<<"k">>, <<"\"another app's\"">>, []}], ets:tab2list(Tab))
    end).

%% rediss:// is TLS, with the server's certificate checked against its name: nothing is said to another one
redis_tls_test() ->
    {ok, _} = application:ensure_all_started([lyn, ssl]),
    Dir = lyn_test:tmp_dir("redis tls"),
    ok = filelib:ensure_path(Dir),
    {Tls, Ca} = lyn_hardening_tests:tls_files(Dir),
    Speak = fun(S) -> case ssl:handshake(S, Tls, 5000) of {ok, T} -> {ssl, T}; _ -> none end end,
    Named = <<"?cacertfile=", (uri_string:quote(list_to_binary(Ca)))/binary>>,
    try
        redis(<<"rediss://app:S3cr/et@localhost:">>, <<"/1", Named/binary>>, Speak, fun(Tab) ->
            ok = lyn_cache:put(<<"k">>, 1, infinity),
            ?assertEqual({1, [{login, [<<"app">>, <<"S3cr/et">>], []}, {{<<"1">>, <<"k">>}, <<"1">>, []}]}, {lyn_cache:get(<<"k">>), lists:sort(ets:tab2list(Tab))})
        end),
        [redis(Before, After, Speak, fun(Tab) ->
             {error, Why} = lyn_cache:try_flush(),
             ?assertMatch({_, {_, _}, []}, {Why, binary:match(Why, <<"can't be reached">>), ets:tab2list(Tab)})
         end) || {Before, After} <- [{<<"REDISS://app:S3cr/et@localhost:">>, <<>>}, {<<"rediss://app:S3cr/et@127.0.0.1:">>, Named}, {<<"rediss://app:S3cr/et@localhost:">>, <<"?cacertfile=/no/such.pem">>}]]
    after file:del_dir_r(Dir)
    end.

%% Eight at once lose nothing, in every store; a counter keeps the time it has, a new one has an hour
counters_test_() -> {timeout, 60, fun counters/0}.
counters() ->
    {ok, _} = application:ensure_all_started(lyn),
    Dir = lyn_test:tmp_dir("counters"),
    Count = fun(Times) ->
        Workers = [spawn_monitor(fun() -> [lyn_cache:increment(<<"n">>) || _ <- lists:seq(1, Times)] end) || _ <- lists:seq(1, 8)],
        [receive {'DOWN', R, process, P, Why} -> ?assertEqual(normal, Why) end || {P, R} <- Workers],
        lyn_cache:get(<<"n">>)
    end,
    Expires = fun() -> {ok, [#{<<"expiresAt">> := At}]} = lyn_cache:entries(10), At end,
    try
        [begin
             lyn_cache:use_driver(D),
             lyn_cache:flush(),
             ?assertEqual({D, 8 * Times}, {D, Count(Times)}),
             ?assert(abs(Expires() - erlang:system_time(second) - 3600) < 30),
             ok = lyn_cache:put(<<"n">>, 5, 60),
             ?assertEqual({D, 4}, {D, lyn_cache:increment(<<"n">>, -1)}),
             ?assert(abs(Expires() - erlang:system_time(second) - 60) < 30),
             ok = lyn_cache:put(<<"n">>, 5, infinity),
             ?assertEqual({D, 7, null}, {D, lyn_cache:increment(<<"n">>, 2), Expires()}),
             ok = lyn_cache:put(<<"n">>, 5, -1),
             ?assertEqual({D, 1}, {D, lyn_cache:increment(<<"n">>)}),
             ok = lyn_cache:put(<<"n">>, <<"text">>, 60),
             ?assertEqual({D, 3}, {D, lyn_cache:increment(<<"n">>, 3)})
         end || {D, Times} <- [{ets, 1000}, {{file, Dir}, 60}]],
        %% A lock that its process never gave back holds nobody up for long; a folder that can't be used is the caller's error
        Lock = filename:join(Dir, binary_to_list(binary:encode_hex(crypto:hash(sha256, <<"n">>), lowercase)) ++ ".cache.lock"),
        ok = file:write_file(Lock, <<>>),
        ?assertEqual(4, lyn_cache:increment(<<"n">>)),
        ?assertEqual([], filelib:wildcard(filename:join(Dir, "*.lock"))),
        %% Another program of the app is counting: this one waits for it
        ok = file:write_file(Lock, <<>>),
        Me = self(),
        spawn(fun() -> Me ! {counted, lyn_cache:increment(<<"n">>, 10)} end),
        ?assertEqual(waits, receive {counted, _} -> counted after 300 -> waits end),
        ok = lyn_cache:put(<<"n">>, 20, 60),
        ok = file:delete(Lock),
        ?assertEqual(30, receive {counted, N30} -> N30 after 10000 -> timeout end),
        %% A file that is no counter any more counts as none
        ok = file:write_file(filename:rootname(Lock), <<"broken">>),
        ?assertEqual(1, lyn_cache:increment(<<"n">>)),
        ok = lyn_cache:put(<<"n">>, 4, 60),
        ok = file:write_file(filename:join(Dir, "a file"), <<>>),
        lyn_cache:use_driver({file, filename:join([Dir, "a file", "cache"])}),
        ?assertError(_, lyn_cache:increment(<<"n">>)),
        lyn_cache:use_driver({file, Dir}),
        ?assertEqual(5, lyn_cache:increment(<<"n">>)),
        redis(fun(Tab) ->
            ?assertEqual(80, Count(10)),
            ?assertMatch([{_, _, [<<"EX">>, <<"3600">>]}], ets:lookup(Tab, <<"n">>)),
            ok = lyn_cache:put(<<"n">>, 5, 60),
            ?assertEqual({4, [{<<"n">>, <<"4">>, [<<"EX">>, <<"60">>]}]}, {lyn_cache:increment(<<"n">>, -1), ets:lookup(Tab, <<"n">>)}),
            ok = lyn_cache:put(<<"n">>, <<"text">>, infinity),
            ?assertEqual({3, 3}, {lyn_cache:increment(<<"n">>, 3), lyn_cache:get(<<"n">>)})
        end),
        %% (nobody there: an empty cache)
        lyn_cache:use_driver({redis, <<"redis://127.0.0.1:1">>}),
        ?assertEqual(2, lyn_cache:increment(<<"n">>, 2))
    after
        lyn_state:delete_global(cache, driver),
        lyn_cache:flush(),
        file:del_dir_r(Dir)
    end.

%% The user and password of the address go to the server, whatever they are made of, and into no message
redis_login_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    redis(fun(Tab) ->
        {redis, <<"redis://", Place/binary>>} = lyn_state:get_global(cache, driver),
        [begin
             ets:delete_all_objects(Tab),
             lyn_cache:use_driver({redis, <<Scheme/binary, Who/binary, "@", Place/binary, After/binary>>}),
             ok = lyn_cache:put(<<"k">>, 1, infinity),
             ?assertEqual({Who, 1, [{login, Login, []}]}, {Who, lyn_cache:get(<<"k">>), ets:lookup(Tab, login)})
         end || {Who, Login} <- [{<<"app:S3cr/et@1">>, [<<"app">>, <<"S3cr/et@1">>]}, {<<":only%40pass">>, [<<"only@pass">>]}, {<<"alone">>, [<<"alone">>]},
                                 {<<"%C3%A9:a:b">>, [<<"é"/utf8>>, <<"a:b">>]}], {Scheme, After} <- [{<<"redis://">>, <<>>}, {<<"REDIS://">>, <<"/0?x=y">>}]]
    end),
    %% In Studio: an address that isn't one, and a server that doesn't answer
    Dir = lyn_test:tmp_dir("redis"),
    ok = filelib:ensure_dir(filename:join(Dir, "ui/pages/x")),
    ok = file:write_file(filename:join(Dir, "ui/pages/index.lyne"), <<"-page(\"/\").\nindex() -> <p>x</p>.\n">>),
    C = lyn_test:new(Dir),
    Opts = #{headers => #{<<"x-lyn-studio">> => <<"1">>}},
    {ok, L} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, Closed} = inet:port(L),
    gen_tcp:close(L),
    Cache = fun() -> maps:get(json, lyn_test:get(C, <<"/_lyn/studio/api/cache">>, Opts)) end,
    try
        redis(fun(_) -> ?assertMatch(#{<<"store">> := <<"RedisStore">>, <<"listed">> := false, <<"entries">> := [], <<"error">> := null}, Cache()) end),
        [begin
             lyn_cache:use_driver({redis, Url}),
             #{<<"listed">> := false, <<"error">> := Listing} = Cache(),
             ?assertEqual({Url, nomatch}, {Url, binary:match(Listing, <<"S3cr">>)}),
             [begin
                  ?assertEqual({Url, A, 500, nomatch}, {Url, A, maps:get(status, R), binary:match(maps:get(body, R), <<"S3cr">>)}),
                  ?assertMatch(#{<<"error">> := <<_, _/binary>>}, maps:get(json, R))
              end || {A, B} <- [{<<"cache/forget">>, #{<<"key">> => <<"k">>}}, {<<"cache/flush">>, #{}}],
                     R <- [lyn_test:post_json(C, <<"/_lyn/studio/api/", A/binary>>, B, Opts)]]
         end || Url <- [<<"redis://app:S3cr/et@1@:nowhere">>, <<"app:S3cr/et@1@">>, <<"redis://app:S3cr/et@1@127.0.0.1:", (integer_to_binary(Closed))/binary>>]]
    after
        lyn_state:delete_global(cache, driver),
        file:del_dir_r(Dir)
    end.

redis_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    redis(fun(Tab) ->
        ?assertEqual({<<"RedisStore">>, unlisted}, {lyn_cache:store(), lyn_cache:entries(10)}),
        %% (longer than what comes in one piece)
        Big = #{<<"t">> => binary:copy(<<"žluť "/utf8>>, 40000)},
        ok = lyn_cache:put(<<"a">>, Big, 60),
        ok = lyn_cache:put("b", [1, <<"x\r\ny">>], infinity),
        ?assertMatch([{<<"a">>, _, [<<"EX">>, <<"60">>]}, {<<"b">>, _, []}], lists:sort(ets:tab2list(Tab))),
        ?assertEqual({Big, [1, <<"x\r\ny">>], none}, {lyn_cache:get(<<"a">>), lyn_cache:get(b), lyn_cache:get(<<"c">>, none)}),
        %% Written there by something else, which doesn't write JSON
        ets:insert(Tab, {<<"raw">>, <<"plain {">>, []}),
        ?assertEqual(<<"plain {">>, lyn_cache:get(<<"raw">>)),
        %% Answers that aren't one: as if nothing were there
        ?assertEqual([none, none, none], [lyn_cache:get(K, none) || K <- [<<"broken">>, <<"half">>, <<"no">>]]),
        ?assertEqual([1, 3], [lyn_cache:increment(<<"n">>), lyn_cache:increment(<<"n">>, 2)]),
        ok = lyn_cache:forget(<<"a">>),
        ?assertEqual(undefined, lyn_cache:get(<<"a">>)),
        ok = lyn_cache:flush(),
        ?assertEqual([], ets:tab2list(Tab))
    end),
    %% Nobody there
    lyn_cache:use_driver({redis, <<"redis://127.0.0.1:1">>}),
    try ?assertEqual({none, ok}, {lyn_cache:get(<<"a">>, none), lyn_cache:put(<<"a">>, 1)}) after lyn_state:delete_global(cache, driver) end.

%% The stores that are here: what has run out is gone, and what isn't a cache file is left out
caches_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    Dir = lyn_test:tmp_dir("cache"),
    try
        [begin
             lyn_cache:use_driver(D),
             lyn_cache:flush(),
             ok = lyn_cache:put(<<"gone">>, 1, -5),
             ok = lyn_cache:put(<<"kept">>, #{a => 1}, infinity),
             ok = lyn_cache:put(count, <<"not a number">>, 60),
             ?assertEqual({D, none, #{a => 1}}, {D, lyn_cache:get(<<"gone">>, none), lyn_cache:get("kept")}),
             ?assertEqual({ok, [<<"count">>, <<"kept">>]}, case lyn_cache:entries(10) of {ok, Es} -> {ok, [K || #{<<"key">> := K} <- Es]} end),
             ?assertMatch({ok, [#{<<"key">> := <<"count">>, <<"bytes">> := B, <<"expiresAt">> := At}]} when is_integer(B) andalso is_integer(At), lyn_cache:entries(1)),
             ?assertEqual(1, lyn_cache:increment(count)),
             is_tuple(D) andalso ok =:= file:write_file(filename:join(Dir, "junk.cache"), <<"junk">>) andalso ?assertMatch({ok, [_, _]}, lyn_cache:entries(10)),
             ok = lyn_cache:flush(),
             ?assertEqual({ok, []}, lyn_cache:entries(10))
         end || D <- [ets, {file, Dir}]]
    after
        lyn_state:delete_global(cache, driver),
        file:del_dir_r(Dir)
    end,
    %% The sweeper takes what has run out, and nothing else
    lyn_cache:use_driver(ets),
    try
        ok = lyn_cache:put(<<"old">>, 1, -5),
        ok = lyn_cache:put(<<"new">>, 1, 60),
        whereis(lyn_cache) ! sweep,
        ok = gen_server:call(lyn_cache, anything),
        ?assertEqual({[], 1}, {ets:lookup(lyn_cache_tab, <<"old">>), lyn_cache:get(<<"new">>)}),
        lyn_cache:flush()
    after lyn_state:delete_global(cache, driver) end.

%% ---------------------------------------------------------------------------------------------
%% Mercure

mercure_test() ->
    with_app(fun(#{project := Project}, Cfg) ->
        with_http(fun(_) -> {200, <<>>} end, fun(Base) ->
            Before = lyn_project:current(),
            Set = fun(Jwt) -> lyn_state:put_global(project, current, Project#{config => Cfg#lyn_config{mercure_url = <<Base/binary, "/hub">>, mercure_jwt = Jwt}}) end,
            try
                Set(<<"jwt">>),
                N = lyn_live:publish(<<"orders:é"/utf8>>, #{<<"note">> => <<"žluť & more"/utf8>>}),
                ?assertEqual(N, lyn_live:latest_cursor()),
                #{path := <<"/hub">>, headers := H, body := Body} = asked(),
                ?assertMatch(#{<<"authorization">> := <<"Bearer jwt">>}, H),
                #{<<"topic">> := Topic, <<"data">> := Data} = maps:from_list(uri_string:dissect_query(Body)),
                ?assertEqual({<<"orders:é"/utf8>>, {ok, #{<<"note">> => <<"žluť & more"/utf8>>}}}, {Topic, lyn_json:decode_safe(Data)}),
                Set(undefined),
                lyn_live:publish(<<"a">>, 1),
                ?assertNot(maps:is_key(<<"authorization">>, maps:get(headers, asked())))
            after lyn_state:put_global(project, current, Before) end
        end)
    end).

%% ---------------------------------------------------------------------------------------------
%% Addresses that aren't asked

refused_addresses_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    [?assertEqual({U, {error, Why}}, {U, lyn_outbound:validate_url(U, false)}) || {U, Why} <- [
        {<<"http://127.0.0.1/">>, private_address}, {<<"http://[::1]/">>, private_address}, {<<"http://10.1.2.3/">>, private_address}, {<<"http://169.254.169.254/latest">>, private_address},
        {<<"http://100.64.0.1/">>, private_address}, {<<"http://[::ffff:10.0.0.1]/">>, private_address}, {<<"http://[2002:a00:1::]/">>, private_address},
        {<<"ftp://93.184.216.34/">>, unsupported_scheme}, {<<"http://a:b@93.184.216.34/">>, userinfo_in_url}, {<<"//x">>, invalid_url}, {<<"http://">>, invalid_url}, {<<"%zz">>, invalid_url},
        {<<"http://name.invalid/">>, unresolvable_host}]],
    ?assertEqual([ok, ok], [lyn_outbound:validate_url("http://93.184.216.34/x", false), lyn_outbound:validate_url(<<"http://127.0.0.1/">>, true)]),
    ?assertEqual({error, {ssrf_blocked, private_address}}, lyn_outbound:post(<<"http://127.0.0.1:1/">>, <<"x">>)),
    ?assertMatch({error, {invalid_header, [_]}}, lyn_outbound:request(get, <<"http://127.0.0.1:1/">>, #{<<"x">> => <<"a\r\nb: c">>}, <<>>, #{allow_private => true})),
    with_http(fun(#{headers := H}) -> {301, maps:get(<<"host">>, H)} end, fun(Base) ->
        %% (a redirect isn't followed: it could lead to an address that is refused)
        {ok, #{status := 301, body := Host}} = lyn_outbound:request(put, <<Base/binary, "/a#b">>, #{}, "text", #{allow_private => true, timeout => 3000}),
        ?assertEqual(<<"http://", Host/binary>>, Base),
        ?assertMatch(#{method := <<"PUT">>, path := <<"/a">>, body := <<"text">>, headers := #{<<"content-type">> := <<"application/octet-stream">>}}, asked())
    end).
