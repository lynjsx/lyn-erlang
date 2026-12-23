-module(lyn_hardening_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").
-include_lib("kernel/include/file.hrl").
-include("lyn.hrl").

-export([call/2, tls_files/1]).

%% One test per security rule (see SECURITY.md), against an app that has a function of every kind.

-define(SECRET, <<"0123456789abcdef0123456789abcdef">>).

%% ---------------------------------------------------------------------------------------------
%% The app

app_files() ->
    #{
        "lyn.json" => <<"{\"sources\": [\"ui\"], \"database\": \":memory:\", \"trustedProxies\": [\"10.0.0.1\"],",
            " \"limits\": {\"headerTimeout\": 1, \"maxConnections\": 3, \"maxBodyBytes\": 100000}}">>,
        "public/ok.txt" => <<"public file">>,
        "outside/s.txt" => <<"outside file">>,
        "ui/actions.lyne" => <<"
-module(hard_actions).

-rpc.
used(X) -> <<\"used:\", (lyn:to_bin(X))/binary>>.

-rpc.
uncalled(X) -> <<\"uncalled:\", (lyn:to_bin(X))/binary>>.

helper() -> <<\"helper\">>.

-admin(\"Wipe\").
wipe() -> <<\"wiped\">>.

-service(\"billing\").
charge(X) -> #{<<\"charged\">> => X, <<\"by\">> => lyn_auth:user()}.

-rpc.
-middleware(lyn_hardening_tests).
guarded() -> <<\"guarded ran\">>.

-route({post, \"/api/pay\"}).
pay(P) -> #{<<\"paid\">> => maps:get(<<\"to\">>, P, <<\"?\">>)}.

-rpc.
whoami() -> case lyn_auth:user() of undefined -> <<\"nobody\">>; #{<<\"id\">> := Id} = U -> #{<<\"id\">> => Id, <<\"role\">> => maps:get(<<\"role\">>, U, <<>>)} end.

-rpc.
-auth(true).
members() -> <<\"members only\">>.

-rpc.
-permission(<<\"reports.read\">>).
reports() -> <<\"reports\">>.
">>,
        "ui/page.lyne" => <<"
-module(hard_index).
-page(\"/\").
index() ->
    Out = state(<<>>),
    <main>
        <button onClick={fun() -> Out := hard_actions:used(1) end}>go</button>
        <button onClick={fun() -> Out := hard_actions:guarded() end}>guarded</button>
        <button onClick={fun() -> hard_actions:whoami() end}>who</button>
        <button onClick={fun() -> hard_actions:members() end}>members</button>
        <button onClick={fun() -> hard_actions:reports() end}>reports</button>
        <p>{Out}</p>
    </main>.
">>,
        "ui/live.lyne" => <<"
-module(hard_live).
-page(\"/live\").
index() ->
    News = live(<<\"news\">>, <<\"none\">>),
    <p>{News}</p>.
">>,
        "ui/secret.lyne" => <<"
-module(hard_secret).
-page(\"/secret\").
index() ->
    User = lyn_auth:user(),
    Staff = is_map(User) andalso maps:get(<<\"role\">>, User, <<>>) =:= <<\"staff\">>,
    Doc = #{<<\"title\">> => <<\"Public title\">>, <<\"notes\">> => <<\"CLASSIFIED\">>, <<\"unused\">> => <<\"NEVER-READ\">>},
    Open = state(false),
    <section>
        <button onClick={fun() -> Open := not Open end}>open</button>
        {case Staff of
            true -> <p>{case Open of true -> maps:get(<<\"notes\">>, Doc); false -> <<\"closed\">> end}</p>;
            false -> <p>{case Open of true -> maps:get(<<\"title\">>, Doc); false -> <<\"closed\">> end}</p>
        end}
    </section>.
">>
    }.

%% The middleware of guarded/0
call(_Req, _Next) -> lyn_response:text(<<"stopped by middleware">>, 403).

write(Dir, Files) ->
    maps:foreach(fun(F, Text) ->
        Path = filename:join(Dir, F),
        ok = filelib:ensure_dir(Path),
        ok = file:write_file(Path, Text)
    end, Files).

with_app(Fun) -> with_app(app_files(), Fun).
with_app(Files, Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    %% Not another test's database (a users table there would make the console ask for a sign-in)
    try lyn_db:close() catch _:_ -> ok end,
    Dir = lyn_test:tmp_dir("hard"),
    write(Dir, Files),
    try Fun(lyn_test:new(Dir), Dir)
    after
        lyn_state:delete_global(auth, user_loader),
        lyn_state:delete_global(oauth, callback_handler),
        lyn_state:clear_req(),
        file:del_dir_r(Dir)
    end.

with_server(Client, Change, Fun) ->
    #{project := #{config := Cfg} = Project} = Client,
    {ok, Pid, Port} = lyn_http_server:start_link(Project#{config => Change(Cfg#lyn_config{port = 0})}),
    unlink(Pid),
    try Fun(Port) after lyn_http_server:stop(Pid) end.

raw(Port, Bytes) ->
    {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    ok = gen_tcp:send(S, Bytes),
    Answer = read_all(S, <<>>),
    gen_tcp:close(S),
    Answer.

read_all(S, Acc) ->
    case gen_tcp:recv(S, 0, 5000) of
        {ok, B} -> read_all(S, <<Acc/binary, B/binary>>);
        {error, _} -> Acc
    end.

status(<<"HTTP/1.1 ", S:3/binary, _/binary>>) -> binary_to_integer(S);
status(_) -> closed.

%% A redirect's address goes out in ASCII: U+010A and U+012F have the low bytes of a line break and a slash. Over a real
%% connection, in every way to make one: a page, an endpoint, a header set by hand, the account of another site.
redirects_in_ascii_test() ->
    Files = #{
        "lyn.json" => <<"{}">>,
        "ui/pages/go.lyne" => <<"-page(\"/go\").\ngo() -> lyn_page:redirect(lyn_page:query_param(<<\"next\">>)).\n">>,
        "ui/routes.lyne" => <<"-module(ascii_routes).\n"
                              "-route({get, \"/plain\"}).\nplain(_) -> lyn_response:redirect(lyn_page:query_param(<<\"next\">>)).\n"
                              "-route({get, \"/hand\"}).\nhand(_) -> lyn_response:new(<<>>, 302, #{<<\"Location\">> => lyn_page:query_param(<<\"next\">>), \"x-name\" => [16#10A, 16#12F]}).\n"
                              "-route({get, \"/away\"}).\naway(_) -> lyn_response:redirect_external([\" https://other.example/\", 16#10D, \" b\"]).\n">>
    },
    with_app(Files, fun(C, _) ->
        with_server(C, fun(Cfg) -> Cfg end, fun(Port) ->
            Go = fun(Path) ->
                A = raw(Port, <<"GET ", Path/binary, " HTTP/1.1\r\nHost: x\r\n\r\n">>),
                [Head | _] = binary:split(A, <<"\r\n\r\n">>),
                {status(A), [V || L <- binary:split(Head, <<"\r\n">>, [global]), [N, V] <- [binary:split(L, <<": ">>)], string:lowercase(N) =:= <<"location">>], Head}
            end,
            [?assertMatch({P, N, {302, [Want], _}}, {P, N, Go(<<P/binary, "?next=", N/binary>>)})
             || P <- [<<"/go">>, <<"/plain">>, <<"/hand">>],
                {N, Want} <- [{<<"/%C4%AF/other.example">>, <<"/%C4%AF/other.example">>}, {<<"%C4%8D%C4%8A">>, <<"%C4%8D%C4%8A">>}, {<<"/a%20b?c=%25C4">>, <<"/a%20b?c=%C4">>}]],
            {302, _, Hand} = Go(<<"/hand?next=/">>),
            ?assertMatch({_, _}, binary:match(Hand, <<"x-name: ", 16#C4, 16#8A, 16#C4, 16#AF>>)),
            ?assertMatch({302, [<<"https://other.example/%C4%8D%20b">>], _}, Go(<<"/away">>)),
            %% Another site, however a browser would read it as one, and a second line
            [?assertMatch({N, {500, [], _}}, {N, Go(<<"/plain?next=", N/binary>>)})
             || N <- [<<"%20//other.example">>, <<"//other.example">>, <<"/%5Cother.example">>, <<"%09//other.example">>, <<"%01//other.example">>, <<"/a%0D%0Ax:%20y">>, <<"javascript:1">>]],
            ?assertMatch({500, [], _}, Go(<<"/hand?next=/a%0D%0Ax:%20y">>))
        end)
    end).

signed_in(Client, User) ->
    #{project := #{config := Cfg}} = Client,
    lyn_state:clear_req(),
    {Req, Meta} = lyn_auth:hydrate_request(lyn_request:new(#{method => <<"GET">>, path => <<"/">>}), Cfg),
    lyn_auth:login(User),
    Csrf = lyn_auth:csrf_token(),
    #lyn_res{cookies = [Cookie | _]} = lyn_auth:persist_request_session(Req, lyn_response:text(<<>>), Meta, Cfg),
    [Pair | _] = binary:split(Cookie, <<";">>),
    [Name, Value] = binary:split(Pair, <<"=">>),
    lyn_state:clear_req(),
    Client#{cookies => #{Name => Value}, csrf => Csrf}.

status_of(R) -> maps:get(status, R).
result(R) -> maps:get(<<"result">>, maps:get(json, R)).

without_env(Names, Fun) ->
    Saved = [{N, os:getenv(N)} || N <- Names],
    [os:unsetenv(N) || N <- Names],
    try Fun() after [case V of false -> os:unsetenv(N); _ -> os:putenv(N, V) end || {N, V} <- Saved] end.

%% ---------------------------------------------------------------------------------------------
%% S1, S21: what production starts with

s1_admin_is_off_in_production_test() ->
    without_env(["LYN_ENV", "LYN_ADMIN", "LYN_SECRET", "LYN_ADMIN_PASSWORD", "LYN_ADMIN_PASSWORD_HASH", "LYN_ADMIN_EMAIL", "LYN_ADMIN_USER"], fun() ->
        Json = fun(More) -> #{"lyn.json" => [<<"{\"env\": \"production\", \"debug\": true, \"studio\": true, \"hotReload\": true, \"secret\": \"">>, ?SECRET, <<"\"">>, More, <<"}">>]} end,
        with_app(maps:merge(app_files(), Json(<<>>)), fun(C, _) ->
            #{project := #{config := Cfg}} = C,
            ?assertMatch(#lyn_config{admin = false, debug = false, studio = false, hot_reload = false}, Cfg),
            [?assertEqual(404, status_of(lyn_test:get(C, P))) || P <- [<<"/_lyn/admin">>, <<"/_lyn/admin/login">>, <<"/_lyn/admin/api/schema">>]],
            ?assertEqual(403, status_of(lyn_test:get(C, <<"/_lyn/studio">>)))
        end),
        with_app(maps:merge(app_files(), Json(<<", \"admin\": true">>)), fun(C, _) ->
            ?assertEqual(200, status_of(lyn_test:get(C, <<"/_lyn/admin/login">>))),
            H = #{headers => #{<<"x-lyn-admin">> => <<"1">>}},
            Try = fun(Client, P) -> lyn_test:post_json(Client, <<"/_lyn/admin/api/login">>, #{<<"email">> => <<"admin">>, <<"password">> => P}, H) end,
            Reset = fun() ->
                lyn_rate_limit:reset(<<"lyn_admin_login:127.0.0.1">>),
                lyn_rate_limit:reset(<<"lyn_admin_login_account:", (binary:encode_hex(crypto:hash(sha256, <<"admin">>), lowercase))/binary>>)
            end,
            Reset(),
            %% Nothing to sign in with, and nothing open without it: production asks for admin.access
            ?assertEqual(400, status_of(Try(C, <<"admin">>))),
            ?assertEqual(401, status_of(lyn_test:get(C, <<"/_lyn/admin/api/schema">>, H))),
            %% A short password doesn't count
            os:putenv("LYN_ADMIN_PASSWORD", "short"),
            ?assertEqual(400, status_of(Try(C, <<"short">>))),
            os:putenv("LYN_ADMIN_PASSWORD", "correct horse battery"),
            Reset(),
            ?assertEqual(lists:duplicate(10, 401) ++ [429], [status_of(Try(C, <<"guess">>)) || _ <- lists:seq(1, 11)]),
            Limited = Try(C, <<"correct horse battery">>),
            ?assertEqual(429, status_of(Limited)),
            ?assertMatch(#{<<"retry-after">> := _}, maps:get(headers, Limited)),
            Reset(),
            %% The call needs X-Lyn-Admin
            ?assertEqual(403, status_of(lyn_test:post_json(C, <<"/_lyn/admin/api/login">>, #{<<"email">> => <<"admin">>, <<"password">> => <<"correct horse battery">>}))),
            In = Try(C, <<"correct horse battery">>),
            ?assertEqual(200, status_of(In)),
            ?assertEqual(200, status_of(lyn_test:get(maps:get(client, In), <<"/_lyn/admin/api/schema">>, H)))
        end)
    end).

s21_production_needs_a_secret_test() ->
    without_env(["LYN_ENV", "LYN_SECRET", "LYN_SERVICE_SECRET"], fun() ->
        lists:foreach(fun({Secret, Starts}) ->
            Files = maps:merge(app_files(), #{"lyn.json" => [<<"{\"env\": \"prod\", \"port\": 0, \"secret\": \"">>, Secret, <<"\"}">>]}),
            with_app(Files, fun(#{project := P}, _) ->
                case lyn_http_server:start_link(P) of
                    {ok, Pid, _} -> unlink(Pid), lyn_http_server:stop(Pid), ?assertEqual(true, Starts);
                    {error, Why} -> ?assertEqual(false, Starts), ?assertNotEqual(nomatch, binary:match(Why, <<"LYN_SECRET">>))
                end
            end)
        end, [{<<>>, false}, {<<"change-me">>, false}, {?SECRET, true}])
    end).

s21_forwarded_headers_count_from_trusted_proxies_only_test() ->
    with_app(fun(#{project := #{config := Cfg}}, _) ->
        From = fun(Ip) ->
            R = lyn_request:apply_proxies(lyn_request:new(#{method => <<"GET">>, path => <<"/">>, remote_ip => Ip,
                headers => #{<<"x-forwarded-for">> => <<"1.2.3.4, 198.51.100.7">>, <<"x-forwarded-proto">> => <<"https">>}}), Cfg),
            {R#lyn_req.remote_ip, R#lyn_req.scheme}
        end,
        ?assertEqual({<<"203.0.113.9">>, <<"http">>}, From(<<"203.0.113.9">>)),
        %% The address that the proxy saw, not what the visitor wrote in front of it
        ?assertEqual({<<"198.51.100.7">>, <<"https">>}, From(<<"10.0.0.1">>))
    end).

%% ---------------------------------------------------------------------------------------------
%% S2, S3, S4: what /_lyn/rpc opens

s2_s3_only_called_rpc_functions_answer_test() ->
    with_app(fun(C0, _) ->
        C = maps:get(client, lyn_test:get(C0, <<"/">>)),
        R = lyn_test:rpc(C, <<"hard_actions:used">>, [5]),
        ?assertEqual({200, <<"used:5">>}, {status_of(R), result(R)}),
        Missing = lyn_test:rpc(C, <<"hard_actions:nope">>, [1]),
        ?assertEqual(404, status_of(Missing)),
        %% Not called, plain, admin, service, route, another module, no name at all: the same answer as for nothing
        lists:foreach(fun(Fqn) ->
            A = lyn_test:rpc(C, Fqn, [1]),
            ?assertEqual({Fqn, 404, maps:get(body, Missing)}, {Fqn, status_of(A), maps:get(body, A)})
        end, [<<"hard_actions:uncalled">>, <<"hard_actions:helper">>, <<"hard_actions:wipe">>, <<"hard_actions:charge">>, <<"hard_actions:pay">>,
              <<"hard_index:index">>, <<"erlang:halt">>, <<"os:cmd">>, <<>>]),
        ?assertEqual(400, status_of(lyn_test:rpc(C, <<"hard_actions:used">>, []))),
        %% Named arguments, as the RPC Playground may send them
        Named = lyn_test:rpc(C, <<"hard_actions:used">>, #{<<"x">> => 7}),
        ?assertEqual({200, <<"used:7">>}, {status_of(Named), result(Named)}),
        ?assertEqual({200, <<"used:8">>}, {200, result(lyn_test:rpc(C, <<"hard_actions:used">>, #{<<"X">> => 8}))}),
        ?assertEqual(404, status_of(lyn_test:rpc(C, <<"hard_actions:uncalled">>, #{<<"x">> => 1})))
    end).

s4_middleware_and_guards_refuse_when_unknown_test() ->
    with_app(fun(C0, _) ->
        C = maps:get(client, lyn_test:get(C0, <<"/">>)),
        %% On an RPC function it runs
        R = lyn_test:rpc(C, <<"hard_actions:guarded">>, []),
        ?assertEqual({403, <<"stopped by middleware">>}, {status_of(R), maps:get(body, R)}),
        ?assertEqual(401, status_of(lyn_test:rpc(C, <<"hard_actions:members">>, []))),
        ?assertEqual(401, status_of(lyn_test:rpc(C, <<"hard_actions:reports">>, []))),
        Plain = signed_in(C, #{<<"id">> => 3, <<"role">> => <<"member">>}),
        ?assertEqual(200, status_of(lyn_test:rpc(Plain, <<"hard_actions:members">>, []))),
        ?assertEqual(403, status_of(lyn_test:rpc(Plain, <<"hard_actions:reports">>, [])))
    end),
    Req = lyn_request:new(#{method => <<"GET">>, path => <<"/">>}),
    [?assertError({unknown_middleware, _}, lyn_pipeline:run([Mw], Req, fun(_) -> ran end)) || Mw <- [not_there, {lists, nope}, lists, 42, <<"auth">>]],
    User = Req#lyn_req{user = #{<<"id">> => 1, <<"role">> => <<"admin">>}},
    [?assertMatch({error, 403, _, _}, lyn_guard:check(#{auth => Spec}, User)) || Spec <- [admin, #{roles => [<<"admin">>]}, <<"yes">>]],
    ?assertMatch({error, 500, _, _}, lyn_guard:check(#{rate_limit => lots}, User)),
    %% And an app that names one that isn't there doesn't start
    Bad = maps:put("ui/bad.lyne", <<"-module(hard_bad).\n-page(\"/bad\").\n-middleware(not_there).\nindex() -> <p>x</p>.\n">>, app_files()),
    ?assertThrow({lyn_compile_error, _}, with_app(Bad, fun(_, _) -> started end)).

%% ---------------------------------------------------------------------------------------------
%% S5, S6: requests from other sites

s5_s6_cross_site_requests_are_refused_test() ->
    with_app(fun(C0, _) ->
        C = signed_in(C0, #{<<"id">> => 1}),
        Pay = fun(Client, Form, H) -> status_of(lyn_test:post(Client, <<"/api/pay">>, Form, #{headers => H})) end,
        To = #{<<"to">> => <<"evil">>},
        Evil = #{<<"origin">> => <<"https://evil.example">>, <<"sec-fetch-site">> => <<"cross-site">>},
        ?assertEqual(403, Pay(C, To, Evil)),
        ?assertEqual(403, Pay(C0, To, Evil)),
        %% A browser that doesn't say where the form comes from, with the session's cookie: needs the token
        ?assertEqual(403, Pay(C, To, #{})),
        ?assertEqual(200, Pay(C, To#{<<"_csrf">> => maps:get(csrf, C)}, #{})),
        ?assertEqual(200, Pay(C, To, #{<<"origin">> => <<"http://127.0.0.1">>, <<"sec-fetch-site">> => <<"same-origin">>})),
        Rpc = fun(H) ->
            status_of(lyn_test:post_json(C, <<"/_lyn/rpc">>, #{<<"fn">> => <<"hard_actions:used">>, <<"args">> => [1]}, #{headers => H}))
        end,
        ?assertEqual(403, Rpc(#{<<"x-lyn-rpc">> => <<"1">>})),
        ?assertEqual(403, Rpc(#{<<"x-lyn-rpc">> => <<"1">>, <<"sec-fetch-site">> => <<"same-site">>})),
        ?assertEqual(403, Rpc(#{<<"x-lyn-rpc">> => <<"1">>, <<"origin">> => <<"http://127.0.0.1:9999">>})),
        ?assertEqual(403, Rpc(#{<<"x-lyn-rpc">> => <<"1">>, <<"origin">> => <<"null">>})),
        ?assertEqual(403, Rpc(#{<<"x-lyn-rpc">> => <<"1">>, <<"x-csrf-token">> => <<"wrong">>})),
        ?assertEqual(200, Rpc(#{<<"x-lyn-rpc">> => <<"1">>, <<"x-csrf-token">> => maps:get(csrf, C)})),
        ?assertEqual(200, Rpc(#{<<"x-lyn-rpc">> => <<"1">>, <<"origin">> => <<"http://127.0.0.1">>}))
    end).

%% ---------------------------------------------------------------------------------------------
%% S7, S13: who a visitor is

s7_only_access_tokens_sign_in_test() ->
    with_app(fun(#{project := #{config := Cfg}} = C, _) ->
        Who = fun(Token) ->
            result(lyn_test:rpc(C, <<"hard_actions:whoami">>, [], #{headers => #{<<"authorization">> => <<"Bearer ", Token/binary>>}}))
        end,
        Secret = lyn_config:secret_for(Cfg),
        Claims = #{<<"sub">> => 7, <<"id">> => 7, <<"role">> => <<"admin">>},
        Nobody = fun(T) -> ?assertEqual(<<"nobody">>, Who(T)) end,
        Nobody(lyn_auth:sign_token(Claims#{<<"typ">> => <<"email-confirm">>}, Secret)),
        Nobody(lyn_auth:sign_token(Claims#{<<"typ">> => <<"access">>}, Secret)),
        AccessKey = lyn_config:key_for(Cfg, <<"access-token">>),
        Nobody(lyn_auth:sign_token(Claims#{<<"typ">> => <<"email-confirm">>}, AccessKey)),
        Nobody(lyn_auth:sign_token(Claims, AccessKey, #{typ => <<>>})),
        ?assertMatch(#{<<"id">> := 7}, Who(lyn_auth:issue_token(#{<<"id">> => 7}))),
        %% A key of its own for every use
        Keys = [lyn_config:key_for(Cfg, U) || U <- [<<"session">>, <<"access-token">>, <<"file-url">>, <<"live">>, <<"admin">>]],
        ?assertEqual(5, length(lists:usort(Keys) -- [Secret]))
    end),
    %% Without an expiry a token would last for ever
    B64 = fun(B) -> base64:encode(B, #{mode => urlsafe, padding => false}) end,
    Input = <<(B64(<<"{\"alg\":\"HS256\",\"typ\":\"JWT\"}">>))/binary, ".", (B64(<<"{\"sub\":1}">>))/binary>>,
    Forever = <<Input/binary, ".", (B64(crypto:mac(hmac, sha256, ?SECRET, Input)))/binary>>,
    ?assertEqual({error, missing_expiry}, lyn_auth:verify_token(Forever, ?SECRET)),
    %% `none` and other algorithms
    None = <<(B64(<<"{\"alg\":\"none\"}">>))/binary, ".", (B64(<<"{\"sub\":1,\"exp\":9999999999}">>))/binary, ".">>,
    ?assertMatch({error, _}, lyn_auth:verify_token(None, ?SECRET)).

s13_the_app_says_who_the_user_is_now_test() ->
    with_app(fun(C0, _) ->
        C = signed_in(C0, #{<<"id">> => 4, <<"role">> => <<"admin">>}),
        Who = fun() -> result(lyn_test:rpc(C, <<"hard_actions:whoami">>, [])) end,
        ?assertMatch(#{<<"role">> := <<"admin">>}, Who()),
        lyn_auth:set_user_loader(fun(#{<<"id">> := 4}) -> #{<<"id">> => 4, <<"role">> => <<"member">>}; (_) -> undefined end),
        ?assertMatch(#{<<"role">> := <<"member">>}, Who()),
        lyn_auth:set_user_loader(fun(_) -> undefined end),
        ?assertEqual(<<"nobody">>, Who()),
        ?assertEqual(401, status_of(lyn_test:rpc(C, <<"hard_actions:members">>, [])))
    end).

%% ---------------------------------------------------------------------------------------------
%% S8: text from the database in the admin console

s8_admin_console_shows_data_as_text_test() ->
    Evil = <<"</script><img src=x onerror=alert(1)>">>,
    lyn_admin:configure(#{title => Evil}),
    try with_app(fun(C, _) ->
        Page = lyn_test:get(C, <<"/_lyn/admin">>),
        ?assertEqual(200, status_of(Page)),
        Body = maps:get(body, Page),
        %% The title goes into the page as text, and into its script as JSON that can't end the script
        ?assertEqual(nomatch, binary:match(Body, <<"<img src=x">>)),
        ?assertNotEqual(nomatch, binary:match(Body, <<"&lt;/script&gt;&lt;img src=x onerror=alert(1)&gt;">>)),
        ?assertEqual(length(binary:matches(lyn_port_info:ui_file("admin.html"), <<"</script>">>)), length(binary:matches(Body, <<"</script>">>))),
        Schema = lyn_test:get(C, <<"/_lyn/admin/api/schema">>, #{headers => #{<<"x-lyn-admin">> => <<"1">>}}),
        ?assertEqual(Evil, maps:get(<<"title">>, maps:get(json, Schema))),
        ?assertMatch(#{<<"content-type">> := <<"application/json", _/binary>>}, maps:get(headers, Schema))
    end) after lyn_admin:configure(#{}) end.

%% S18: calls to the console need X-Lyn-Admin and nothing saying another site sent them, and only its own items run
s18_admin_posts_need_the_csrf_token_test() ->
    with_app(fun(C, _) ->
        Invoke = fun(Id, Headers) ->
            lyn_test:post_json(C, <<"/_lyn/admin/api/invoke">>, #{<<"id">> => Id, <<"args">> => #{}}, #{headers => Headers})
        end,
        Wipe = <<"admin_rpc:hard_actions:wipe">>,
        Ok = #{<<"x-lyn-admin">> => <<"1">>},
        [?assertEqual({H, 403}, {H, status_of(Invoke(Wipe, H))}) || H <- [
            #{},
            #{<<"x-lyn-admin">> => <<"0">>},
            Ok#{<<"sec-fetch-site">> => <<"cross-site">>},
            Ok#{<<"sec-fetch-site">> => <<"same-site">>},
            Ok#{<<"origin">> => <<"https://evil.example">>, <<"host">> => <<"localhost">>}]],
        ?assertEqual(<<"wiped">>, result(Invoke(Wipe, Ok))),
        %% A function the console doesn't list is nothing it runs
        ?assertEqual(404, status_of(Invoke(<<"admin_rpc:hard_actions:helper">>, Ok))),
        ?assertEqual(404, status_of(Invoke(<<"admin_rpc:hard_actions:used">>, Ok))),
        ?assertEqual(405, status_of(lyn_test:get(C, <<"/_lyn/admin/api/invoke">>, #{headers => Ok})))
    end).

%% ---------------------------------------------------------------------------------------------
%% S9: the query builder takes names, not SQL

s9_queries_take_plain_names_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    {ok, _} = lyn_db:connect(<<":memory:">>),
    _ = lyn_db:execute(<<"CREATE TABLE t (id INTEGER, n INTEGER, password_hash TEXT)">>, []),
    _ = lyn_db:execute(<<"INSERT INTO t VALUES (1, 5, 'H'), (2, 3, 'K')">>, []),
    T = lyn_query:from(<<"t">>),
    Bad = [<<"password_hash AS n">>, <<"EXISTS(SELECT 1)">>, <<"n\n">>, <<"n; DROP TABLE t">>, <<"n, password_hash">>, <<"\"n\"">>, <<>>, <<"1">>, <<"t.n.x.y z">>],
    lists:foreach(fun(B) ->
        ?assertError(_, lyn_query:get(lyn_query:order_by(T, B))),
        ?assertError(_, lyn_query:get(lyn_query:select(T, B))),
        ?assertError(_, lyn_query:get(lyn_query:where(T, B, 1))),
        ?assertError(_, lyn_query:sum(T, B)),
        ?assertError(_, lyn_query:get(lyn_query:from(B)))
    end, Bad),
    %% A direction is ASC or DESC, whatever is written
    ?assertEqual([3, 5], lyn_query:pluck(lyn_query:order_by(T, <<"n">>, <<"DESC, password_hash">>), <<"n">>)),
    ?assertEqual([3, 5], lyn_query:pluck(lyn_query:order_by(T, <<"n">>), <<"n">>)),
    ?assertEqual([#{<<"n">> => 5}], lyn_query:get(lyn_query:select(lyn_query:where(T, <<"t.n">>, 5), [<<"t.n">>]))),
    ?assertEqual([#{<<"most">> => 5}], lyn_query:get(lyn_query:select(T, [lyn_query:raw(<<"MAX(n) AS most">>)]))).

%% ---------------------------------------------------------------------------------------------
%% S10, S11, S12: the server

s10_links_out_of_public_are_not_followed_test() ->
    with_app(fun(C, Dir) ->
        ok = file:make_symlink("../outside", filename:join(Dir, "public/linked")),
        ok = file:make_symlink("../outside/s.txt", filename:join(Dir, "public/file.txt")),
        ok = file:make_symlink("ok.txt", filename:join(Dir, "public/same.txt")),
        Get = fun(P) -> status_of(lyn_test:get(C, P)) end,
        ?assertEqual([200, 200], [Get(P) || P <- [<<"/ok.txt">>, <<"/same.txt">>]]),
        ?assertEqual([404, 404, 404, 404], [Get(P) || P <- [<<"/linked/s.txt">>, <<"/file.txt">>, <<"/../outside/s.txt">>, <<"/%2e%2e/outside/s.txt">>]])
    end).

s11_requests_have_limits_test_() ->
    {timeout, 60, fun() -> with_app(fun(C, _) -> with_server(C, fun(Cfg) -> Cfg end, fun(Port) ->
        Post = fun(Headers, Body) -> status(raw(Port, [<<"POST /api/pay HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/x-www-form-urlencoded\r\n">>, Headers, <<"\r\n">>, Body])) end,
        ?assertEqual(200, Post(<<"Content-Length: 4\r\n">>, <<"to=a">>)),
        ?assertEqual(200, Post(<<"Transfer-Encoding: chunked\r\n">>, <<"4\r\nto=a\r\n0\r\n\r\n">>)),
        %% Where the request ends must be clear
        ?assertEqual(400, Post(<<"Content-Length: 4\r\nTransfer-Encoding: chunked\r\n">>, <<"0\r\n\r\n">>)),
        ?assertEqual(400, Post(<<"Content-Length: 2\r\nContent-Length: 5\r\n">>, <<"ab">>)),
        ?assertEqual(400, Post(<<"Content-Length: +4\r\n">>, <<"to=a">>)),
        ?assertEqual(400, Post(<<"Transfer-Encoding: chunked\r\n">>, <<"zz\r\nabc">>)),
        ?assertEqual(400, Post(<<"Transfer-Encoding: chunked\r\n">>, <<"-4\r\nabcd\r\n0\r\n\r\n">>)),
        ?assertEqual(400, Post(<<"Transfer-Encoding: gzip\r\n">>, <<"abc">>)),
        %% Too much is refused before it is read
        ?assertEqual(413, Post(<<"Content-Length: 100000000\r\n">>, <<>>)),
        ?assertEqual(413, Post(<<"Transfer-Encoding: chunked\r\n">>, <<"10000000\r\n">>)),
        Many = [<<"X-", (integer_to_binary(I))/binary, ": 1\r\n">> || I <- lists:seq(1, 200)],
        ?assert(lists:member(Post(Many, <<>>), [400, 431])),
        %% Headers that dribble in have one second here, however often a line comes
        {ok, Slow} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
        ok = gen_tcp:send(Slow, <<"GET / HTTP/1.1\r\n">>),
        Begin = erlang:monotonic_time(millisecond),
        Dribble = spawn(fun() -> [begin _ = gen_tcp:send(Slow, <<"X: y\r\n">>), timer:sleep(200) end || _ <- lists:seq(1, 40)] end),
        _ = read_all(Slow, <<>>),
        exit(Dribble, kill),
        ?assert(erlang:monotonic_time(millisecond) - Begin < 4000),
        %% And no more than three connections at once
        Idle = [element(2, {ok, _} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}])) || _ <- lists:seq(1, 3)],
        ?assertEqual(503, status(raw(Port, <<>>))),
        [gen_tcp:close(S) || S <- Idle]
    end) end) end}.

s12_a_visit_leaves_no_session_behind_test() ->
    with_app(fun(#{project := #{config := Cfg}} = C, Dir) ->
        Files = fun() -> filelib:wildcard(filename:join([Dir, ".lyn-cache", "sessions", "*.json"])) end,
        [?assertEqual(#{}, maps:get(cookies, lyn_test:get(C, <<"/ok.txt">>))) || _ <- [1, 2]],
        [lyn_test:get(C, <<"/secret">>) || _ <- [1, 2, 3]],
        ?assertEqual([], Files()),
        _ = signed_in(C, #{<<"id">> => 1}),
        [File] = Files(),
        {ok, #file_info{mode = Mode}} = file:read_file_info(File),
        ?assertEqual(8#600, Mode band 8#777),
        %% One that has run out is cleared away
        ok = file:change_time(File, {{2020, 1, 1}, {0, 0, 0}}),
        ?assertEqual(1, lyn_auth:sweep_sessions(Cfg)),
        ?assertEqual([], Files())
    end).

%% ---------------------------------------------------------------------------------------------
%% S14, S15: what goes out

s14_headers_take_no_line_breaks_test() ->
    ?assertError(_, lyn_mail:format_rfc2822(#{<<"from">> => <<"a@b.c">>, <<"to">> => <<"d@e.f">>, <<"subject">> => <<"Hi\r\nBcc: all@e.f">>, <<"text">> => <<"x">>})),
    ?assertError(_, lyn_mail:format_rfc2822(#{<<"from">> => <<"a@b.c">>, <<"to">> => <<"d@e.f>\r\nRCPT TO:<x@y.z">>, <<"subject">> => <<"Hi">>, <<"text">> => <<"x">>})),
    %% A lone dot in a message doesn't end it
    ?assertEqual(<<"a\r\n..\r\nMAIL FROM:<x>\r\n.\r\n">>, lyn_mail:data_section(<<"a\n.\nMAIL FROM:<x>">>)),
    ?assertError(_, lyn_response:with_header(lyn_response:text(<<"x">>), <<"x-name">>, <<"a\r\nSet-Cookie: evil=1">>)),
    ?assertError(_, lyn_response:redirect(<<"/next\r\nSet-Cookie: evil=1">>, 302)),
    [?assertError(_, lyn_response:redirect(U, 302)) || U <- [<<"https://evil.example/">>, <<"//evil.example">>, <<"/\\evil.example">>, <<"/\t/evil.example">>, <<"javascript:alert(1)">>]].

%% ?next= from a link that someone sent: browsers skip tabs and newlines in a URL, and read a backslash as a slash
redirects_stay_on_this_site_test() ->
    Files = #{"ui/next.lyne" => <<"-module(hard_next).\n-page(\"/next\").\nnext(#{<<\"next\">> := N}) -> lyn_page:redirect(N).\n\n"
                                  "-route({get, \"/go\"}).\ngo(#{<<\"next\">> := N}) -> lyn_response:redirect(N).\n">>},
    with_app(Files, fun(C, _) ->
        [begin
             Go = fun(To) -> R = lyn_test:get(C, <<Path/binary, "?next=", To/binary>>), {status_of(R), maps:get(<<"location">>, maps:get(headers, R), none)} end,
             ?assertEqual({302, <<"/a?b=c#d">>}, Go(<<"/a%3Fb=c%23d">>)),
             [?assertEqual({Path, To, {500, none}}, {Path, To, Go(To)})
              || To <- [<<"/%09/evil.example">>, <<"%09//evil.example">>, <<"/%09%09\\\\evil.example">>, <<"%09https://evil.example">>, <<"h%09ttps://evil.example">>,
                        <<"/%0A/evil.example">>, <<"//evil.example">>, <<"/%5Cevil.example">>]]
         end || Path <- [<<"/next">>, <<"/go">>]]
    end).

%% A server on this computer with a certificate for `localhost` from an authority of its own
tls_files(Dir) ->
    San = #'Extension'{extnID = ?'id-ce-subjectAltName', extnValue = [{dNSName, "localhost"}], critical = false},
    #{server_config := Server, client_config := Client} = public_key:pkix_test_data(#{
        server_chain => #{root => [{digest, sha256}, {key, {namedCurve, secp256r1}}], intermediates => [], peer => [{digest, sha256}, {key, {namedCurve, secp256r1}}, {extensions, [San]}]},
        client_chain => #{root => [{digest, sha256}, {key, {namedCurve, secp256r1}}], intermediates => [], peer => [{digest, sha256}, {key, {namedCurve, secp256r1}}]}
    }),
    CaFile = filename:join(Dir, "ca.pem"),
    ok = file:write_file(CaFile, public_key:pem_encode([{'Certificate', Der, not_encrypted} || Der <- proplists:get_value(cacerts, Client)])),
    {Server, CaFile}.

smtp_server(Tls) ->
    Me = self(),
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}, {packet, line}]),
    {ok, Port} = inet:port(L),
    spawn_link(fun() ->
        {ok, S} = gen_tcp:accept(L),
        smtp_talk(gen_tcp, S, Tls, Me, [])
    end),
    Port.

smtp_talk(Mod, S, Tls, Me, []) when Mod =:= gen_tcp ->
    Mod:send(S, <<"220 test\r\n">>),
    smtp_loop(Mod, S, Tls, Me, []);
smtp_talk(Mod, S, Tls, Me, Lines) ->
    smtp_loop(Mod, S, Tls, Me, Lines).

smtp_loop(Mod, S, Tls, Me, Lines) ->
    case Mod:recv(S, 0, 5000) of
        {ok, <<"STARTTLS", _/binary>>} ->
            ok = Mod:send(S, <<"220 go\r\n">>),
            ok = inet:setopts(S, [{packet, raw}]),
            case ssl:handshake(S, Tls, 5000) of
                {ok, T} -> ok = ssl:setopts(T, [{packet, line}]), smtp_talk(ssl, T, Tls, Me, Lines);
                {error, _} -> Me ! {smtp, refused, lists:reverse(Lines)}
            end;
        {ok, <<"DATA", _/binary>>} -> Mod:send(S, <<"354 go\r\n">>), smtp_data(Mod, S, Tls, Me, Lines);
        {ok, <<"QUIT", _/binary>>} -> Mod:send(S, <<"221 bye\r\n">>), Me ! {smtp, done, lists:reverse(Lines)};
        {ok, Line} -> Mod:send(S, <<"250-more\r\n250 ok\r\n">>), smtp_loop(Mod, S, Tls, Me, [Line | Lines]);
        {error, _} -> Me ! {smtp, closed, lists:reverse(Lines)}
    end.

smtp_data(Mod, S, Tls, Me, Lines) ->
    case Mod:recv(S, 0, 5000) of
        {ok, <<".\r\n">>} -> Mod:send(S, <<"250 ok\r\n">>), smtp_loop(Mod, S, Tls, Me, Lines);
        {ok, _} -> smtp_data(Mod, S, Tls, Me, Lines)
    end.

%% A server that hangs up once it has taken the mail: it is sent, or the queue would send it again
mail_is_sent_when_the_server_hangs_up_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}, {packet, line}]),
    {ok, Port} = inet:port(L),
    spawn_link(fun() ->
        {ok, S} = gen_tcp:accept(L),
        ok = gen_tcp:send(S, <<"220 test\r\n">>),
        (fun Loop(In) ->
            case {gen_tcp:recv(S, 0, 5000), In} of
                {{ok, <<"DATA", _/binary>>}, talk} -> ok = gen_tcp:send(S, <<"354 go\r\n">>), Loop(data);
                {{ok, <<".\r\n">>}, data} -> ok = gen_tcp:send(S, <<"250 ok\r\n">>), gen_tcp:close(S);
                {{ok, _}, data} -> Loop(data);
                {{ok, _}, talk} -> ok = gen_tcp:send(S, <<"250 ok\r\n">>), Loop(talk)
            end
        end)(talk)
    end),
    ?assertEqual({ok, sent}, lyn_mail:send(#{to => <<"ann@x.example">>, from => <<"app@x.example">>, subject => <<"Hi">>, text => <<"Hi">>},
                                           #{<<"driver">> => <<"smtp">>, <<"host">> => <<"127.0.0.1">>, <<"port">> => Port, <<"tls">> => <<"none">>})).

s14_mail_checks_the_servers_certificate_test() ->
    {ok, _} = application:ensure_all_started([lyn, ssl]),
    Dir = lyn_test:tmp_dir("smtp"),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    logger:set_module_level([ssl_logger, tls_handshake, ssl_gen_statem], none),
    try
        {Tls, Ca} = tls_files(Dir),
        Msg = #{to => <<"joe@example.test">>, subject => <<"Hi">>, text => <<"Hello">>},
        Cfg = fun(Port) -> #{driver => <<"smtp">>, host => <<"localhost">>, port => Port, username => <<"u">>, password => <<"secret-pass">>, from => <<"a@example.test">>} end,
        %% An authority nobody knows: refused, and the password stays here
        ?assertMatch({error, _}, lyn_mail:send(Msg, Cfg(smtp_server(Tls)))),
        receive {smtp, _, L1} -> ?assertEqual([], [x || L <- L1, binary:match(L, <<"AUTH">>) =/= nomatch]) after 5000 -> error(no_smtp) end,
        ?assertEqual({ok, sent}, lyn_mail:send(Msg, (Cfg(smtp_server(Tls)))#{cacertfile => list_to_binary(Ca)})),
        receive {smtp, done, L2} -> ?assertMatch([_ | _], [x || <<"AUTH PLAIN", _/binary>> <- L2]) after 5000 -> error(no_smtp) end,
        %% A name the certificate isn't for
        ?assertMatch({error, _}, lyn_mail:send(Msg, (Cfg(smtp_server(Tls)))#{host => <<"127.0.0.1">>, cacertfile => list_to_binary(Ca)})),
        ?assertEqual({error, password_without_tls}, lyn_mail:send(Msg, (Cfg(1))#{tls => <<"none">>}))
    after
        logger:unset_module_level([ssl_logger, tls_handshake, ssl_gen_statem]),
        file:del_dir_r(Dir)
    end.

s15_outbound_requests_reach_public_addresses_only_test() ->
    Ip = fun(T) -> {ok, A} = inet:parse_address(T), lyn_outbound:public_ip(A) end,
    [?assertEqual({A, false}, {A, Ip(A)}) || A <- ["0.0.0.0", "10.1.2.3", "127.0.0.1", "127.9.9.9", "100.64.0.1", "100.127.255.1", "169.254.169.254", "172.16.0.1",
        "172.31.9.9", "192.168.0.1", "192.0.0.1", "192.0.2.1", "198.18.0.1", "198.19.1.1", "198.51.100.1", "203.0.113.1", "224.0.0.1", "240.0.0.1", "255.255.255.255",
        "::", "::1", "::ffff:127.0.0.1", "::ffff:8.8.8.8", "64:ff9b::7f00:1", "fc00::1", "fe80::1", "ff02::1", "2001:db8::1", "2002:7f00:1::"]],
    [?assertEqual({A, true}, {A, Ip(A)}) || A <- ["8.8.8.8", "100.63.0.1", "100.128.0.1", "172.32.0.1", "2606:4700::1111"]],
    [?assertMatch({error, {ssrf_blocked, _}}, lyn_outbound:get(U)) || U <- [<<"http://localhost/">>, <<"http://[::1]/">>, <<"http://[::ffff:127.0.0.1]/">>,
        <<"http://2130706433/">>, <<"http://0x7f.1/">>, <<"http://no-such-name.invalid/">>, <<"http://user:pw@example.com/">>, <<"ftp://example.com/">>, <<"gopher://x/">>]],
    ?assertMatch({error, {invalid_header, _}}, lyn_outbound:request(get, <<"http://127.0.0.1:1/">>, #{<<"x">> => <<"a\r\nb: c">>}, <<>>, #{allow_private => true})).

%% One answer, to whoever asks; gives what was asked
http_once(Mod, Opts, Answer) ->
    Me = self(),
    {ok, L} = Mod:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}} | Opts]),
    {ok, {_, Port}} = case Mod of ssl -> ssl:sockname(L); _ -> inet:sockname(L) end,
    spawn_link(fun() ->
        case Mod of
            ssl ->
                {ok, T} = ssl:transport_accept(L),
                case ssl:handshake(T, 5000) of {ok, S} -> serve_once(ssl, S, Answer, Me); _ -> Me ! {http, refused} end;
            _ -> {ok, S} = gen_tcp:accept(L), serve_once(gen_tcp, S, Answer, Me)
        end
    end),
    Port.

serve_once(Mod, S, Answer, Me) ->
    {ok, Req} = Mod:recv(S, 0, 5000),
    ok = Mod:send(S, Answer),
    Mod:close(S),
    Me ! {http, Req}.

ok_answer(Body) -> [<<"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: ">>, integer_to_binary(byte_size(Body)), <<"\r\n\r\n">>, Body].

s15_outbound_checks_certificates_and_names_the_host_test() ->
    {ok, _} = application:ensure_all_started([lyn, ssl, inets]),
    Dir = lyn_test:tmp_dir("https"),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    try
        {Tls, Ca} = tls_files(Dir),
        Url = fun(Scheme, Port) -> iolist_to_binary([Scheme, <<"://localhost:">>, integer_to_binary(Port), <<"/x">>]) end,
        Ask = fun(U, Opts) -> lyn_outbound:request(get, U, #{}, <<>>, Opts#{allow_private => true}) end,
        ?assertMatch({error, _}, Ask(Url(<<"https">>, http_once(ssl, Tls, ok_answer(<<"{}">>))), #{})),
        receive {http, A1} -> ?assertEqual(refused, A1) after 5000 -> error(timeout) end,
        ?assertMatch({ok, #{status := 200}}, Ask(Url(<<"https">>, http_once(ssl, Tls, ok_answer(<<"{}">>))), #{cacertfile => Ca})),
        receive {http, _} -> ok after 5000 -> error(timeout) end,
        %% The request goes to the address that was looked at, under the name that was asked for
        Port = http_once(gen_tcp, [], ok_answer(<<"{}">>)),
        ?assertMatch({ok, #{status := 200}}, Ask(Url(<<"http">>, Port), #{})),
        receive {http, Req} -> ?assertNotEqual(nomatch, binary:match(string:lowercase(Req), <<"host: localhost:", (integer_to_binary(Port))/binary>>)) after 5000 -> error(timeout) end,
        %% A redirect could lead anywhere: it is the answer, and isn't followed
        Away = http_once(gen_tcp, [], <<"HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/\r\nConnection: close\r\nContent-Length: 0\r\n\r\n">>),
        ?assertMatch({ok, #{status := 302}}, Ask(Url(<<"http">>, Away), #{}))
    after
        file:del_dir_r(Dir)
    end.

%% ---------------------------------------------------------------------------------------------
%% S16: calls between services

s16_service_calls_are_signed_once_for_one_service_test() ->
    Json = #{"lyn.json" => <<"{\"sources\": [\"ui\"], \"serviceSecret\": \"a-service-secret-of-32-characters!!\"}">>},
    without_env(["LYN_SERVICE_SECRET"], fun() -> with_app(maps:merge(app_files(), Json), fun(#{project := #{config := Cfg}} = C, _) ->
        Key = lyn_config:service_key(Cfg),
        ?assertNotEqual(lyn_config:secret_for(Cfg), Key),
        Body = fun(Fn) -> #{<<"fn">> => Fn, <<"args">> => [9]} end,
        Charge = Body(<<"hard_actions:charge">>),
        Sign = fun(Service, B) -> lyn_service:sign(Service, <<"/_lyn/rpc">>, #{<<"id">> => 12}, lyn_json:encode(B), Key) end,
        Send = fun(B, H) -> lyn_test:post_json(C, <<"/_lyn/rpc">>, B, #{headers => H}) end,
        H1 = Sign(<<"billing">>, Charge),
        R = Send(Charge, H1),
        ?assertEqual(#{<<"charged">> => 9, <<"by">> => #{<<"id">> => 12}}, result(R)),
        Refused = fun(B, H) -> ?assertNotEqual(200, status_of(Send(B, H))) end,
        Refused(Charge, H1),                                                              %% the same again
        Refused(Charge, Sign(<<"shipping">>, Charge)),                                    %% meant for another service
        Refused(Body(<<"hard_actions:used">>), Sign(<<"billing">>, Body(<<"hard_actions:used">>))), %% not a -service function
        Refused(#{<<"fn">> => <<"hard_actions:charge">>, <<"args">> => [10]}, Sign(<<"billing">>, Charge)),
        H2 = Sign(<<"billing">>, Charge),
        Refused(Charge, H2#{<<"x-lyn-service-user">> => base64:encode(<<"{\"id\":1}">>)}),
        H3 = Sign(<<"billing">>, Charge),
        Refused(Charge, H3#{<<"x-lyn-service-ts">> => integer_to_binary(erlang:system_time(second) + 30)}),
        Refused(Charge, lyn_service:sign(<<"billing">>, <<"/other">>, undefined, lyn_json:encode(Charge), Key)),
        Refused(Charge, lyn_service:sign(<<"billing">>, <<"/_lyn/rpc">>, undefined, lyn_json:encode(Charge), lyn_config:secret_for(Cfg))),
        %% Without a secret of their own services in production don't talk
        ?assertEqual(undefined, lyn_config:service_key(Cfg#lyn_config{service_secret = <<>>, env = <<"production">>}))
    end) end).

%% ---------------------------------------------------------------------------------------------
%% S17: sign-in with a provider

s17_a_providers_profile_gives_no_rights_test() ->
    G = lyn_oauth:profile(<<"google">>, #{<<"sub">> => <<"5">>, <<"name">> => <<"Eve">>, <<"email">> => <<"Boss@example.test">>, <<"email_verified">> => false,
        <<"role">> => <<"admin">>, <<"permissions">> => [<<"*">>], <<"id">> => 1}),
    ?assertEqual(#{<<"id">> => <<"google:5">>, <<"provider">> => <<"google">>, <<"name">> => <<"Eve">>, <<"avatar">> => <<>>}, G),
    ?assertMatch(#{<<"email">> := <<"eve@example.test">>}, lyn_oauth:profile(<<"google">>, #{<<"sub">> => <<"5">>, <<"email">> => <<"Eve@example.test">>, <<"email_verified">> => true})),
    ?assertNot(maps:is_key(<<"email">>, lyn_oauth:profile(<<"microsoft">>, #{<<"sub">> => <<"5">>, <<"email">> => <<"x@y.z">>, <<"email_verified">> => true}))),
    with_app(fun(#{project := #{config := Cfg}}, _) ->
        %% A provider on this computer
        Token = http_once(gen_tcp, [], ok_answer(<<"{\"access_token\": \"T\"}">>)),
        Info = http_once(gen_tcp, [], ok_answer(<<"{\"id\": 1, \"login\": \"eve\", \"role\": \"admin\"}">>)),
        At = fun(Port) -> <<"http://127.0.0.1:", (integer_to_binary(Port))/binary, "/">> end,
        OCfg = Cfg#lyn_config{oauth = #{<<"own">> => #{<<"auth_url">> => <<"http://127.0.0.1/auth">>, <<"token_url">> => At(Token), <<"userinfo_url">> => At(Info),
            <<"client_id">> => <<"c">>, <<"allow_private">> => true}}},
        Req = lyn_request:new(#{method => <<"GET">>, path => <<"/">>}),
        {_, _} = lyn_auth:hydrate_request(Req, Cfg),
        ?assertEqual(302, (lyn_oauth:handle(<<"own/redirect">>, Req, OCfg))#lyn_res.status),
        State = lyn_auth:session_get(<<"_oauth_state_own">>),
        Back = fun(S) -> (lyn_oauth:handle(<<"own/callback">>, Req#lyn_req{query = #{<<"code">> => <<"x">>, <<"state">> => S}}, OCfg))#lyn_res.status end,
        ?assertEqual(302, Back(State)),
        ?assertEqual(#{<<"id">> => <<"own:1">>, <<"provider">> => <<"own">>, <<"name">> => <<"eve">>, <<"avatar">> => <<>>}, lyn_auth:user()),
        %% A state is good once
        ?assertEqual(400, Back(State))
    end).

%% ---------------------------------------------------------------------------------------------
%% S19, S20, S22, and what a page sends to the browser

s19_studio_is_for_this_computer_test() ->
    with_app(fun(C, _) ->
        Get = fun(Opts) -> status_of(lyn_test:get(C, <<"/_lyn/studio/api/overview">>, Opts)) end,
        ?assertEqual(200, Get(#{})),
        ?assertEqual(403, Get(#{headers => #{<<"host">> => <<"evil.example">>}})),
        ?assertEqual(403, Get(#{headers => #{<<"sec-fetch-site">> => <<"cross-site">>}})),
        ?assertEqual(403, Get(#{headers => #{<<"host">> => <<"localhost:3000">>, <<"origin">> => <<"https://evil.example">>}})),
        %% A proxy on this computer, for a browser on it; and one for a visitor elsewhere
        ?assertEqual(200, Get(#{headers => #{<<"x-forwarded-for">> => <<"127.0.0.1">>}})),
        ?assertEqual(403, Get(#{headers => #{<<"x-forwarded-for">> => <<"127.0.0.1, 203.0.113.5">>}})),
        ?assertEqual(403, Get(#{remote_ip => <<"203.0.113.5">>})),
        %% No setting opens it to others
        os:putenv("LYN_STUDIO_ALLOW_REMOTE", "1"),
        try ?assertEqual(403, Get(#{remote_ip => <<"203.0.113.5">>})) after os:unsetenv("LYN_STUDIO_ALLOW_REMOTE") end,
        Sql = fun(H) -> status_of(lyn_test:post_json(C, <<"/_lyn/studio/api/db/query">>, #{<<"sql">> => <<"SELECT 1">>}, #{headers => H})) end,
        ?assertEqual(403, Sql(#{})),
        ?assertEqual(403, Sql(#{<<"x-lyn-studio">> => <<"1">>, <<"sec-fetch-site">> => <<"same-site">>})),
        ?assertNotEqual(403, Sql(#{<<"x-lyn-studio">> => <<"1">>}))
    end).

s20_live_channels_need_a_grant_test() ->
    with_app(fun(C0, _) ->
        Ann = signed_in(C0, #{<<"id">> => 1}),
        Page = maps:get(body, lyn_test:get(Ann, <<"/live">>)),
        Grant = fun(Html) -> {match, [G]} = re:run(Html, <<"\"grants?\":\\[?\"([^\"]+)\"">>, [{capture, [1], binary}]), G end,
        G = Grant(Page),
        Ask = fun(Client, Channels, Gr) -> status_of(lyn_test:get(Client, <<"/_lyn/live?channels=", Channels/binary, "&since=0&grants=", Gr/binary>>)) end,
        ?assertEqual(200, Ask(Ann, <<"news">>, G)),
        ?assertEqual(403, Ask(Ann, <<"news">>, <<>>)),
        ?assertEqual(403, Ask(Ann, <<"salaries">>, G)),
        ?assertEqual(403, Ask(signed_in(C0, #{<<"id">> => 2}), <<"news">>, G)),
        ?assertEqual(403, Ask(C0, <<"news">>, G)),
        ?assertEqual(400, Ask(Ann, <<>>, G))
    end).

s22_signed_files_run_nothing_test() ->
    with_app(fun(C, _) ->
        {ok, _} = lyn_storage:put(<<"up/page.html">>, <<"<!DOCTYPE html><script>alert(1)</script>">>),
        R = lyn_test:get(C, lyn_storage:signed_url(<<"up/page.html">>, 60)),
        ?assertMatch(#{<<"content-type">> := <<"application/octet-stream">>, <<"content-disposition">> := <<"attachment", _/binary>>,
            <<"x-content-type-options">> := <<"nosniff">>}, maps:get(headers, R)),
        ?assertEqual(403, status_of(lyn_test:get(C, <<"/_lyn/files/up/page.html?expires=9999999999&sig=00">>)))
    end).

branches_the_server_rules_out_send_nothing_test() ->
    with_app(fun(C, _) ->
        Visitor = maps:get(body, lyn_test:get(C, <<"/secret">>)),
        Staff = maps:get(body, lyn_test:get(signed_in(C, #{<<"id">> => 1, <<"role">> => <<"staff">>}), <<"/secret">>)),
        Has = fun(Html, T) -> binary:match(Html, T) =/= nomatch end,
        ?assertEqual({true, false, false}, {Has(Visitor, <<"Public title">>), Has(Visitor, <<"CLASSIFIED">>), Has(Visitor, <<"NEVER-READ">>)}),
        ?assertEqual({false, true, false}, {Has(Staff, <<"Public title">>), Has(Staff, <<"CLASSIFIED">>), Has(Staff, <<"NEVER-READ">>)})
    end).
