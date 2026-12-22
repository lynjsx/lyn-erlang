-module(lyn_devguard_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% The checks Studio and the Admin Console make first: Host (DNS rebinding), Origin, where the request came from.

req(Headers) -> lyn_request:new(#{method => <<"GET">>, path => <<"/_lyn/studio">>, headers => Headers, remote_ip => <<"127.0.0.1">>}).

host_name_test() ->
    [?assertEqual({Raw, Want}, {Raw, lyn_devguard:host_name(Raw)})
     || {Raw, Want} <- [{<<"Example.COM:8080">>, <<"example.com">>}, {<<" localhost ">>, <<"localhost">>}, {<<"[::1]:8080">>, <<"::1">>},
                        {<<"[::1]">>, <<"::1">>}, {<<"[]:80">>, undefined}, {<<"[::1">>, undefined}, {<<":8080">>, undefined},
                        {<<"::1">>, <<"::1">>}, {<<"fe80::1">>, <<"fe80::1">>}, {<<>>, undefined}, {<<"   ">>, undefined},
                        {<<"bücher.example"/utf8>>, <<"bücher.example"/utf8>>}]].

allowed_hosts_test() ->
    os:putenv("LYN_DEVGUARD_TEST_HOSTS", "a.example, B.example:1,,[::2]"),
    try
        ?assertEqual([<<"::1">>, <<"::2">>, <<"a.example">>, <<"b.example">>, <<"extra.example">>],
                     lyn_devguard:allowed_hosts("LYN_DEVGUARD_TEST_HOSTS", ["Extra.example:80", <<"[::1]">>, <<>>, <<"a.example">>]))
    after os:unsetenv("LYN_DEVGUARD_TEST_HOSTS") end,
    ?assertEqual([], lyn_devguard:allowed_hosts("LYN_DEVGUARD_TEST_HOSTS", [])).

host_problem_test() ->
    Open = fun(Host) -> lyn_devguard:host_problem(req(#{<<"host">> => Host}), [], true) end,
    [?assertEqual({H, ok}, {H, Open(H)}) || H <- [<<"localhost:3000">>, <<"app.localhost">>, <<"127.0.0.1:8080">>, <<"[::1]:8080">>, <<"10.0.0.5">>]],
    ?assertEqual({refused, <<"evil.example">>}, Open(<<"Evil.Example:80">>)),
    ?assertEqual({refused, <<"localhost.evil.example">>}, Open(<<"localhost.evil.example">>)),
    ?assertEqual({refused, <<"[">>}, Open(<<"[">>)),
    ?assertEqual({refused, <<"xlocalhost">>}, Open(<<"xlocalhost">>)),
    %% No Host at all: no browser sent it
    ?assertEqual(ok, lyn_devguard:host_problem(req(#{}), [], true)),
    ?assertEqual(ok, lyn_devguard:host_problem(#lyn_req{headers = #{<<"host">> => [$x]}}, [<<"a.example">>], true)),
    %% Behind a guard: only the names allowed, and none means no check
    ?assertEqual(ok, lyn_devguard:host_problem(req(#{<<"host">> => <<"anything.example">>}), [], false)),
    ?assertEqual(ok, lyn_devguard:host_problem(req(#{<<"host">> => <<"ok.example:443">>}), [<<"ok.example">>], false)),
    ?assertEqual({refused, <<"localhost">>}, lyn_devguard:host_problem(req(#{<<"host">> => <<"localhost">>}), [<<"ok.example">>], false)).

origin_test() ->
    P = fun(Origin, Host) ->
        H = maps:from_list([{<<"origin">>, Origin} || Origin =/= none] ++ [{<<"host">>, Host} || Host =/= none]),
        lyn_devguard:origin_problem(req(H))
    end,
    Same = [{none, <<"localhost">>}, {<<"null">>, <<"localhost">>}, {<<"http://localhost:3000">>, <<"localhost:3000">>},
            {<<"http://localhost">>, <<"localhost">>}, {<<"https://example.com">>, <<"example.com">>},
            {<<"https://example.com">>, <<"Example.com:443">>}, {<<"HTTP://LOCALHOST:80">>, <<"localhost">>},
            {<<"http://[::1]:8080">>, <<"[::1]:8080">>}, {<<"http://[::1]">>, <<"[::1]">>},
            %% A Host without a port has the Origin's scheme's
            {<<"https://localhost">>, <<"localhost">>}],
    [?assertEqual({O, H, false}, {O, H, P(O, H)}) || {O, H} <- Same],
    Other = [{<<"http://evil.example">>, <<"localhost">>}, {<<"http://localhost:3001">>, <<"localhost:3000">>},
             {<<"https://localhost">>, <<"localhost:80">>}, {<<"not a url">>, <<"localhost">>}, {<<"file:///etc/passwd">>, <<"localhost">>},
             {<<"http://[::1">>, <<"localhost">>}, {<<"http://localhost">>, none}, {<<"http://[::1]:80">>, <<"[::1]:8080">>}],
    [?assertEqual({O, H, true}, {O, H, P(O, H)}) || {O, H} <- Other].

where_from_test() ->
    ?assert(lyn_devguard:cross_site(req(#{<<"sec-fetch-site">> => <<" Cross-Site ">>}))),
    ?assertNot(lyn_devguard:cross_site(req(#{<<"sec-fetch-site">> => <<"same-origin">>}))),
    ?assertNot(lyn_devguard:cross_site(req(#{}))),
    [?assertEqual({Ip, true}, {Ip, lyn_devguard:loopback(Ip)})
     || Ip <- [<<"127.0.0.1">>, <<"127.5.5.5">>, <<"::1">>, <<"::ffff:127.0.0.1">>, <<"localhost">>, "127.0.0.1", localhost]],
    [?assertEqual({Ip, false}, {Ip, lyn_devguard:loopback(Ip)})
     || Ip <- [<<"10.0.0.1">>, <<"::ffff:10.0.0.1">>, <<"::2">>, <<"garbage">>, <<>>, <<"128.0.0.1">>, <<"[::1]">>]],
    %% (lyn_local_visitor_tests: whether a request comes from this computer)
    [?assertNot(lyn_devguard:local(req(#{H => V}))) || {H, V} <- [{<<"x-forwarded-for">>, <<"1.2.3.4">>}, {<<"X-Forwarded-Host">>, <<"1.2.3.4">>},
                                                                {<<"forwarded">>, <<"for=1.2.3.4">>}, {<<"x-real-ip">>, <<"1.2.3.4">>}]],
    ?assert(lyn_devguard:local(req(#{<<"via">> => <<"1.1 proxy">>}))),
    ?assert(lyn_devguard:is_ip(<<"::1">>)),
    ?assertNot(lyn_devguard:is_ip(<<"example.com">>)).
