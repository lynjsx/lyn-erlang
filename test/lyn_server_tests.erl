-module(lyn_server_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").
-compile(nowarn_update_literal).

%% How the server starts and stops, how many connections it takes, requests with a header twice, and what a page that
%% doesn't compile answers; mail over HTTP and SMTP; migrations and their way back; waiting for a transaction.

with_app(Files, Fun) -> lyn_live_tests:with_app(Files, Fun).

page(Module, Path, Body) ->
    iolist_to_binary(["-module(", Module, ").\n-page(\"", Path, "\").\n", Module, "() ->\n    ", Body, ".\n"]).

%% ---------------------------------------------------------------------------------------------
%% The server

serve_test() ->
    with_app(#{"ui/pages/index.lyne" => page("server_index", "/", "<p>served</p>")}, fun(_, Dir) ->
        %% In production without a key it doesn't start, and says why
        ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"env\": \"production\"}">>),
        ?assertError({cannot_start, <<"Production needs LYN_SECRET", _/binary>>}, lyn:serve(Dir, #{port => 0})),
        ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"port\": 0}">>),
        %% A port another program has
        {ok, Taken} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
        {ok, Port} = inet:port(Taken),
        ?assertError({cannot_start, eaddrinuse}, lyn:serve(Dir, #{port => Port, host => <<"127.0.0.1">>})),
        gen_tcp:close(Taken),
        %% It serves until it is stopped
        Me = self(),
        Text = lyn_crud_tests:capture(fun() ->
            {Pid, Ref} = spawn_monitor(fun() -> Me ! {serving, self()}, lyn:serve(Dir, #{port => Port, host => <<"localhost">>, hot_reload => false}) end),
            receive {serving, Pid} -> ok end,
            Page = eventually(fun() -> lyn_live_tests:raw(Port, <<"GET / HTTP/1.1\r\nhost: localhost\r\n\r\n">>) end),
            ?assertMatch({_, _}, binary:match(Page, <<"<p>served</p>">>)),
            {links, Links} = process_info(Pid, links),
            [Server] = [L || L <- Links, is_pid(L)],
            lyn_http_server:stop(Server),
            receive {'DOWN', Ref, process, Pid, Why} -> ?assertEqual(normal, Why) after 10000 -> error(still_serving) end
        end),
        ?assertMatch({_, _}, binary:match(iolist_to_binary(Text), <<"Listening on http://localhost:", (integer_to_binary(Port))/binary, " (hot reload: off)">>)),
        ?assertEqual({error, econnrefused}, gen_tcp:connect({127, 0, 0, 1}, Port, []))
    end).

%% A server on all addresses of this computer has the port too: Linux refuses this one, macOS lets both listen, and it says so
port_of_another_test() ->
    with_app(#{"ui/pages/index.lyne" => <<"-page(\"/\").\nindex() -> <p>mine</p>.\n">>}, fun(_, Dir) ->
        {ok, Other} = gen_tcp:listen(0, [{ip, {0, 0, 0, 0}}, {reuseaddr, true}]),
        {ok, Port} = inet:port(Other),
        Text = lyn_crud_tests:capture(fun() ->
            {Pid, Ref} = spawn_monitor(fun() -> lyn:serve(Dir, #{port => Port, host => <<"127.0.0.1">>, hot_reload => false}) end),
            Answer = (fun Wait(0) -> none;
                          Wait(N) ->
                              case process_info(Pid, links) of
                                  {links, Links} ->
                                      case [L || L <- Links, is_pid(L)] of
                                          [Server] -> lyn_http_server:stop(Server), listening;
                                          _ -> timer:sleep(20), Wait(N - 1)
                                      end;
                                  undefined -> refused
                              end
                      end)(500),
            receive {'DOWN', Ref, process, Pid, Why} -> self() ! {Answer, Why} end
        end),
        gen_tcp:close(Other),
        receive
            {listening, normal} -> ?assertMatch({_, _}, binary:match(iolist_to_binary(Text), <<"Another server answered at port ", (integer_to_binary(Port))/binary>>));
            {refused, Why} -> ?assertMatch({{cannot_start, eaddrinuse}, _}, Why)
        end
    end).

eventually(Fun) -> eventually(Fun, 100).
eventually(Fun, 0) -> Fun();
eventually(Fun, N) ->
    try Fun() catch _:_ -> timer:sleep(50), eventually(Fun, N - 1) end.

%% A header twice: joined where the meaning allows it, refused where the two could say different things
headers_twice_test() ->
    Files = #{"ui/api/api.lyne" => <<"-module(server_api).\n-route({get, \"/h\"}).\nh(Req) -> #{<<\"cookie\">> => lyn_request:header(Req, <<\"cookie\">>), <<\"x\">> => lyn_request:header(Req, <<\"x-a\">>)}.\n">>},
    with_app(Files, fun(C, _) ->
        lyn_live_tests:with_server(C, fun(Port) ->
            Ask = fun(Lines) -> lyn_live_tests:raw(Port, [<<"GET /h HTTP/1.1\r\nhost: localhost\r\n">>, Lines, <<"\r\n">>]) end,
            [_, Json] = binary:split(Ask(<<"Cookie: a=1\r\nX-A: 1\r\ncookie:b=2\r\nx-a:\t2 \r\n">>), <<"\r\n\r\n">>),
            ?assertEqual(#{<<"cookie">> => <<"a=1; b=2">>, <<"x">> => <<"1, 2">>}, lyn_json:decode(Json)),
            [?assertMatch({H, <<"HTTP/1.1 400 ", _/binary>>}, {H, Ask([H, <<": 1\r\n">>, H, <<": 1\r\n">>])})
             || H <- [<<"host">>, <<"Origin">>, <<"authorization">>, <<"content-length">>, <<"transfer-encoding">>]],
            [?assertMatch({L, <<"HTTP/1.1 400 ", _/binary>>}, {L, Ask([L, <<"\r\n">>])})
             || L <- [<<"no colon">>, <<"bad name: 1">>, <<"x-a : 1">>, <<" folded: 1">>, <<"x: a", 0, "b">>, <<": 1">>]]
        end)
    end).

%% No more than `maxConnectionsPerIp` from one address. Not counted: this computer and the trusted proxies, which speak
%% for many visitors.
connections_per_address_test_() ->
    {timeout, 60, fun() ->
        with_app(#{"ui/pages/index.lyne" => page("server_index", "/", "<p>served</p>")}, fun(#{project := #{config := Cfg} = Project} = C, _) ->
            Limited = Cfg#lyn_config{host = <<"0.0.0.0">>, extra = (Cfg#lyn_config.extra)#{<<"limits">> => #{<<"maxConnectionsPerIp">> => 2, <<"headerTimeout">> => 30}}},
            Open = fun(Ip, Trusted) ->
                lyn_live_tests:with_server(C#{project := Project#{config => Limited#lyn_config{trusted_proxies = Trusted}}}, fun(Port) ->
                    Held = [begin {ok, S} = gen_tcp:connect(Ip, Port, [binary, {active, false}]), S end || _ <- [1, 2]],
                    timer:sleep(200),
                    {ok, Third} = gen_tcp:connect(Ip, Port, [binary, {active, false}]),
                    ok = gen_tcp:send(Third, <<"GET / HTTP/1.1\r\nhost: localhost\r\n\r\n">>),
                    <<"HTTP/1.1 ", Status:3/binary, _/binary>> = lyn_live_tests:rest(Third, <<>>),
                    [gen_tcp:close(S) || S <- [Third | Held]],
                    Status
                end)
            end,
            ?assertEqual(<<"200">>, Open({127, 0, 0, 1}, [])),
            case lyn_local_visitor_tests:lan_address() of
                none -> io:format(user, "~nconnections_per_address: no LAN address on this machine, the limit for another address was NOT tested~n", []);
                Lan ->
                    io:format(user, "~nconnections_per_address: tested over the LAN address~n", []),
                    ?assertEqual(<<"503">>, Open(Lan, [])),
                    ?assertEqual(<<"200">>, Open(Lan, [list_to_binary(inet:ntoa(Lan))]))
            end
        end)
    end}.

%% A page that stops compiling: the page of that error while you write. Studio, the Admin Console and the reload stream
%% go on, with what the last version that compiled registered, and Studio names the file.
broken_page_test() ->
    Files = #{"ui/pages/index.lyne" => page("server_index", "/", "<p>served</p>"),
              "ui/api/ops.lyne" => <<"-module(server_ops).\n-admin(<<\"Double\">>).\n-rpc.\ntwice(N) -> N * 2.\n">>},
    with_app(Files, fun(C, Dir) ->
        lyn_live_tests:with_server(C, fun(Port) ->
            Ask = fun(Method, Path, More) ->
                Answer = lyn_live_tests:raw(Port, [Method, <<" ">>, Path, <<" HTTP/1.1\r\nhost: localhost\r\nx-lyn-studio: 1\r\nx-lyn-admin: 1\r\ncontent-type: application/json\r\n">>, More]),
                <<"HTTP/1.1 ", Status:3/binary, _/binary>> = Answer,
                [_, Body] = binary:split(Answer, <<"\r\n\r\n">>),
                {Status, Body}
            end,
            Get = fun(Path) -> Ask(<<"GET">>, Path, <<"\r\n">>) end,
            Tools = fun() ->
                {<<"200">>, Overview} = Get(<<"/_lyn/studio/api/overview">>),
                {<<"200">>, Graph} = Get(<<"/_lyn/studio/api/graph">>),
                {<<"200">>, Schema} = Get(<<"/_lyn/admin/api/schema">>),
                {<<"200">>, _} = Get(<<"/_lyn/studio">>),
                #{<<"serverFunctionsCount">> := Count} = lyn_json:decode(Overview),
                {Count, binary:match(Schema, <<"server_ops">>) =/= nomatch,
                 [F || #{<<"file">> := F} <- maps:get(<<"problems">>, lyn_json:decode(Graph))]}
            end,
            {<<"200">>, _} = Get(<<"/">>),
            ?assertEqual({1, true, []}, Tools()),
            timer:sleep(1100),
            ok = file:write_file(filename:join(Dir, "ui/pages/index.lyne"), page("server_index", "/", "<p>not closed")),
            {<<"500">>, Broken} = Get(<<"/">>),
            ?assertMatch({_, _}, binary:match(Broken, <<"index.lyne">>)),
            ?assertEqual({1, true, [<<"ui/pages/index.lyne">>]}, Tools()),
            %% (a function of the app is part of the app: not until it compiles)
            ?assertMatch({<<"500">>, _}, Get(<<"/_lyn/rpc">>)),
            ok = file:write_file(filename:join(Dir, "ui/pages/index.lyne"), page("server_index", "/", "<p>mended again</p>")),
            {<<"200">>, Mended} = Get(<<"/">>),
            ?assertMatch({_, _}, binary:match(Mended, <<"mended again">>)),
            ?assertEqual({1, true, []}, Tools())
        end)
    end).

%% ---------------------------------------------------------------------------------------------
%% Mail

mail_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_mail:unfake(),
    try
        Message = #{to => "ann@example.test", subject => <<"Hello ž"/utf8>>, text => "plain", html => <<"<b>x</b>">>},
        %% A mail service of your own
        lyn_outside_tests:with_http(fun(#{body := B}) -> case lyn_json:decode(B) of #{<<"subject">> := <<"no">>} -> {422, <<"{}">>}; _ -> {202, <<"{}">>} end end, fun(Base) ->
            Cfg = #{<<"driver">> => <<"http">>, <<"url">> => <<Base/binary, "/send">>, <<"api_key">> => <<"k1">>, <<"from">> => <<"app@example.test">>},
            ?assertEqual({ok, sent}, lyn_mail:send(Message, Cfg)),
            #{method := <<"POST">>, path := <<"/send">>, headers := H, body := B} = lyn_outside_tests:asked(),
            ?assertMatch(#{<<"authorization">> := <<"Bearer k1">>, <<"content-type">> := <<"application/json">>}, H),
            ?assertEqual(#{<<"from">> => <<"app@example.test">>, <<"to">> => [<<"ann@example.test">>], <<"subject">> => <<"Hello ž"/utf8>>,
                           <<"html">> => <<"<b>x</b>">>, <<"text">> => <<"plain">>}, lyn_json:decode(B)),
            ?assertEqual({error, {mail_api_status, 422}}, lyn_mail:send(Message#{subject => no}, Cfg))
        end),
        ?assertMatch({error, _}, lyn_mail:send(Message, #{driver => http, url => <<"http://127.0.0.1:1/">>})),
        %% The two services by name: their address, with their kind of key (an answer from here, not from them)
        named_service(<<"resend">>, Message),
        named_service(<<"postmark">>, Message),
        %% No driver: kept in memory, the newest 200
        [?assertEqual({ok, logged}, lyn_mail:send(Message#{subject => integer_to_binary(N)}, #{})) || N <- lists:seq(1, 201)],
        ?assertMatch({200, #{<<"subject">> := <<"2">>}}, {length(lyn_mail:sent()), hd(lyn_mail:sent())}),
        %% In tests
        lyn_mail:fake(),
        ?assertEqual({ok, fake}, lyn_mail:send(Message, #{<<"driver">> => <<"smtp">>})),
        ?assertEqual(ok, lyn_mail:assert_sent("ann@example.test")),
        ?assertError(mail_not_sent, lyn_mail:assert_sent(<<"bob@example.test">>)),
        ?assertError(mail_not_sent, lyn_mail:assert_sent(fun(#{<<"subject">> := S}) -> S =:= <<>> end))
    after lyn_mail:unfake() end.

%% Neither is reached from here (a name server that knows nobody): the answer is an error, and nothing was sent
named_service(Driver, Message) ->
    Old = proplists:get_value(lookup, inet:get_rc(), [native]),
    ok = inet_db:set_lookup([file]),
    try ?assertMatch({Driver, {error, _}}, {Driver, lyn_mail:send(Message, #{<<"driver">> => Driver, <<"token">> => <<"t">>, <<"api_key">> => <<"k">>})})
    after inet_db:set_lookup(Old) end.

smtp_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_mail:unfake(),
    Send = fun(Message, Cfg, Greeting) ->
        smtp_server(Greeting, fun(Port) -> lyn_mail:send(Message, Cfg#{<<"driver">> => <<"smtp">>, <<"host">> => <<"127.0.0.1">>, <<"port">> => Port, <<"tls">> => maps:get(<<"tls">>, Cfg, <<"none">>)}) end)
    end,
    Long = binary:copy(<<"dlouhý řádek "/utf8>>, 30),
    M = #{to => <<"Žofie \"Z\" <zofie@example.test>"/utf8>>, from => <<"\"App\" <app@example.test>">>, subject => Long, text => <<".\r\nQUIT\r\n", Long/binary>>},
    ?assertEqual({ok, sent}, Send(M, #{}, <<"220-hello\r\n220 ready\r\n">>)),
    Said = receive {smtp, S} -> S after 5000 -> error(nothing_said) end,
    ?assertMatch([<<"EHLO localhost">>, <<"MAIL FROM:<app@example.test>">>, <<"RCPT TO:<zofie@example.test>">>, <<"DATA">> | _], Said),
    ?assertEqual([<<".">>, <<"QUIT">>], lists:nthtail(length(Said) - 2, Said)),
    {Headers, [<<>> | Body]} = lists:splitwith(fun(L) -> L =/= <<>> end, lists:nthtail(4, Said)),
    ?assertEqual(<<".\r\nQUIT\r\n", Long/binary>>, base64:decode(iolist_to_binary(lists:sublist(Body, length(Body) - 2)))),
    ?assertEqual([], [L || L <- Headers ++ Body, byte_size(L) > 78]),
    ?assertEqual([<<"From: App <app@example.test>">>], [L || <<"From", _/binary>> = L <- Headers]),
    Subject = lists:takewhile(fun(L) -> binary:match(L, <<"Date:">>) =:= nomatch end, lists:dropwhile(fun(L) -> binary:match(L, <<"Subject:">>) =:= nomatch end, Headers)),
    {match, Words} = re:run(iolist_to_binary(Subject), <<"=\\?UTF-8\\?B\\?([^?]*)\\?=">>, [global, {capture, all_but_first, binary}]),
    ?assertEqual(Long, iolist_to_binary([base64:decode(W) || [W] <- Words])),
    %% A server that says no, says more than it was asked for, or something endless; a way of its own to speak TLS
    ?assertMatch({error, {smtp_error, <<"554 go away">>}}, Send(M, #{}, <<"554 go away\r\n">>)),
    ?assertEqual({error, smtp_unexpected_data}, Send(M, #{}, <<"220 a\r\n250 b\r\n">>)),
    ?assertEqual({error, smtp_answer_too_long}, Send(M, #{}, binary:copy(<<"220-", 0:800, "\n">>, 700))),
    ?assertEqual({error, {unknown_tls_mode, <<"maybe">>}}, Send(M, #{<<"tls">> => <<"maybe">>}, <<"220 a\r\n">>)),
    ?assertEqual({error, password_without_tls}, Send(M, #{<<"username">> => <<"u">>, <<"password">> => <<"p">>}, <<"220 a\r\n">>)),
    [?assertMatch({V, {error, {invalid_mail_address, _}}}, {V, Send(M#{to => V}, #{}, <<"220 a\r\n">>)}) || V <- [<<"a b@c">>, <<>>, <<"<a@b> c">>]],
    ?assertMatch({error, {invalid_mail_header, _}}, Send(M#{to => <<"a@b\r\nRCPT TO:<c@d>">>}, #{}, <<"220 a\r\n">>)),
    ?assertMatch({error, {invalid_mail_header, _}}, Send(M#{subject => <<"a\r\nBcc: c@d">>}, #{}, <<"220 a\r\n">>)).

smtp_server(Greeting, Fun) ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}, {packet, line}, {recbuf, 65536}]),
    {ok, Port} = inet:port(L),
    Me = self(),
    Pid = spawn(fun() ->
        {ok, S} = gen_tcp:accept(L),
        _ = gen_tcp:send(S, Greeting),
        smtp_lines(S, Me, [], command)
    end),
    ok = gen_tcp:controlling_process(L, Pid),
    try Fun(Port) after exit(Pid, kill) end.

smtp_lines(S, Me, Acc, Mode) ->
    case gen_tcp:recv(S, 0, 5000) of
        {ok, Line0} ->
            Line = string:trim(Line0, trailing, ["\r\n"]),
            Next = case {Mode, Line} of
                {command, <<"DATA">>} -> ok = gen_tcp:send(S, <<"354 go\r\n">>), data;
                {data, <<".">>} -> ok = gen_tcp:send(S, <<"250 taken\r\n">>), command;
                {data, _} -> data;
                {command, _} -> ok = gen_tcp:send(S, <<"250-well\r\n250 yes\r\n">>), command
            end,
            case {Mode, Line} of
                {command, <<"QUIT">>} -> Me ! {smtp, lists:reverse([Line | Acc])};
                _ -> smtp_lines(S, Me, [Line | Acc], Next)
            end;
        {error, _} -> ok
    end.

%% ---------------------------------------------------------------------------------------------
%% Migrations: there and back

migrations_test() ->
    Files = #{
        "database/migrations/001_authors.sql" => <<"CREATE TABLE authors (id INTEGER PRIMARY KEY, name TEXT);\nINSERT INTO authors VALUES (1, 'A');\n-- down\nDROP TABLE authors;\n">>,
        "database/migrations/002_books.erl" => <<"-module('002_books').\n-export([up/0, down/0]).\nup() -> lyn_db:exec_raw(<<\"CREATE TABLE books (id INTEGER PRIMARY KEY, author INTEGER REFERENCES authors(id)); INSERT INTO books VALUES (1, 1)\">>).\ndown() -> lyn_db:exec_raw(<<\"DROP TABLE books\">>).\n">>,
        "database/migrations/003_one_way.sql" => <<"CREATE TABLE one_way (id INTEGER);">>,
        "database/migrations/004_also.erl" => <<"-module('004_also').\n-export([up/0]).\nup() -> ok.\n">>
    },
    with_app(Files, fun(_, Dir) ->
        {ok, _} = lyn_db:connect(filename:join(Dir, "m.sqlite")),
        Path = filename:join(Dir, "database/migrations"),
        ?assertEqual(#{batch => 1, applied => [<<"001_authors.sql">>, <<"002_books.erl">>, <<"003_one_way.sql">>, <<"004_also.erl">>]}, lyn_migrator:migrate(Path)),
        ?assertMatch(#{applied := []}, lyn_migrator:migrate(unicode:characters_to_binary(Path))),
        ?assertEqual([true, true, true, true], [R || #{ran := R} <- lyn_migrator:status(Path)]),
        ok = file:delete(filename:join(Path, "003_one_way.sql")),
        %% Everything again: the tables that point at each other go too
        ?assertMatch(#{batch := 1, applied := [_, _, _]}, lyn_migrator:fresh(Path)),
        ?assertEqual([<<"authors">>, <<"books">>, <<"lyn_migrations">>], lists:sort(lyn_db:tables())),
        ?assertEqual([#{<<"id">> => 1, <<"author">> => 1}], lyn_db:query(<<"SELECT * FROM books">>)),
        ?assertError({sql_error, 19, _, _}, lyn_db:execute(<<"INSERT INTO books VALUES (2, 77)">>, [])),
        %% Back, the last batch and in the opposite order; a file that has gone is forgotten
        More = [#{name => <<"900_more">>, up => fun() -> ok end, down => fun() -> lyn_db:exec_raw(<<"CREATE TABLE was_undone (id)">>) end}],
        ?assertMatch(#{batch := 2, applied := [<<"900_more">>]}, lyn_migrator:migrate(More)),
        ?assertEqual(#{rolled_back => [<<"900_more">>]}, lyn_migrator:rollback(More)),
        ?assertEqual(true, lists:member(<<"was_undone">>, lyn_db:tables())),
        ?assertEqual(#{rolled_back => [<<"004_also.erl">>, <<"002_books.erl">>, <<"001_authors.sql">>]}, lyn_migrator:rollback(Path, 5)),
        ?assertEqual([<<"lyn_migrations">>, <<"was_undone">>], lists:sort(lyn_db:tables())),
        ?assertEqual([#{rolled_back => []}, []], [lyn_migrator:rollback([]), lyn_migrator:status(filename:join(Dir, "none"))])
    end).

%% ---------------------------------------------------------------------------------------------
%% One process has a transaction open: the others wait, and one that dies gives the connection back

transaction_owner_test() ->
    with_app(#{}, fun(_, Dir) ->
        {ok, Conn} = lyn_db:connect(filename:join(Dir, "t.sqlite")),
        ok = lyn_db:exec_raw(<<"CREATE TABLE t (id INTEGER)">>),
        Me = self(),
        {Owner, Ref} = spawn_monitor(fun() ->
            lyn_db:transaction(fun() -> lyn_db:execute(<<"INSERT INTO t VALUES (1)">>, []), Me ! open, receive never -> ok end end)
        end),
        receive open -> ok after 5000 -> error(not_open) end,
        Waiting = spawn_link(fun() -> Me ! {rows, lyn_db:query(<<"SELECT id FROM t">>)} end),
        ?assertEqual(nothing_yet, receive {rows, R} -> R after 200 -> nothing_yet end),
        Conn ! something_else,
        ok = gen_server:cast(Conn, something_else),
        exit(Owner, kill),
        receive {'DOWN', Ref, process, Owner, _} -> ok end,
        ?assertEqual([], receive {rows, R1} -> R1 after 5000 -> {still_waiting, Waiting} end)
    end).

waited_too_long_test() ->
    with_app(#{}, fun(_, Dir) ->
        {ok, Conn} = lyn_db:connect(filename:join(Dir, "t.sqlite")),
        lyn_db:transaction(fun() ->
            Me = self(),
            spawn_link(fun() -> Me ! {answer, try lyn_db:query(<<"SELECT 1">>) catch error:E -> E end} end),
            timer:sleep(100),
            %% (its time is up now, not in a minute)
            #{waiting := Q} = sys:get_state(Conn),
            [{WaitRef, _, _, _, _}] = queue:to_list(Q),
            Conn ! {waited_too_long, WaitRef},
            Answer = receive {answer, A} -> A after 5000 -> error(no_answer) end,
            ?assertMatch({_, _}, binary:match(iolist_to_binary(io_lib:format("~p", [Answer])), <<"Timed out waiting for transaction lock">>))
        end)
    end).

%% ---------------------------------------------------------------------------------------------
%% What compiled pages use

helpers_test() ->
    ?assertEqual([<<"v">>, <<"w">>, <<>>, <<>>], [lyn:e_value(E) || E <- [#{<<"target">> => #{<<"value">> => <<"v">>}}, #{target => #{value => <<"w">>}}, #{}, x]]),
    ?assertEqual([true, true, false, false, false], [lyn:e_checked(E) || E <- [#{<<"target">> => #{<<"checked">> => true}}, #{target => #{checked => true}}, #{target => #{checked => <<"yes">>}}, #{}, x]]),
    ?assertEqual([<<"Enter">>, <<"a">>, <<>>, <<>>], [lyn:e_key(E) || E <- [#{<<"key">> => <<"Enter">>}, #{key => <<"a">>}, #{}, x]]),
    ?assertEqual([ok, ok], [lyn:e_prevent(x), lyn:e_stop(x)]),
    ?assertEqual([1, 2, undefined, undefined, undefined, undefined],
                 [lyn:prop(M, F) || {M, F} <- [{#{<<"a">> => 1}, a}, {#{a => 2}, <<"a">>}, {#{}, a}, {#{}, <<"no such atom, ever ž"/utf8>>}, {5, a}, {undefined, a}]]),
    ?assertEqual(undefined, lyn:mcall(x, y, [])),
    ?assertEqual([<<>>, <<>>, <<>>, <<"b">>, <<"a">>, <<"12">>, <<"1.5">>, <<"ž"/utf8>>, <<1, 2>>, <<"{1,2}">>], [lyn:to_bin(V) || V <- [undefined, nil, null, <<"b">>, a, 12, 1.5, "ž", [1, 2], {1, 2}]]),
    ?assertEqual({<<"&lt;b&gt;">>, <<"a c">>}, {iolist_to_binary(lyn:escape(<<"<b>">>)), iolist_to_binary(lyn:classes([<<"a">>, {<<"b">>, false}, <<"c">>]))}),
    ?assertEqual({ok, <<"<b>">>}, {ok, iolist_to_binary(lyn_html:render_children(lyn:raw(<<"<b>">>)))}),
    {ok, Version} = application:get_key(lyn, vsn),
    ?assertEqual(iolist_to_binary(Version), iolist_to_binary(lyn:version())).
