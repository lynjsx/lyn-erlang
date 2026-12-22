-module(lyn_local_visitor_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").
-compile(nowarn_update_literal).
-export([lan_address/0]).

%% Who counts as the developer at this computer (lyn_devguard:local/1). A tunnel (ngrok, cloudflared) or a proxy on
%% this computer connects from 127.0.0.1 for visitors anywhere: they must not get Studio, the Admin Console without a
%% password, its quick sign-in, or hot reloading. The same cases as lyn-php's tests/LocalVisitorTest.php, and more.

-define(STUDIO, #{<<"x-lyn-studio">> => <<"1">>}).
-define(ADMIN, #{<<"x-lyn-admin">> => <<"1">>}).
-define(TUNNEL_NAME, <<"abc.example-tunnel.dev">>).

%% What visitors of a tunnel send: its own name, or the Host rewritten to localhost, with each kind of header
tunnels() ->
    [{"its own name", #{<<"host">> => ?TUNNEL_NAME, <<"x-forwarded-for">> => <<"203.0.113.9">>, <<"origin">> => <<"https://abc.example-tunnel.dev">>}},
     {"Host rewritten", #{<<"host">> => <<"localhost:8080">>, <<"x-forwarded-for">> => <<"203.0.113.9">>}},
     {"a visitor who says 127.0.0.1", #{<<"host">> => <<"localhost">>, <<"x-forwarded-for">> => <<"127.0.0.1, 203.0.113.9">>}},
     {"IPv6", #{<<"host">> => <<"localhost">>, <<"x-forwarded-for">> => <<"2001:db8::7">>}},
     {"X-Real-IP", #{<<"host">> => <<"localhost">>, <<"x-real-ip">> => <<"203.0.113.9">>}},
     {"CF-Connecting-IP", #{<<"host">> => <<"127.0.0.1:8080">>, <<"cf-connecting-ip">> => <<"203.0.113.9">>}},
     {"True-Client-IP", #{<<"host">> => <<"localhost">>, <<"true-client-ip">> => <<"203.0.113.9">>}},
     {"X-Client-IP", #{<<"host">> => <<"localhost">>, <<"x-client-ip">> => <<"203.0.113.9">>}},
     {"X-Cluster-Client-IP", #{<<"host">> => <<"localhost">>, <<"x-cluster-client-ip">> => <<"203.0.113.9">>}},
     {"Fly-Client-IP", #{<<"host">> => <<"localhost">>, <<"fly-client-ip">> => <<"203.0.113.9">>}},
     {"a tunnel in front of a local proxy", #{<<"host">> => <<"localhost">>, <<"x-forwarded-for">> => <<"203.0.113.9:4000, 127.0.0.1">>}},
     {"Forwarded after a quote the visitor left open", #{<<"host">> => <<"localhost">>, <<"forwarded">> => <<"for=\"127.0.0.1:, for=\"203.0.113.9:4711\";host=\"localhost:8080\"">>}},
     {"the same with a bracket", #{<<"host">> => <<"localhost">>, <<"forwarded">> => <<"for=\"[::1], for=\"[2001:db8::7]:4711\"">>}},
     {"the same without quotes of its own", #{<<"host">> => <<"localhost">>, <<"forwarded">> => <<"for=\"127.0.0.1:, for=203.0.113.9">>}},
     {"more than an address", #{<<"host">> => <<"localhost">>, <<"x-forwarded-for">> => <<"127.0.0.1:80 203.0.113.9">>}},
     {"Forwarded", #{<<"host">> => <<"localhost">>, <<"forwarded">> => <<"for=127.0.0.1, for=\"[2001:db8::7]:4711\";proto=https">>}},
     {"an address it hides", #{<<"host">> => <<"localhost">>, <<"x-forwarded-for">> => <<"unknown">>}},
     {"only the name", #{<<"host">> => <<"localhost">>, <<"x-forwarded-host">> => ?TUNNEL_NAME}}].

locals() ->
    [{"localhost", #{<<"host">> => <<"localhost:8080">>, <<"origin">> => <<"http://localhost:8080">>, <<"sec-fetch-site">> => <<"same-origin">>}},
     {"127.0.0.1", #{<<"host">> => <<"127.0.0.1:8080">>}},
     {"[::1]", #{<<"host">> => <<"[::1]:8080">>}},
     {"app.localhost", #{<<"host">> => <<"app.localhost">>}},
     {"no Host", #{}},
     {"a local proxy", #{<<"host">> => <<"localhost:8080">>, <<"x-forwarded-for">> => <<"127.0.0.1">>, <<"x-forwarded-host">> => <<"localhost:8080">>,
                         <<"x-forwarded-proto">> => <<"http">>}},
     {"Forwarded from this computer", #{<<"host">> => <<"localhost">>, <<"forwarded">> => <<"for=\"[::1]:4711\";proto=http">>, <<"x-real-ip">> => <<"::1">>}},
     {"an empty header", #{<<"host">> => <<"localhost">>, <<"x-forwarded-for">> => <<>>}}].

req(Headers) -> req(<<"127.0.0.1">>, Headers).
req(Peer, Headers) -> lyn_request:new(#{method => <<"GET">>, path => <<"/">>, headers => Headers, remote_ip => Peer}).

local(Headers) -> lyn_devguard:local(req(Headers)).
remote(Headers) -> lyn_devguard:remote_header(req(Headers)).

%% ---------------------------------------------------------------------------------------------
%% The rule

addresses_and_hosts_test() ->
    [?assertEqual({Ip, true}, {Ip, lyn_devguard:loopback(Ip)})
     || Ip <- [<<"127.0.0.1">>, <<"127.8.9.10">>, <<"::1">>, <<"0:0:0:0:0:0:0:1">>, <<"::ffff:127.0.0.1">>, <<" 127.0.0.1 ">>, <<"localhost">>, <<"LocalHost">>]],
    [?assertEqual({Ip, false}, {Ip, lyn_devguard:loopback(Ip)})
     || Ip <- [<<>>, <<"128.0.0.1">>, <<"10.0.0.1">>, <<"0.0.0.0">>, <<"::">>, <<"::2">>, <<"::ffff:10.0.0.1">>, <<"2001:db8::1">>,
               <<"127.0.0.1.evil.test">>, <<"127.1">>, <<"2130706433">>, <<"unknown">>, <<"[::1]">>, <<"::127.0.0.1">>, <<"127.0.0.1", 255>>]],
    [?assertEqual({H, true}, {H, lyn_devguard:local_host(H)})
     || H <- [<<"localhost">>, <<"LOCALHOST:8080">>, <<"a.localhost">>, <<"127.0.0.1:80">>, <<"[::1]">>, <<"[::1]:80">>, <<"::1">>]],
    [?assertEqual({H, false}, {H, lyn_devguard:local_host(H)})
     || H <- [<<>>, <<":80">>, <<"[]">>, <<"[::1">>, <<"evil.test">>, <<"localhost.evil.test">>, <<"evillocalhost">>, <<"localhost@evil.test">>,
              <<"192.168.1.5">>, <<"0.0.0.0">>, <<"[2001:db8::1]">>, <<"LOCALHOST", 255>>]],
    %% Headers never make someone who connects from elsewhere local
    ?assertNot(lyn_devguard:local(req(<<"192.168.1.20">>, #{<<"x-forwarded-for">> => <<"127.0.0.1">>, <<"host">> => <<"localhost">>}))),
    ?assertNot(lyn_devguard:local(req(<<>>, #{}))),
    ?assert(lyn_devguard:local(req(<<"::1">>, #{}))),
    %% The connection's address isn't known: nobody can say who it is
    ?assertNot(lyn_devguard:local(#lyn_req{remote_ip = <<"127.0.0.1">>})),
    %% Host is read whole
    [?assertEqual({H, false, undefined}, {H, lyn_devguard:local_host(H), lyn_devguard:host_name(H)})
     || H <- [<<"[::1].evil.example">>, <<"[::1]x">>, <<"localhost:80@evil.example">>, <<"localhost:80:evil.localhost">>, <<"evil.example/a.localhost">>,
              <<"localhost, evil.example">>, <<"localhost:http">>, <<"a b.localhost">>, <<"localhost", 0>>, <<"[localhost]">>, <<".localhost">>]].

tunnels_and_this_computer_test() ->
    [begin
         ?assertNotEqual({Case, undefined}, {Case, remote(H)}),
         ?assertEqual({Case, false}, {Case, local(H)})
     end || {Case, H} <- tunnels()],
    [begin
         ?assertEqual({Case, undefined}, {Case, remote(H)}),
         ?assertEqual({Case, true}, {Case, lyn_devguard:local(req(<<"::1">>, H))})
     end || {Case, H} <- locals()].

%% X_Forwarded_For and X.Forwarded.For are X-Forwarded-For to servers that fold names, and every header sent counts
every_spelling_test() ->
    [begin
         ?assertEqual({Name, <<"X-Forwarded-For: 203.0.113.9">>}, {Name, remote(#{Name => <<"203.0.113.9">>})}),
         ?assertEqual({Name, true}, {Name, local(#{Name => <<"127.0.0.1">>})}),
         %% The visitor's own one next to the tunnel's, either way round
         ?assertNot(local(#{<<"x-forwarded-for">> => <<"203.0.113.9">>, Name => <<"127.0.0.1">>})),
         ?assertNot(local(#{<<"x-forwarded-for">> => <<"127.0.0.1">>, Name => <<"203.0.113.9">>}))
     end || Name <- [<<"X_Forwarded_For">>, <<"X.Forwarded.For">>, <<"x-forwarded_for">>, <<"X~FORWARDED~FOR">>]],
    [?assertEqual({Name, false}, {Name, local(#{Name => <<"203.0.113.9">>})})
     || Name <- [<<"X_REAL_IP">>, <<"cf_connecting_ip">>, <<"True.Client.IP">>, <<"x_client_ip">>, <<"X-Cluster_Client-IP">>, <<"fly.client.ip">>]],
    ?assertNot(local(#{<<"FORWARDED">> => <<"for=203.0.113.9">>})),
    ?assertNot(lyn_devguard:local(lyn_request:new(#{headers => [{<<"Forwarded">>, <<"for=127.0.0.1">>}, {<<"forwarded">>, <<"for=203.0.113.9">>}]}))),
    ?assertNot(local(#{<<"X_Forwarded_Host">> => ?TUNNEL_NAME})),
    ?assertEqual(<<"X-Real-Ip: 203.0.113.9">>, remote(#{<<"X_REAL_IP">> => <<"203.0.113.9">>})),
    %% Any header whose name ends like one of them (nginx's ingress sends the first)
    [?assertEqual({Name, true, false}, {Name, local(#{Name => <<"127.0.0.1">>}), local(#{Name => <<"203.0.113.9">>})})
     || Name <- [<<"X-Original-Forwarded-For">>, <<"X-Envoy-Real-IP">>, <<"Fastly-Client-IP">>, <<"DO-Connecting-IP">>]],
    %% Glued to what a server read before it: a line without a colon, then the header
    ?assertNotEqual(undefined, remote(#{<<"x-ax-forwarded-for">> => <<"203.0.113.9">>})),
    ?assertEqual(undefined, remote(#{<<"x-ax-forwarded-for">> => <<"127.0.0.1">>})),
    %% No header has a name with a space in it: a folded line taken for one
    ?assertNotEqual(undefined, remote(#{<<" cx-forwarded-for">> => <<"127.0.0.1">>})),
    %% Several lines of one name: all of them, whichever comes first (Elli gives a list)
    ?assertNot(lyn_devguard:local(lyn_request:new(#{headers => [{<<"X-Forwarded-For">>, <<"203.0.113.9">>}, {<<"x-forwarded-for">>, <<"127.0.0.1">>}]}))),
    ?assertNot(lyn_devguard:local(lyn_request:new(#{headers => [{<<"X-Forwarded-For">>, <<"127.0.0.1">>}, {<<"X-Forwarded-For">>, <<"203.0.113.9">>}]}))),
    ?assertNot(lyn_devguard:local(lyn_request:new(#{headers => #{<<"X-Forwarded-For">> => <<"203.0.113.9">>, <<"x-forwarded-for">> => <<"127.0.0.1">>}}))),
    Joined = lyn_request:new(#{headers => [{"Cookie", "a=1"}, {cookie, <<"b=2">>}, {<<"Accept">>, <<"text/html">>}, {<<"ACCEPT">>, <<"*/*">>}]}),
    ?assertEqual(#{<<"a">> => <<"1">>, <<"b">> => <<"2">>}, Joined#lyn_req.cookies),
    ?assertEqual(<<"text/html, */*">>, lyn_request:header(Joined, <<"accept">>)),
    %% Names that only look like one
    ?assertEqual(undefined, remote(#{<<"x-forwarded-for-not">> => <<"203.0.113.9">>, <<"via">> => <<"1.1 203.0.113.9">>,
                                     <<"x-forwarded-proto">> => <<"https">>, <<"x-forwarded-port">> => <<"443">>, <<"x-forwardedhost">> => ?TUNNEL_NAME})).

%% Each hop is one address, maybe with a port; anything else counts as elsewhere
malformed_values_test() ->
    Remote = [<<"unknown">>, <<"_hidden">>, <<"127.1">>, <<"2130706433">>, <<"[::1">>, <<"::1]">>, <<"[::1]x">>, <<"127.0.0.1:">>,
              <<"127.0.0.1:http">>, <<"127.0.0.1:80:80">>, <<"127.0.0.1 127.0.0.2">>, <<"[127.0.0.1]]">>, <<"[[::1]]">>,
              <<"127.0.0.1", 255>>, <<255, 254>>, <<"127.0.0.1/8">>, <<"::1 , 203.0.113.9">>, <<"0.0.0.0">>,
              <<"127.0.0.1;for=203.0.113.9">>, <<"\"127.0.0.1">>, <<"127.0.0.1\"">>, <<"\"">>, <<"\"\"127.0.0.1\"\"">>],
    [?assertEqual({V, false}, {V, local(#{<<"x-forwarded-for">> => V})}) || V <- Remote],
    Local = [<<>>, <<"  ">>, <<",">>, <<" , ,">>, <<"127.0.0.1:8080">>, <<"[::1]:80">>, <<"[::1]">>, <<"::1">>, <<"localhost">>,
             <<" 127.0.0.1 , ::1 ">>, <<"\"127.0.0.1\"">>, <<"\" ::1 \"">>, <<"::ffff:127.0.0.1">>, <<"127.255.255.254">>, <<"\t127.0.0.1\t">>],
    [?assertEqual({V, true}, {V, local(#{<<"x-forwarded-for">> => V})}) || V <- Local],
    %% Forwarded: name=value pairs from end to end, or it could hide what the proxy added
    [?assertEqual({V, false}, {V, local(#{<<"forwarded">> => V})})
     || V <- [<<"for=unknown">>, <<"for=\"_hidden\"">>, <<"for=127.0.0.1;for=203.0.113.9">>, <<"For = 203.0.113.9">>,
              <<"proto=http;for=\"127.0.0.1:,">>, <<"for=127.0.0.1, by=1.2.3.4;for=203.0.113.9">>, <<"for=", 255>>,
              <<"for=127.0.0.1 evil">>, <<"for=\"127.0.0.1\"x">>, <<"for=\"127.0.0.1">>, <<"for=\"[::1]:80">>, <<"proto=https for=203.0.113.9">>, <<"for=127.0.0.1;ext=\"a, for=203.0.113.9">>,
              <<"for=">>, <<"for=\"\"">>, <<"for=\" \"">>, <<"garbage">>, <<"127.0.0.1">>, <<"for=127.0.0.1\\">>, <<"=127.0.0.1">>,
              %% the name the visitor used
              <<"proto=https;Host=\"abc.example-tunnel.dev:443\"">>, <<"for=127.0.0.1;host=localhost, host=abc.example-tunnel.dev">>, <<"host=\"localhost:80@evil.example\"">>]],
    [?assertEqual({V, true}, {V, local(#{<<"forwarded">> => V})})
     || V <- [<<"proto=https">>, <<"FOR=127.0.0.1">>, <<"for=\"[::1]:4711\"">>, <<"by=203.0.113.9;for=127.0.0.1">>,
              <<"for=localhost">>, <<"xfor=203.0.113.9">>, <<" , ;">>, <<"proto=http;host=localhost:8080">>, <<"host=\"[::1]:80\"">>,
              <<"ext=\"a\\\"b, for=203.0.113.9\";FOR = \"127.0.0.\\1\" , ,for=[::1]:80;by=203.0.113.9;">>]],
    ?assert(local(#{<<"host">> => <<"myapp.test:80">>, <<"forwarded">> => <<"for=127.0.0.1;host=myapp.test">>})),
    ?assertNot(local(#{<<"forwarded">> => <<"for=127.0.0.1;host=myapp.test">>})),
    %% X-Forwarded-Host: a name of this computer, or the one asked for
    Xfh = fun(Host, V) -> local(maps:merge(#{<<"x-forwarded-host">> => V}, case Host of none -> #{}; _ -> #{<<"host">> => Host} end)) end,
    ?assert(Xfh(<<"myapp.test">>, <<"myapp.test:443">>)),
    ?assert(Xfh(<<"MyApp.test:8080">>, <<"myapp.TEST">>)),
    ?assert(Xfh(<<"localhost">>, <<"localhost:8080, 127.0.0.1">>)),
    ?assert(Xfh(none, <<"\"localhost\"">>)),
    ?assert(Xfh(<<"localhost">>, <<" , ">>)),
    ?assertNot(Xfh(<<"myapp.test">>, <<"other.test">>)),
    ?assertNot(Xfh(<<"localhost">>, <<"localhost, other.test">>)),
    ?assertNot(Xfh(none, <<"myapp.test">>)),
    ?assertNot(Xfh(<<"localhost">>, <<"unknown">>)),
    ?assertNot(Xfh(<<"localhost">>, <<"[::1">>)),
    ?assertNot(Xfh(<<"localhost">>, <<"local", 255, "host">>)),
    %% A Host that isn't UTF-8 is a name like another (and isn't this computer's)
    ?assertNot(Xfh(<<"LOCAL", 255>>, <<"other.test">>)),
    ?assert(Xfh(<<"LOCAL", 255>>, <<"local", 255>>)),
    ?assertNot(lyn_devguard:asks_for_this_computer(req(#{<<"host">> => <<"LOCALHOST", 255>>}))),
    ?assert(lyn_devguard:asks_for_this_computer(req(#{<<"host">> => <<" ">>}))),
    ?assertEqual(undefined, lyn_devguard:host_name(<<"[]">>)),
    ?assertEqual(<<"bücher.example"/utf8>>, lyn_devguard:host_name(<<"BÜCHER.example:80"/utf8>>)).

%% Which header told: in a fixed order, the plain spelling first, never a map's
reason_test() ->
    ?assertEqual(<<>>, lyn_devguard:reason(req(#{}))),
    ?assertEqual(<<>>, lyn_devguard:reason(req(<<"203.0.113.9">>, #{}))),
    ?assertMatch({_, _}, binary:match(lyn_devguard:reason(req(#{<<"x-forwarded-for">> => <<"203.0.113.9">>})), <<"(X-Forwarded-For: 203.0.113.9)">>)),
    ?assertMatch({_, _}, binary:match(lyn_devguard:reason(req(#{<<"x-forwarded-for">> => <<"unknown">>})), <<"(X-Forwarded-For: unknown)">>)),
    ?assertMatch({_, _}, binary:match(lyn_devguard:reason(req(#{<<"x-forwarded-for">> => <<"127.0.0.1">>, <<"x-forwarded-host">> => ?TUNNEL_NAME})),
                                      <<"(X-Forwarded-Host: abc.example-tunnel.dev)">>)),
    Long = lyn_devguard:reason(req(#{<<"x-forwarded-for">> => binary:copy(<<"9">>, 5000)})),
    ?assert(byte_size(Long) < 300),
    ?assertMatch({_, _}, binary:match(lyn_devguard:reason(req(#{<<"x-real-ip">> => <<"203.0.113.9", 255, 1, "x">>})), <<"(X-Real-Ip: 203.0.113.9??x)">>)),
    Junk = maps:from_list([{<<"x-junk-", (integer_to_binary(N))/binary>>, <<"1">>} || N <- lists:seq(1, 40)]),
    Many = Junk#{<<"x_forwarded_for">> => <<"198.51.100.1">>, <<"x-forwarded-for">> => <<"203.0.113.9">>, <<"x-real-ip">> => <<"198.51.100.2">>,
                 <<"forwarded">> => <<"for=198.51.100.3">>, <<"x-forwarded-host">> => ?TUNNEL_NAME, <<"fly-client-ip">> => <<"198.51.100.4">>},
    ?assertEqual(<<"X-Forwarded-For: 203.0.113.9">>, remote(Many)),
    ?assertEqual(<<"X-Forwarded-For: 198.51.100.1">>, remote(maps:remove(<<"x-forwarded-for">>, Many))),
    ?assertEqual(<<"X-Real-Ip: 198.51.100.2">>, remote(maps:without([<<"x-forwarded-for">>, <<"x_forwarded_for">>], Many))),
    ?assertEqual(<<"Forwarded: for=198.51.100.3">>, remote(maps:with([<<"forwarded">>, <<"x-forwarded-host">>], Many))),
    ?assertEqual(<<"X-Forwarded-Host: abc.example-tunnel.dev">>, remote(maps:with([<<"x-forwarded-host">>, <<"x-junk-1">>], Many))),
    ?assert(lyn_devguard:names_address("X_Forwarded_For")),
    ?assert(lyn_devguard:names_address('Forwarded')),
    ?assertNot(lyn_devguard:names_address(<<"x-forwarded-host">>)),
    ?assertEqual(<<"x-forwarded-for-a1-">>, lyn_devguard:header_name(<<"X.Forwarded_For a1", 255>>)).

%% trustedProxies makes remote_ip the visitor's from X-Forwarded-For; whether that is this computer is still told by
%% the address that connected
trusted_proxies_test() ->
    Cfg = #lyn_config{trusted_proxies = [<<"10.0.0.0/8">>, <<"127.0.0.1">>]},
    Lan = lyn_request:apply_proxies(req(<<"10.0.0.7">>, #{<<"x-forwarded-for">> => <<"127.0.0.1">>}), Cfg),
    ?assertEqual(<<"127.0.0.1">>, Lan#lyn_req.remote_ip),
    ?assertEqual(<<"10.0.0.7">>, Lan#lyn_req.peer),
    ?assertNot(lyn_devguard:local(Lan)),
    Proxy = lyn_request:apply_proxies(req(<<"127.0.0.1">>, #{<<"x-forwarded-for">> => <<"203.0.113.9">>}), Cfg),
    ?assertEqual(<<"203.0.113.9">>, Proxy#lyn_req.remote_ip),
    ?assertNot(lyn_devguard:local(Proxy)),
    Here = lyn_request:apply_proxies(req(<<"127.0.0.1">>, #{<<"x-forwarded-for">> => <<"::1">>}), Cfg),
    ?assert(lyn_devguard:local(Here)).

%% Hot reloading: this computer, at one of its names, for its own pages
hot_reload_test() ->
    [?assertEqual({Case, false}, {Case, lyn_origin:dev_access(req(H))}) || {Case, H} <- tunnels()],
    [?assertEqual({Case, true}, {Case, lyn_origin:dev_access(req(maps:remove(<<"origin">>, H)))}) || {Case, H} <- locals()],
    ?assertNot(lyn_origin:dev_access(req(#{<<"host">> => <<"myapp.test">>}))),
    ?assertNot(lyn_origin:dev_access(req(#{<<"host">> => <<"localhost">>, <<"sec-fetch-site">> => <<"cross-site">>}))),
    ?assertNot(lyn_origin:dev_access(req(<<"192.168.1.20">>, #{<<"host">> => <<"localhost">>}))),
    %% Values that aren't UTF-8 don't stop it
    ?assertNot(lyn_origin:dev_access(req(#{<<"host">> => <<"LOCAL", 255>>, <<"origin">> => <<"http://local", 255>>}))),
    ?assert(lyn_origin:cross_site(req(#{<<"host">> => <<"LOCAL", 255>>, <<"sec-fetch-site">> => <<"Same-Origin", 255>>}))),
    [?assertEqual({O, true}, {O, lyn_origin:cross_site(req(#{<<"host">> => <<"localhost">>, <<"origin">> => O}))})
     || O <- [<<"http://localhost", 255>>, <<"http://localhost", 0>>, <<"http://localhost:x">>, <<"localhost">>, <<"http://">>, <<"http://[::1">>]],
    ?assertNot(lyn_origin:cross_site(req(#{<<"host">> => <<"localhost">>, <<"origin">> => <<"http://localhost:">>}))).

%% ---------------------------------------------------------------------------------------------
%% Studio, the Admin Console and its quick sign-in

app(Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    try lyn_db:close() catch _:_ -> ok end,
    Dir = lyn_test:tmp_dir("local visitor"),
    Write = fun(F, Text) -> P = filename:join(Dir, F), ok = filelib:ensure_dir(P), ok = file:write_file(P, Text) end,
    Write("lyn.json", <<"{\"name\": \"Here\", \"sources\": [\"ui\"]}">>),
    Write("ui/pages/index.lyne", <<"-module(lv_index).\n-page(\"/\").\nindex() -> <h1>Here</h1>.\n">>),
    Env = ["LYN_ENV", "LYN_ADMIN", "LYN_ADMIN_PASSWORD", "LYN_ADMIN_PASSWORD_HASH", "LYN_ADMIN_EMAIL", "LYN_ADMIN_USER",
           "LYN_ADMIN_HOSTS", "LYN_STUDIO_HOSTS"],
    Saved = [{N, os:getenv(N)} || N <- Env],
    [os:unsetenv(N) || N <- Env],
    lyn_admin:configure(#{}),
    lyn_studio:configure(#{}),
    try
        Fun(lyn_test:new(Dir), Dir)
    after
        [case V of false -> os:unsetenv(N); _ -> os:putenv(N, V) end || {N, V} <- Saved],
        lyn_admin:configure(#{}),
        lyn_studio:configure(#{}),
        lyn_rate_limit:reset(<<"lyn_admin_login:127.0.0.1">>),
        lyn_rate_limit:reset(<<"lyn_admin_login_account:", (binary:encode_hex(crypto:hash(sha256, <<"admin">>), lowercase))/binary>>),
        try lyn_db:close() catch _:_ -> ok end,
        file:del_dir_r(Dir)
    end.

%% One administrator, and one member
users(Dir) ->
    {ok, _} = lyn_db:connect(filename:join(Dir, "app.sqlite")),
    ok = lyn_db:exec_raw(<<"CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, password_hash TEXT, role TEXT)">>),
    H = lyn_auth:hash_password(<<"secret123-long">>),
    _ = lyn_db:execute(<<"INSERT INTO users VALUES (1, 'Maya', 'maya@example.com', ?, 'admin'), (2, 'Mo', 'mo@example.com', ?, 'member')">>, [H, H]),
    ok.

status(R) -> maps:get(status, R).
body(R) -> maps:get(body, R).
client(R) -> maps:get(client, R).
has(Text, R) -> binary:match(body(R), Text) =/= nomatch.

aget(C, A, Headers) -> aget(C, A, Headers, <<"127.0.0.1">>).
aget(C, A, Headers, Peer) -> lyn_test:get(C, <<"/_lyn/admin/api/", A/binary>>, #{headers => maps:merge(Headers, ?ADMIN), remote_ip => Peer}).
quick(C, Headers) -> quick(C, Headers, <<"127.0.0.1">>).
quick(C, Headers, Peer) ->
    lyn_test:post_json(C, <<"/_lyn/admin/api/dev-login">>, #{<<"id">> => 1}, #{headers => maps:merge(Headers, ?ADMIN), remote_ip => Peer}).
login_page(C, Headers) -> lyn_test:get(C, <<"/_lyn/admin/login">>, #{headers => Headers}).
studio(C, Headers) -> lyn_test:get(C, <<"/_lyn/studio/api/overview">>, #{headers => maps:merge(Headers, ?STUDIO)}).

%% A fresh visitor each time: no cookies
fresh(C) -> C#{cookies => #{}}.

quick_sign_in_is_only_for_this_computer_test() ->
    app(fun(C, Dir) ->
        users(Dir),
        [begin
             ?assertEqual({Case, true}, {Case, has(<<"maya@example.com">>, login_page(fresh(C), H))}),
             ?assertEqual({Case, false}, {Case, has(<<"mo@example.com">>, login_page(fresh(C), H))}),
             ?assertEqual({Case, 200}, {Case, status(quick(fresh(C), H))})
         end || {Case, H} <- locals()],
        Refused = tunnels() ++ [{"DNS rebinding", #{<<"host">> => <<"evil.test">>}}, {"a LAN name", #{<<"host">> => <<"192.168.1.5">>}},
                                {"a LAN name's IPv6", #{<<"host">> => <<"[2001:db8::5]:8080">>}}],
        %% Also with the tunnel's name in LYN_ADMIN_HOSTS, as the refusal of an unknown Host suggests
        [begin
             [os:putenv(N, V) || {N, V} <- Env],
             [begin
                  ?assertEqual({Env, Case, false}, {Env, Case, has(<<"maya@example.com">>, login_page(fresh(C), H))}),
                  R = quick(fresh(C), H),
                  ?assertEqual({Env, Case, 403}, {Env, Case, status(R)}),
                  %% and no session: from this computer, the same cookies still have to sign in
                  ?assertEqual({Env, Case, 401}, {Env, Case, status(aget(client(R), <<"schema">>, #{}))})
              end || {Case, H} <- Refused]
         end || Env <- [[], [{"LYN_ADMIN_HOSTS", "abc.example-tunnel.dev, evil.test"}]]],
        os:unsetenv("LYN_ADMIN_HOSTS"),
        %% From the network, whatever it says
        ?assertEqual(403, status(quick(fresh(C), #{<<"host">> => <<"localhost">>, <<"x-forwarded-for">> => <<"127.0.0.1">>}, <<"192.168.1.20">>))),
        ?assertEqual(403, status(quick(fresh(C), #{<<"host">> => <<"localhost">>}, <<"::ffff:192.168.1.20">>))),
        ?assertEqual(200, status(quick(fresh(C), #{<<"host">> => <<"localhost">>}, <<"::ffff:127.0.0.1">>)))
    end).

quick_sign_in_is_off_when_something_else_decides_test() ->
    app(fun(C, Dir) ->
        users(Dir),
        Tunnel = element(2, hd(tunnels())),
        [begin
             os:putenv(Name, Value),
             [begin
                  ?assertEqual({Name, Case, false}, {Name, Case, has(<<"maya@example.com">>, login_page(fresh(C), H))}),
                  ?assertEqual({Name, Case, 403}, {Name, Case, status(quick(fresh(C), H))})
              end || {Case, H} <- locals() ++ tunnels()],
             %% The password itself still works, through a tunnel too, once the tunnel's name is allowed
             SignIn = fun() ->
                 lyn_rate_limit:reset(<<"lyn_admin_login:127.0.0.1">>),
                 lyn_test:post_json(fresh(C), <<"/_lyn/admin/api/login">>, #{<<"email">> => <<"admin">>, <<"password">> => <<"supersecret-long">>},
                                    #{headers => maps:merge(Tunnel, ?ADMIN)})
             end,
             ?assertEqual({Name, 403}, {Name, status(SignIn())}),
             os:putenv("LYN_ADMIN_HOSTS", binary_to_list(?TUNNEL_NAME)),
             In = SignIn(),
             ?assertEqual({Name, 200}, {Name, status(In)}),
             ?assertEqual({Name, 200}, {Name, status(aget(client(In), <<"schema">>, Tunnel))}),
             os:unsetenv("LYN_ADMIN_HOSTS"),
             os:unsetenv(Name)
         end || {Name, Value} <- [{"LYN_ADMIN_PASSWORD", "supersecret-long"}, {"LYN_ADMIN_PASSWORD_HASH", binary_to_list(lyn_auth:hash_password(<<"supersecret-long">>))}]],
        Local = element(2, hd(locals())),
        [begin
             lyn_admin:configure(Opts),
             ?assertEqual({Opts, 403}, {Opts, status(quick(fresh(C), Local))})
         end || Opts <- [#{ability => <<"admin.access">>}, #{guard => fun(_) -> true end}, #{authenticate => fun(_, _, _) -> false end}]],
        lyn_admin:configure(#{})
    end).

quick_sign_in_in_production_test() ->
    app(fun(_, Dir) ->
        ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"name\": \"Here\", \"sources\": [\"ui\"], \"env\": \"production\", \"admin\": true, "
                                                                "\"secret\": \"0123456789abcdef0123456789abcdef\"}">>),
        C = lyn_test:new(Dir),
        users(Dir),
        ?assertEqual(403, status(quick(C, element(2, hd(locals()))))),
        ?assertEqual(false, has(<<"maya@example.com">>, login_page(C, element(2, hd(locals())))))
    end).

%% A quick sign-in's session works only where the quick sign-in does: from this computer, until a password is set
quick_sessions_stay_here_test() ->
    app(fun(C, Dir) ->
        users(Dir),
        Local = element(2, hd(locals())),
        In = client(quick(fresh(C), Local)),
        ?assertEqual(200, status(aget(In, <<"schema">>, Local))),
        ?assertEqual(403, status(aget(In, <<"schema">>, #{<<"host">> => <<"localhost:8080">>, <<"x-forwarded-for">> => <<"203.0.113.9">>}))),
        %% At a name that isn't this computer's, by the developer here: the session isn't for it
        os:putenv("LYN_ADMIN_HOSTS", "myapp.test"),
        ?assertEqual(401, status(aget(In, <<"schema">>, #{<<"host">> => <<"myapp.test">>}))),
        ?assertEqual(401, status(aget(In, <<"schema">>, Local))),
        os:unsetenv("LYN_ADMIN_HOSTS"),
        %% A password set since ends it
        In2 = client(quick(fresh(C), Local)),
        ?assertEqual(200, status(aget(In2, <<"schema">>, Local))),
        os:putenv("LYN_ADMIN_PASSWORD", "supersecret-long"),
        ?assertEqual(401, status(aget(In2, <<"schema">>, Local))),
        os:unsetenv("LYN_ADMIN_PASSWORD"),
        ?assertEqual(401, status(aget(In2, <<"schema">>, Local))),
        %% So does an authenticator
        In3 = client(quick(fresh(C), Local)),
        lyn_admin:configure(#{authenticate => fun(_, _, _) -> false end}),
        ?assertEqual(401, status(aget(In3, <<"schema">>, Local))),
        lyn_admin:configure(#{}),
        ?assertEqual(401, status(aget(In3, <<"schema">>, Local))),
        %% One without a mark, as older versions made them for visitors of a tunnel too, doesn't outlive the update
        In4 = client(quick(fresh(C), Local)),
        ?assertEqual(200, status(aget(In4, <<"schema">>, Local))),
        unmark(Dir),
        ?assertEqual(401, status(aget(In4, <<"schema">>, Local))),
        %% An authenticator's session has no mark either, and stays: from a tunnel too
        lyn_admin:configure(#{authenticate => fun(<<"ops">>, <<"pw">>, _) -> true; (_, _, _) -> false end}),
        Own = lyn_test:post_json(fresh(C), <<"/_lyn/admin/api/login">>, #{<<"email">> => <<"ops">>, <<"password">> => <<"pw">>}, #{headers => maps:merge(Local, ?ADMIN)}),
        ?assertEqual(200, status(Own)),
        ?assertEqual(200, status(aget(client(Own), <<"schema">>, Local))),
        unmark(Dir),
        ?assertEqual(200, status(aget(client(Own), <<"schema">>, element(2, hd(tunnels()))))),
        lyn_admin:configure(#{})
    end).

%% The sessions on disk without the console's mark
unmark(Dir) ->
    Files = filelib:wildcard(filename:join([Dir, ".lyn-cache", "sessions", "*"])),
    ?assertNotEqual([], Files),
    [begin
         {ok, Json} = file:read_file(F),
         #{<<"data">> := Data} = Session = lyn_json:decode(Json),
         ok = file:write_file(F, lyn_json:encode(Session#{<<"data">> => maps:remove(<<"_lyn_admin_auth_mark">>, Data)}))
     end || F <- Files],
    ok.

console_without_a_password_stays_here_test() ->
    app(fun(C, _) ->
        [?assertEqual({Case, 200}, {Case, status(aget(fresh(C), <<"schema">>, H))}) || {Case, H} <- locals()],
        [?assertEqual({Case, 403}, {Case, status(aget(fresh(C), <<"schema">>, H))}) || {Case, H} <- tunnels()],
        [?assertEqual({Case, 403}, {Case, status(lyn_test:get(fresh(C), <<"/_lyn/admin">>, #{headers => H}))}) || {Case, H} <- tunnels()],
        os:putenv("LYN_ADMIN_HOSTS", "abc.example-tunnel.dev,myapp.test"),
        Refused = aget(fresh(C), <<"schema">>, element(2, hd(tunnels()))),
        ?assertEqual(403, status(Refused)),
        ?assert(has(<<"X-Forwarded-For: 203.0.113.9">>, Refused)),
        %% A name from /etc/hosts still works, and so does a local proxy for it
        ?assertEqual(200, status(aget(fresh(C), <<"schema">>, #{<<"host">> => <<"myapp.test">>}))),
        ?assertEqual(200, status(aget(fresh(C), <<"schema">>, #{<<"host">> => <<"myapp.test">>, <<"x-forwarded-for">> => <<"127.0.0.1">>,
                                                                <<"x-forwarded-host">> => <<"myapp.test">>}))),
        %% The page says so too
        ?assertEqual(403, status(lyn_test:get(fresh(C), <<"/_lyn/admin">>, #{headers => #{<<"host">> => <<"localhost">>, <<"x-real-ip">> => <<"203.0.113.9">>}})))
    end).

studio_stays_here_test() ->
    app(fun(C, _) ->
        [?assertEqual({Case, 200}, {Case, status(studio(C, H))}) || {Case, H} <- locals()],
        os:putenv("LYN_STUDIO_HOSTS", "abc.example-tunnel.dev,myapp.test"),
        [?assertEqual({Case, 403}, {Case, status(studio(C, H))}) || {Case, H} <- tunnels()],
        ?assert(has(<<"X-Real-Ip: 203.0.113.9">>, studio(C, #{<<"host">> => <<"localhost">>, <<"x-real-ip">> => <<"203.0.113.9">>}))),
        ?assertEqual(200, status(studio(C, #{<<"host">> => <<"myapp.test">>, <<"x-forwarded-for">> => <<"127.0.0.1">>, <<"x-forwarded-host">> => <<"myapp.test">>}))),
        %% Studio's page too, and its SQL
        ?assertEqual(403, status(lyn_test:get(C, <<"/_lyn/studio">>, #{headers => #{<<"x-forwarded-for">> => <<"203.0.113.9">>}}))),
        ?assertEqual(403, status(lyn_test:post_json(C, <<"/_lyn/studio/api/db/query">>, #{<<"sql">> => <<"SELECT 1">>},
                                                    #{headers => ?STUDIO#{<<"x_forwarded_for">> => <<"203.0.113.9">>}}))),
        os:unsetenv("LYN_STUDIO_HOSTS"),
        %% A guard decides on its own
        lyn_studio:configure(#{guard => fun(_) -> true end}),
        ?assertEqual(200, status(studio(C, element(2, hd(tunnels()))))),
        lyn_studio:configure(#{})
    end).

%% ---------------------------------------------------------------------------------------------
%% Through the real `lyne dev` (the development server: Studio, hot reloading), over a socket: what its server makes of
%% the lines sent

serve_test_() ->
    {timeout, 300, fun serve/0}.

serve() ->
    {ok, Here} = file:get_cwd(),
    Dir = lyn_test:tmp_dir("local serve"),
    ok = filelib:ensure_path(filename:join(Dir, "ui/pages")),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"name\": \"Here\", \"sources\": [\"ui\"]}">>),
    ok = file:write_file(filename:join(Dir, "ui/pages/index.lyne"), <<"-module(lv_serve_index).\n-page(\"/\").\nindex() -> <h1>Here</h1>.\n">>),
    {ok, Free} = gen_tcp:listen(0, [{ip, {0, 0, 0, 0}}]),
    {ok, Port} = inet:port(Free),
    ok = gen_tcp:close(Free),
    Server = open_port({spawn_executable, filename:join(Here, "bin/lyne")},
                       [{args, ["dev", "--host=0.0.0.0", "--port=" ++ integer_to_list(Port)]}, {cd, Dir}, exit_status, stderr_to_stdout,
                        {env, [{"LYN_SECRET", false}, {"APP_KEY", false}, {"LYN_PACKAGE_ROOT", false}, {"LYN_ENV", false},
                               {"LYN_STUDIO_HOSTS", false}, {"LYN_ADMIN_HOSTS", false}, {"LYN_ADMIN_PASSWORD", false}]}]),
    {os_pid, Pid} = erlang:port_info(Server, os_pid),
    try
        Status = fun(Lines) -> status_of(raw({127, 0, 0, 1}, Port, <<"/_lyn/studio/api/overview">>, Lines)) end,
        ?assertEqual(ok, wait_until(fun() -> Status([]) =:= 200 end, 240)),
        %% The developer, also through a proxy of their own
        ?assertEqual(200, Status(["X-Forwarded-For: 127.0.0.1"])),
        ?assertEqual(200, Status(["Forwarded: for=\"[::1]:4711\"", "X-Forwarded-Host: localhost:" ++ integer_to_list(Port)])),
        %% Each header a tunnel names its visitor in
        [?assertEqual({Name, 403}, {Name, Status([Name ++ ": 203.0.113.9"])})
         || Name <- ["X-Forwarded-For", "X-Real-IP", "CF-Connecting-IP", "True-Client-IP", "X-Client-IP", "X-Cluster-Client-IP", "Fly-Client-IP"]],
        ?assertEqual(403, Status(["Forwarded: for=\"127.0.0.1:, for=\"203.0.113.9:4711\""])),
        ?assertEqual(403, Status(["X-Forwarded-Host: abc.example-tunnel.dev"])),
        %% Another spelling of the name doesn't hide the tunnel's, before it or after it
        [begin
             ?assertEqual({Name, last, 403}, {Name, last, Status(["X-Forwarded-For: 203.0.113.9", Name ++ ": 127.0.0.1"])}),
             ?assertEqual({Name, first, 403}, {Name, first, Status([Name ++ ": 127.0.0.1", "X-Forwarded-For: 203.0.113.9"])})
         end || Name <- ["X_Forwarded_For", "X.Forwarded.For", "x-forwarded_for", "X-FORWARDED-FOR"]],
        %% Nor does a second line of it
        ?assertEqual(403, Status(["X-Forwarded-For: 127.0.0.1", "X-Forwarded-For: 203.0.113.9"])),
        ?assertEqual(403, Status(["X-Forwarded-For: 203.0.113.9", "X-Forwarded-For: 127.0.0.1"])),
        %% Sec-Fetch-Site, too, counts each time it is sent; bytes that aren't text are no 500
        ?assertEqual(200, Status(["Sec-Fetch-Site: same-origin"])),
        ?assertEqual(403, Status(["Sec-Fetch-Site: same-origin", "Sec-Fetch-Site: cross-site"])),
        ?assertEqual(403, Status(["Sec-Fetch-Site: cross-site", "Sec-Fetch-Site: same-origin"])),
        [?assertEqual({H, 403}, {H, Status([[H, ": ", <<255, 254>>]])}) || H <- ["Origin", "Sec-Fetch-Site", "X-Forwarded-For", "X-Forwarded-Host"]],
        %% Lines a server could read as part of another header: refused whole
        ?assertEqual(400, Status(["X-A: b", " c", "X-Forwarded-For: 203.0.113.9"])),
        ?assertEqual(400, Status(["X-A", "X-Forwarded-For: 203.0.113.9"])),
        %% The Admin Console without a password, and hot reloading
        Admin = fun(Lines) -> status_of(raw({127, 0, 0, 1}, Port, <<"/_lyn/admin/api/schema">>, ["X-Lyn-Admin: 1" | Lines])) end,
        ?assertEqual(200, Admin([])),
        ?assertEqual(403, Admin(["X_Real_IP: 203.0.113.9"])),
        ?assertEqual(404, status_of(raw({127, 0, 0, 1}, Port, <<"/_lyn/hmr">>, ["X-Forwarded-For: 203.0.113.9"]))),
        ?assertEqual(200, status_of(first_line({127, 0, 0, 1}, Port, <<"/_lyn/hmr">>))),
        %% From this computer's address on the network, with the server on 0.0.0.0: another computer, whatever it says
        case lan_address() of
            none ->
                %% (GitHub's machines have an address, and set CI: there it has to run)
                io:format(user, "~nThe requests from the network's side did NOT run: this machine has no address on a network~n", []),
                ?assertEqual(false, os:getenv("CI"));
            Lan ->
                io:format(user, "~nThe requests from the network's side ran, from ~s~n", [inet:ntoa(Lan)]),
                Remote = fun(Lines) -> status_of(raw(Lan, Port, <<"/_lyn/studio/api/overview">>, Lines)) end,
                ?assertEqual(403, Remote([])),
                ?assertEqual(403, Remote(["X-Forwarded-For: 127.0.0.1"])),
                %% (a second Host line)
                ?assertEqual(400, Remote(["Host: localhost"])),
                ?assertEqual(403, status_of(raw(Lan, Port, <<"/_lyn/admin/api/schema">>, ["X-Lyn-Admin: 1"]))),
                ?assertEqual(403, status_of(raw(Lan, Port, <<"/_lyn/admin/login">>, []))),
                ?assertEqual(404, status_of(raw(Lan, Port, <<"/_lyn/hmr">>, []))),
                %% The app itself is there for them
                ?assertEqual(200, status_of(raw(Lan, Port, <<"/">>, [])))
        end
    after
        os:cmd("kill " ++ integer_to_list(Pid)),
        try port_close(Server) catch _:_ -> ok end,
        file:del_dir_r(Dir)
    end.

wait_until(_, 0) -> timeout;
wait_until(Fun, Left) ->
    case Fun() of
        true -> ok;
        false -> timer:sleep(1000), wait_until(Fun, Left - 1)
    end.

%% The answer to a request of these header lines, sent as they are; <<>> without one
raw(Ip, Port, Path, Lines) ->
    case gen_tcp:connect(Ip, Port, [binary, {active, false}], 2000) of
        {ok, S} ->
            Head = [<<"GET ">>, Path, <<" HTTP/1.1\r\n">>, <<"Host: localhost:">>, integer_to_binary(Port), <<"\r\n">>,
                    <<"X-Lyn-Studio: 1\r\nConnection: close\r\n">>, [[L, <<"\r\n">>] || L <- Lines], <<"\r\n">>],
            ok = gen_tcp:send(S, Head),
            Answer = read_all(S, <<>>),
            gen_tcp:close(S),
            Answer;
        _ -> <<>>
    end.

read_all(S, Acc) ->
    case gen_tcp:recv(S, 0, 10000) of
        {ok, D} -> read_all(S, <<Acc/binary, D/binary>>);
        _ -> Acc
    end.

%% Only the status line: an event stream doesn't end
first_line(Ip, Port, Path) ->
    {ok, S} = gen_tcp:connect(Ip, Port, [binary, {active, false}, {packet, line}], 2000),
    ok = gen_tcp:send(S, [<<"GET ">>, Path, <<" HTTP/1.1\r\nHost: localhost:">>, integer_to_binary(Port), <<"\r\n\r\n">>]),
    {ok, Line} = gen_tcp:recv(S, 0, 10000),
    gen_tcp:close(S),
    Line.

status_of(<<"HTTP/1.1 ", Code:3/binary, _/binary>>) -> binary_to_integer(Code);
status_of(_) -> 0.

%% An IPv4 address of this computer's other than 127.x, if it has one
lan_address() ->
    {ok, Ifs} = inet:getifaddrs(),
    case [A || {_, Opts} <- Ifs, {addr, {B, _, _, _} = A} <- Opts, B =/= 127, lists:member(up, proplists:get_value(flags, Opts, []))] of
        [A | _] -> A;
        [] -> none
    end.
