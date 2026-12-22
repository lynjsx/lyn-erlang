-module(lyn_dev_visitor_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% Studio, hot reloading and source maps are for the developer at this computer (lyn_devguard). A tunnel (ngrok,
%% cloudflared) or a proxy on this computer connects from 127.0.0.1 for visitors anywhere: they get none of it.

-define(TUNNEL_NAME, <<"abc.example-tunnel.dev">>).
-define(REMOTE, <<"203.0.113.9">>).
-define(ADDRESS_HEADERS, ["X-Forwarded-For", "X-Real-IP", "CF-Connecting-IP", "True-Client-IP", "X-Client-IP", "X-Cluster-Client-IP",
                          "Fly-Client-IP", "X-Original-Forwarded-For"]).

%% What the visitors of a tunnel send, when it asks for localhost here
tunnels() ->
    [{Name, #{list_to_binary(Name) => ?REMOTE}} || Name <- ?ADDRESS_HEADERS] ++
    [{Name, #{Name => ?REMOTE}} || Name <- [<<"X_Forwarded_For">>, <<"X.Forwarded.For">>, <<"X~FORWARDED~FOR">>, <<"X_REAL_IP">>, <<"cf_connecting_ip">>]] ++
    [{H, H} || H <- [
        #{<<"forwarded">> => <<"for=203.0.113.9;proto=https">>},
        #{<<"FORWARDED">> => <<"for=127.0.0.1, For = \"[2001:db8::7]:4711\"">>},
        #{<<"x-forwarded-host">> => ?TUNNEL_NAME},
        #{<<"X_Forwarded_Host">> => <<"localhost, abc.example-tunnel.dev">>},
        %% A visitor who says 127.0.0.1, before or after the address the tunnel adds
        #{<<"x-forwarded-for">> => <<"127.0.0.1, 203.0.113.9">>},
        #{<<"x-forwarded-for">> => <<"203.0.113.9:4000, 127.0.0.1">>},
        #{<<"x-forwarded-for">> => <<"127.0.0.1">>, <<"cf-connecting-ip">> => ?REMOTE},
        #{<<"x-forwarded-for">> => ?REMOTE, <<"cf-connecting-ip">> => <<"127.0.0.1">>},
        #{<<"x-forwarded-for">> => <<"127.0.0.1">>, <<"x_forwarded_for">> => ?REMOTE},
        #{<<"x-forwarded-for">> => ?REMOTE, <<"x_forwarded_for">> => <<"127.0.0.1">>}
    ]].

locals() ->
    [#{<<"host">> => H} || H <- [<<"localhost:8080">>, <<"LOCALHOST">>, <<"localhost:">>, <<"127.0.0.1:8080">>, <<"127.8.9.10">>, <<"[::1]:8080">>, <<"app.localhost">>]] ++
    [#{},
     %% A proxy of the developer's own
     #{<<"host">> => <<"localhost:8080">>, <<"x-forwarded-for">> => <<"127.0.0.1">>, <<"x-forwarded-host">> => <<"localhost:8080">>, <<"x-forwarded-proto">> => <<"http">>},
     #{<<"host">> => <<"localhost">>, <<"forwarded">> => <<"for=\"[::1]:4711\";proto=http">>, <<"x-real-ip">> => <<"::1">>},
     %% Nothing in these names a visitor
     #{<<"host">> => <<"localhost">>, <<"x-forwarded-for">> => <<>>, <<"x-forwarded-host">> => <<" , ">>},
     #{<<"host">> => <<"localhost">>, <<"via">> => <<"1.1 203.0.113.9">>, <<"x-forwarded-port">> => <<"443">>, <<"x-forwarded-for-not">> => ?REMOTE}].

req(Headers) -> req(<<"127.0.0.1">>, Headers).
req(Peer, Headers) -> lyn_request:new(#{method => <<"GET">>, path => <<"/">>, headers => Headers, remote_ip => Peer}).
local(Headers) -> lyn_devguard:local(req(Headers)).

%% ---------------------------------------------------------------------------------------------
%% The rule

addresses_and_names_of_this_computer_test() ->
    [?assertEqual({Ip, true}, {Ip, lyn_devguard:loopback(Ip)})
     || Ip <- [<<"127.0.0.1">>, <<"127.8.9.10">>, <<"::1">>, <<"0:0:0:0:0:0:0:1">>, <<"::ffff:127.0.0.1">>, <<"localhost">>, <<"LocalHost">>]],
    [?assertEqual({Ip, false}, {Ip, lyn_devguard:loopback(Ip)})
     || Ip <- [<<>>, <<"128.0.0.1">>, <<"10.0.0.1">>, <<"0.0.0.0">>, <<"::">>, <<"::2">>, <<"::ffff:10.0.0.1">>, <<"2001:db8::1">>, <<"127.1">>,
               <<"2130706433">>, <<"0177.0.0.1">>, <<"0x7f.0.0.1">>, <<"::1%lo0">>, <<"::127.0.0.1">>, <<"127.evil.example">>, <<"127.0.0.1.evil.example">>,
               <<"[::1]">>, <<"127.0.0.1/8">>, <<"127.0.0.1", 255>>]],
    Name = fun(H) -> lyn_devguard:developer(req(#{<<"host">> => H})) end,
    [?assertEqual({H, false}, {H, Name(H)})
     || H <- [<<"evil.example">>, <<"localhost.evil.example">>, <<"evillocalhost">>, <<"localhost@evil.example">>, <<"127.evil.example">>, <<"127.1">>,
              <<"192.168.1.5">>, <<"0.0.0.0">>, <<"[2001:db8::1]">>, <<"[::1">>, <<"[]">>, <<":80">>, <<"[::1].evil.example">>, <<"LOCALHOST", 255>>,
              <<"localhost, evil.example">>]],
    [?assertEqual({H, true}, {H, lyn_devguard:developer(req(H))}) || H <- locals()].

%% The address that connected decides first; headers never make anybody local
who_connects_test() ->
    [?assertEqual({Peer, false}, {Peer, lyn_devguard:local(req(Peer, #{<<"host">> => <<"localhost">>, <<"x-forwarded-for">> => <<"127.0.0.1">>}))})
     || Peer <- [<<"192.168.1.20">>, <<"::ffff:192.168.1.20">>, <<"0.0.0.0">>, <<>>, undefined]],
    [?assertEqual({Peer, true}, {Peer, lyn_devguard:local(req(Peer, #{}))}) || Peer <- [<<"127.0.0.1">>, <<"::1">>, <<"::ffff:127.0.0.1">>]],
    %% Nobody said who it is
    ?assertNot(lyn_devguard:local(lyn_request:new(#{path => <<"/">>}))),
    ?assertNot(lyn_devguard:local(#lyn_req{})).

%% trustedProxies makes remote_ip the visitor's from X-Forwarded-For, but nobody the developer
trusted_proxies_test() ->
    Cfg = #lyn_config{trusted_proxies = [<<"10.0.0.0/8">>, <<"127.0.0.1">>]},
    Through = fun(Peer, Says) -> lyn_request:apply_proxies(req(Peer, #{<<"x-forwarded-for">> => Says}), Cfg) end,
    Lan = Through(<<"10.0.0.7">>, <<"127.0.0.1">>),
    ?assertEqual({<<"127.0.0.1">>, <<"10.0.0.7">>}, {Lan#lyn_req.remote_ip, Lan#lyn_req.peer}),
    ?assertNot(lyn_devguard:local(Lan)),
    ?assertNot(lyn_devguard:local(Through(<<"127.0.0.1">>, ?REMOTE))),
    ?assert(lyn_devguard:local(Through(<<"127.0.0.1">>, <<"::1">>))).

%% Each hop is one address, maybe with a port and in quotes; anything else counts as elsewhere
hops_test() ->
    [?assertEqual({V, false}, {V, local(#{<<"x-forwarded-for">> => V})})
     || V <- [<<"unknown">>, <<"_hidden">>, <<"127.1">>, <<"[::1">>, <<"::1]">>, <<"[::1]x">>, <<"127.0.0.1:">>, <<"127.0.0.1:http">>, <<"127.0.0.1:80:80">>,
              <<"127.0.0.1 127.0.0.2">>, <<"127.0.0.1:80 203.0.113.9">>, <<"[[::1]]">>, <<"127.0.0.1", 255>>, <<255, 254>>, <<"::1 , 203.0.113.9">>,
              <<"\"127.0.0.1">>, <<"127.0.0.1;for=203.0.113.9">>, <<"127.0.0.1.evil.example">>]],
    [?assertEqual({V, true}, {V, local(#{<<"x-forwarded-for">> => V})})
     || V <- [<<"  ">>, <<" , ,">>, <<"127.0.0.1:8080">>, <<"[::1]:80">>, <<"[::1]">>, <<" 127.0.0.1 , ::1 ">>, <<"\"127.0.0.1\"">>, <<"\t127.0.0.1\t">>]],
    %% Forwarded: its for= values, each up to the next separator. A quote the visitor left open takes in the proxy's element.
    [?assertEqual({V, false}, {V, local(#{<<"forwarded">> => V})})
     || V <- [<<"for=unknown">>, <<"for=127.0.0.1;for=203.0.113.9">>, <<"for=127.0.0.1 203.0.113.9">>, <<"for=\"127.0.0.1\"x">>, <<"for=\"127.0.0.1\" 203.0.113.9">>,
              <<"for=\"127.0.0.1:, for=\"203.0.113.9:4711\";host=\"localhost\"">>, <<"for=\"[::1], for=\"[2001:db8::7]:4711\"">>, <<"for=\"127.0.0.1, for=203.0.113.9">>,
              <<"for=\"127.0.0.1;203.0.113.9\"">>, <<"for=\"127.0.0.1">>, <<"for=127.0.0.1, by=1.2.3.4;for=203.0.113.9">>, <<"for=", 255>>,
              <<"for=">>, <<"for=\"\"">>]],
    [?assertEqual({V, true}, {V, local(#{<<"forwarded">> => V})})
     || V <- [<<"proto=https">>, <<"FOR=127.0.0.1">>, <<"by=203.0.113.9;for=\"[::1]:80\"">>, <<"xfor=203.0.113.9">>]],
    %% X-Forwarded-Host: a name of this computer, or the one asked for
    Name = fun(Host, V) -> local(#{<<"host">> => Host, <<"x-forwarded-host">> => V}) end,
    [?assertEqual({H, V, true}, {H, V, Name(H, V)})
     || {H, V} <- [{<<"MyApp.test:8080">>, <<"myapp.TEST:443">>}, {<<"localhost">>, <<"localhost:8080, 127.0.0.1">>}, {<<>>, <<"\"localhost\"">>}]],
    [?assertEqual({H, V, false}, {H, V, Name(H, V)})
     || {H, V} <- [{<<"myapp.test">>, <<"other.test">>}, {<<"localhost">>, <<"unknown">>}, {<<>>, <<"myapp.test">>}, {<<"localhost">>, <<"local", 255, "host">>}]].

%% Several lines of one name, as Elli gives them: all of them, whichever comes first
repeated_headers_test() ->
    Of = fun(List) -> lyn_request:new(#{headers => List, remote_ip => <<"127.0.0.1">>}) end,
    Here = {<<"X-Forwarded-For">>, <<"127.0.0.1">>},
    ?assert(lyn_devguard:local(Of([Here, Here]))),
    ?assertNot(lyn_devguard:local(Of([Here, {<<"x-forwarded-for">>, ?REMOTE}]))),
    ?assertNot(lyn_devguard:local(Of([{<<"x-forwarded-for">>, ?REMOTE}, Here]))),
    ?assertNot(lyn_devguard:local(Of(#{<<"X-Forwarded-For">> => ?REMOTE, <<"x-forwarded-for">> => <<"127.0.0.1">>}))),
    Joined = Of([{"Cookie", "a=1"}, {cookie, <<"b=2">>}, {<<"Accept">>, <<"text/html">>}, {<<"ACCEPT">>, <<"*/*">>}]),
    ?assertEqual(#{<<"a">> => <<"1">>, <<"b">> => <<"2">>}, Joined#lyn_req.cookies),
    ?assertEqual(<<"text/html, */*">>, lyn_request:header(Joined, <<"accept">>)).

%% A refusal says which header told, always the same one, in a few characters
a_refusal_says_which_header_told_test() ->
    Told = fun(H) -> lyn_devguard:remote_header(req(H)) end,
    ?assertEqual(<<>>, lyn_devguard:reason(req(?REMOTE, #{}))),
    ?assertMatch({_, _}, binary:match(lyn_devguard:reason(req(#{<<"CF_Connecting_IP">> => ?REMOTE})), <<"(Cf-Connecting-Ip: 203.0.113.9): open it at localhost">>)),
    Many = maps:from_list([{list_to_binary(N), ?REMOTE} || N <- ?ADDRESS_HEADERS]),
    ?assertEqual(<<"X-Forwarded-For: 203.0.113.9">>, Told(Many#{<<"x_forwarded_for">> => <<"198.51.100.1">>, <<"forwarded">> => <<"for=198.51.100.3">>})),
    ?assertEqual(<<"X-Real-Ip: 203.0.113.9??x">>, Told(#{<<"x-real-ip">> => <<"203.0.113.9", 255, 1, "x">>})),
    ?assertEqual(111, byte_size(Told(#{<<"x-real-ip">> => binary:copy(<<"9">>, 5000)}))).

%% ---------------------------------------------------------------------------------------------
%% Studio, hot reloading and source maps

app(Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    Dir = lyn_test:tmp_dir("visitor"),
    write_app(Dir),
    try Fun(lyn_test:new(Dir)) after lyn_state:clear_req(), file:del_dir_r(Dir) end.

write_app(Dir) ->
    ok = filelib:ensure_path(filename:join(Dir, "ui/pages")),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"sources\": [\"ui\"]}">>),
    ok = file:write_file(filename:join(Dir, "ui/pages/index.lyne"), <<"-module(visitor_index).\n-page(\"/\").\n"
        "index() ->\n    N = state(1),\n    <button onClick={fun() -> N := N + 1 end}>{N}</button>.\n\n"
        "price() -> <<\"ONLY-ON-THE-SERVER\">>.\n">>).

status(R) -> maps:get(status, R).
body(R) -> maps:get(body, R).
has(Text, Body) -> binary:match(Body, Text) =/= nomatch.

%% The .lyne source in a page's source maps
source_in(Body) ->
    case re:run(Body, <<"sourceMappingURL=data:application/json;base64,([A-Za-z0-9+/=]+)">>, [{capture, [1], binary}]) of
        {match, [Map]} -> has(<<"ONLY-ON-THE-SERVER">>, base64:decode(Map));
        nomatch -> false
    end.

the_tools_stay_here_test() ->
    app(fun(C) ->
        Ask = fun(Path, H, Peer) -> lyn_test:get(C, Path, #{headers => H, remote_ip => Peer}) end,
        Check = fun(Case, H, Peer, Here) ->
            Studio = Ask(<<"/_lyn/studio/api/overview">>, H, Peer),
            ?assertEqual({Case, case Here of true -> 200; false -> 403 end}, {Case, status(Studio)}),
            ?assertEqual({Case, case Here of true -> 200; false -> 404 end}, {Case, status(Ask(<<"/_lyn/hmr">>, H, Peer))}),
            %% The page is there for everybody, and works; its source maps are not
            Page = Ask(<<"/">>, H, Peer),
            ?assertEqual({Case, 200, true, Here}, {Case, status(Page), has(<<"window.__lyn.register(\"visitor_index:index\"">>, body(Page)), source_in(body(Page))}),
            ?assertEqual({Case, Here}, {Case, has(<<"sourceMappingURL">>, body(Page))}),
            %% No cache is told to keep one version for the others
            ?assertEqual([], [K || K <- [<<"etag">>, <<"last-modified">>, <<"cache-control">>], maps:is_key(K, maps:get(headers, Page))])
        end,
        [Check(H, H, <<"127.0.0.1">>, true) || H <- locals()],
        [Check(Case, H#{<<"host">> => <<"localhost:8080">>}, <<"127.0.0.1">>, false) || {Case, H} <- tunnels()],
        Check(lan, #{<<"host">> => <<"localhost">>, <<"x-forwarded-for">> => <<"127.0.0.1">>}, <<"192.168.1.20">>, false),
        Check(rebinding, #{<<"host">> => <<"127.evil.example">>}, <<"127.0.0.1">>, false),
        Check(tunnel_name, #{<<"host">> => ?TUNNEL_NAME, <<"x-forwarded-for">> => ?REMOTE}, <<"127.0.0.1">>, false),
        %% Bytes that aren't text: refused, not a 500
        [?assertEqual({K, 403}, {K, status(Ask(<<"/_lyn/studio">>, #{<<"host">> => <<"localhost">>, K => <<"http://localhost", 255>>}, <<"127.0.0.1">>))})
         || K <- [<<"origin">>, <<"sec-fetch-site">>, <<"x-forwarded-host">>]],
        %% The refusal names the header, as text
        Refused = Ask(<<"/_lyn/studio">>, #{<<"x-real-ip">> => <<"<b>">>}, <<"127.0.0.1">>),
        ?assert(has(<<"(X-Real-Ip: <b>)">>, body(Refused))),
        ?assertMatch(<<"application/json", _/binary>>, maps:get(<<"content-type">>, maps:get(headers, Refused))),
        %% What changes something, as Studio's page asks for it
        {ok, _} = lyn_db:connect(<<":memory:">>),
        Sql = fun(H) -> status(lyn_test:post_json(C, <<"/_lyn/studio/api/db/query">>, #{<<"sql">> => <<"SELECT 1">>}, #{headers => H#{<<"x-lyn-studio">> => <<"1">>}})) end,
        ?assertEqual(200, Sql(#{})),
        ?assertEqual(403, Sql(#{<<"true-client-ip">> => ?REMOTE}))
    end).

%% A production page has no maps for this computer either
production_test() ->
    app(fun(#{project := #{config := Cfg} = Project} = C) ->
        Prod = C#{project := Project#{config => Cfg#lyn_config{env = <<"production">>, debug = false}}},
        Get = fun(P, H) -> lyn_test:get(Prod, P, #{headers => H}) end,
        ?assertNot(has(<<"sourceMappingURL">>, body(Get(<<"/">>, #{})))),
        %% and Studio's refusal says nothing about the way in
        R = Get(<<"/_lyn/studio">>, #{<<"x-real-ip">> => ?REMOTE}),
        ?assertEqual({403, false}, {status(R), has(?REMOTE, body(R))})
    end).

%% ---------------------------------------------------------------------------------------------
%% Through the real `lyne dev`, over a socket: what its server makes of the lines sent

serve_test_() -> {timeout, 300, fun serve/0}.

serve() ->
    {ok, Here} = file:get_cwd(),
    Dir = lyn_test:tmp_dir("visitor_serve"),
    write_app(Dir),
    {ok, Free} = gen_tcp:listen(0, [{ip, {0, 0, 0, 0}}]),
    {ok, Port} = inet:port(Free),
    ok = gen_tcp:close(Free),
    Server = open_port({spawn_executable, filename:join(Here, "bin/lyne")},
                       [{args, ["dev", "--host=0.0.0.0", "--port=" ++ integer_to_list(Port)]}, {cd, Dir}, exit_status, stderr_to_stdout,
                        {env, [{"LYN_SECRET", false}, {"LYN_PACKAGE_ROOT", false}, {"LYN_ENV", false}]}]),
    {os_pid, Pid} = erlang:port_info(Server, os_pid),
    Local = {127, 0, 0, 1},
    try
        Studio = fun(Lines) -> status_of(raw(Local, Port, <<"/_lyn/studio/api/overview">>, Lines)) end,
        ?assertEqual(ok, wait_until(fun() -> Studio([]) =:= 200 end, 240)),
        %% The developer, also through a proxy of their own
        ?assertEqual(200, Studio(["X-Forwarded-For: 127.0.0.1"])),
        ?assertEqual(200, Studio(["Forwarded: for=\"[::1]:4711\"", "X-Forwarded-Host: localhost:" ++ integer_to_list(Port)])),
        Remote = [[Name ++ ": 203.0.113.9"] || Name <- ?ADDRESS_HEADERS] ++ [
            ["Forwarded: for=\"127.0.0.1:, for=\"203.0.113.9:4711\""],
            ["X-Forwarded-Host: abc.example-tunnel.dev"],
            %% A second line of the name, or another spelling of it, hides nothing
            ["X-Forwarded-For: 127.0.0.1", "X-Forwarded-For: 203.0.113.9"],
            ["X-Forwarded-For: 203.0.113.9", "X-Forwarded-For: 127.0.0.1"],
            ["X-Forwarded-For: 203.0.113.9", "X_Forwarded_For: 127.0.0.1"],
            ["X_Forwarded_For: 127.0.0.1", "X-Forwarded-For: 203.0.113.9"],
            %% Bytes that aren't text: refused, not a 500
            [["Origin: ", 255, 254]], [["Sec-Fetch-Site: ", 255]], [["X-Forwarded-For: ", 255]]],
        [?assertEqual({Lines, 403}, {Lines, Studio(Lines)}) || Lines <- Remote],
        ?assertEqual(200, status_of(first_line(Local, Port, <<"/_lyn/hmr">>, []))),
        ?assertEqual(404, status_of(first_line(Local, Port, <<"/_lyn/hmr">>, ["CF-Connecting-IP: 203.0.113.9"]))),
        Page = fun(Ip, Lines) -> Answer = raw(Ip, Port, <<"/">>, Lines), {status_of(Answer), source_in(Answer)} end,
        ?assertEqual({200, true}, Page(Local, [])),
        ?assertEqual({200, false}, Page(Local, ["CF-Connecting-IP: 203.0.113.9"])),
        %% From this computer's address on the network, with the server on 0.0.0.0: another computer, whatever it says
        case lan_address() of
            none ->
                %% (GitHub's machines have an address, and set CI: there it has to run)
                ?assertEqual(false, os:getenv("CI"));
            Lan ->
                ?assertEqual(403, status_of(raw(Lan, Port, <<"/_lyn/studio">>, []))),
                ?assertEqual(403, status_of(raw(Lan, Port, <<"/_lyn/studio">>, ["X-Forwarded-For: 127.0.0.1"]))),
                ?assertEqual(404, status_of(first_line(Lan, Port, <<"/_lyn/hmr">>, []))),
                ?assertEqual({200, false}, Page(Lan, []))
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

ask(Ip, Port, Path, Lines, Opts) ->
    case gen_tcp:connect(Ip, Port, [binary, {active, false} | Opts], 2000) of
        {ok, S} ->
            ok = gen_tcp:send(S, ["GET ", Path, " HTTP/1.1\r\nHost: localhost:", integer_to_list(Port), "\r\n", [[L, "\r\n"] || L <- Lines], "\r\n"]),
            S;
        _ -> none
    end.

%% The answer to a request of these header lines, sent as they are; <<>> without one
raw(Ip, Port, Path, Lines) ->
    case ask(Ip, Port, Path, Lines, []) of
        none -> <<>>;
        S -> read_all(S, <<>>)
    end.

read_all(S, Acc) ->
    case gen_tcp:recv(S, 0, 10000) of
        {ok, D} -> read_all(S, <<Acc/binary, D/binary>>);
        _ -> gen_tcp:close(S), Acc
    end.

%% Only the status line: an event stream doesn't end
first_line(Ip, Port, Path, Lines) ->
    S = ask(Ip, Port, Path, Lines, [{packet, line}]),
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
