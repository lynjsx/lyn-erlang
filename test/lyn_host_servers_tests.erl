-module(lyn_host_servers_tests).
-include_lib("eunit/include/eunit.hrl").

%% lyn_cowboy with stand-ins for Cowboy's and Elli's request modules: Lyn doesn't bring those servers, so this shows
%% what the adapter does with them, not that the real ones agree. Also: an app's own modules in lib/.

stand_in(Mod, Functions) ->
    Text = ["-module(", atom_to_list(Mod), "). -compile([export_all, nowarn_export_all]). ", Functions],
    {ok, Tokens, _} = erl_scan:string(lists:flatten(Text)),
    {ok, Mod, Bin} = compile:forms(forms(Tokens, [], [])),
    {module, Mod} = code:load_binary(Mod, atom_to_list(Mod), Bin).

forms([], _, Forms) -> lists:reverse(Forms);
forms([{dot, _} = D | Rest], Acc, Forms) ->
    {ok, F} = erl_parse:parse_form(lists:reverse([D | Acc])),
    forms(Rest, [], [F | Forms]);
forms([T | Rest], Acc, Forms) -> forms(Rest, [T | Acc], Forms).

app(Fun) ->
    application:ensure_all_started(lyn),
    Dir = lyn_test:tmp_dir("host"),
    Write = fun(Name, Text) ->
        ok = filelib:ensure_dir(filename:join(Dir, Name)),
        ok = file:write_file(filename:join(Dir, Name), Text)
    end,
    Write("lyn.json", <<"{\"bootstrap\": \"bootstrap.erl\"}">>),
    Write("lib/shop/host_prices.erl", <<"-module(host_prices).\n-include(\"lyn.hrl\").\n-export([of_tea/0]).\nof_tea() -> 12.\n">>),
    Write("bootstrap.erl", <<"-module(host_bootstrap).\n-export([init/0]).\ninit() -> 12 = host_prices:of_tea(), ok.\n">>),
    Write("ui/host_page.lyne", <<"-module(host_page).\n\n-page(\"/\").\nindex() -> <p>Tea: {host_prices:of_tea()}</p>.\n\n"
        "-route({post, \"/echo\"}).\necho(#{<<\"text\">> := T}) -> #{<<\"text\">> => T, <<\"token\">> => lyn:csrf_token()}.\n">>),
    try Fun(Dir, Write) after file:del_dir_r(Dir) end.

%% lib/ is loaded before bootstrap.erl and the pages, and `check` looks at it
own_modules_test() ->
    app(fun(Dir, Write) ->
        Client = lyn_test:new(Dir),
        ok = lyn_test:assert_see(lyn_test:get(Client, <<"/">>), <<"Tea: 12">>),
        ?assertMatch(#{errors := []}, lyn_project:check_all(Dir)),
        Write("lib/host_broken.erl", <<"-module(host_broken).\n-export([a/0]).\na() -> Missing.\n">>),
        ?assertMatch(#{errors := [{_, #{line := 3, message := <<"variable 'Missing' is unbound">>}}]}, lyn_project:check_all(Dir)),
        ?assertThrow({lyn_compile_error, _}, lyn_test:new(Dir)),
        Write("lib/host_broken.erl", <<"-module(lists).\n-export([a/0]).\na() -> 1.\n">>),
        ?assertMatch(#{errors := [{_, _}]}, lyn_project:check_all(Dir)),
        ?assertThrow({lyn_compile_error, _}, lyn_test:new(Dir)),
        ?assertEqual([3, 1], lists:reverse([1, 3]))
    end).

cowboy_test() ->
    stand_in(cowboy_req, "method(#{m := M}) -> M. path(#{p := P}) -> P. qs(_) -> <<>>. headers(#{h := H}) -> H. peer(_) -> {{127,0,0,1}, 5}. scheme(_) -> <<\"http\">>."
        " read_body(#{b := []} = R) -> {ok, <<>>, R}; read_body(#{b := [B]} = R) -> {ok, B, R}; read_body(#{b := [B | T]} = R) -> {more, B, R#{b := T}}."
        " reply(S, H, B, R) -> self() ! {reply, S, H, iolist_to_binary(B)}, R."),
    app(fun(Dir, Write) ->
        Project = lyn_project:load(Dir),
        Ask = fun(M, P, H, Parts) ->
            {ok, _, _} = lyn_cowboy:init(#{m => M, p => P, h => H, b => Parts}, #{project => Project}),
            receive {reply, S, Hs, B} -> {S, Hs, B} after 0 -> none end
        end,
        {200, _, Page} = Ask(<<"GET">>, <<"/">>, #{}, []),
        ?assertMatch({_, _}, binary:match(Page, <<"Tea: 12">>)),
        Json = #{<<"content-type">> => <<"application/json">>, <<"sec-fetch-site">> => <<"same-origin">>},
        {200, Hs, Echo} = Ask(<<"POST">>, <<"/echo">>, Json, [<<"{\"text\":">>, <<" \"hello\"}">>]),
        ?assertMatch({_, _}, binary:match(Echo, <<"\"hello\"">>)),
        ?assertMatch([<<"lyn_session=", _/binary>>], maps:get(<<"set-cookie">>, Hs)),
        ?assertMatch({403, _, _}, Ask(<<"POST">>, <<"/echo">>, Json#{<<"sec-fetch-site">> => <<"cross-site">>}, [<<"{}">>])),
        ?assertMatch({413, _, _}, Ask(<<"POST">>, <<"/echo">>, Json, lists:duplicate(18, binary:copy(<<"x">>, 1024 * 1024)))),
        lyn_live:allow_channel(<<"host">>, fun(_, _) -> true end),
        ?assertMatch({406, _, _}, Ask(<<"GET">>, <<"/_lyn/live?channels=host">>, #{<<"accept">> => <<"text/event-stream">>}, [])),
        ?assertMatch({200, _, _}, Ask(<<"GET">>, <<"/_lyn/live?channels=host">>, #{}, [])),
        %% Studio: Cowboy's peer is the connection's; a header names the visitor in any spelling
        Studio = #{<<"host">> => <<"localhost">>, <<"x-lyn-studio">> => <<"1">>},
        ?assertMatch({200, _, _}, Ask(<<"GET">>, <<"/_lyn/studio/api/overview">>, Studio, [])),
        ?assertMatch({403, _, _}, Ask(<<"GET">>, <<"/_lyn/studio/api/overview">>, Studio#{<<"x_forwarded_for">> => <<"203.0.113.9">>}, [])),
        ?assertMatch({403, _, _}, Ask(<<"GET">>, <<"/_lyn/studio/api/overview">>, Studio#{<<"x-forwarded-for">> => <<"127.0.0.1, 203.0.113.9">>}, [])),
        %% A file that doesn't compile: its page of the error, and Studio goes on
        Write("ui/api/broken.lyne", <<"-module(host_not_whole).\n-rpc.\nf( -> 1.\n">>),
        {500, _, Why} = Ask(<<"GET">>, <<"/">>, #{}, []),
        ?assertMatch({_, _}, binary:match(Why, <<"broken.lyne">>)),
        ?assertMatch({200, _, _}, Ask(<<"GET">>, <<"/_lyn/studio/api/overview">>, Studio, []))
    end).

%% Elli's `peer/1` may believe X-Forwarded-For: the stand-in's says what `peer` holds, as if a header had told it
elli_test() ->
    stand_in(elli_request, "method(#{m := M}) -> M. raw_path(#{p := P}) -> P. headers(#{h := H}) -> H. body(#{b := B}) -> B; body(_) -> <<>>."
                           " peer(#{peer := P}) -> P; peer(_) -> <<\"127.0.0.1\">>."
                           " to_proplist(#{s := S}) -> [{method, 'GET'}, {socket, S}]; to_proplist(_) -> [{method, 'GET'}]."),
    app(fun(Dir, _) ->
        Project = lyn_project:load(Dir),
        Ask = fun(P, H) -> lyn_cowboy:handle_elli(#{m => 'GET', p => P, h => H}, Project) end,
        {200, _, Page} = Ask(<<"/">>, []),
        ?assertMatch({_, _}, binary:match(iolist_to_binary(Page), <<"Tea: 12">>)),
        Host = {<<"Host">>, <<"127.0.0.1:8080">>},
        Studio = fun(Extra, H) -> element(1, lyn_cowboy:handle_elli(Extra#{m => 'GET', p => <<"/_lyn/studio">>, h => [Host | H]}, Project)) end,
        %% Without the connection: Elli's peer/1, unless a header names an address (in any spelling)
        ?assertEqual(200, Studio(#{}, [])),
        [?assertEqual({H, 403}, {H, Studio(#{}, [{H, <<"127.0.0.1">>}])})
         || H <- [<<"X-Forwarded-For">>, <<"X_Forwarded_For">>, <<"x.real.ip">>, <<"Forwarded">>, <<"CF-Connecting-IP">>]],
        ?assertEqual(403, Studio(#{peer => undefined}, [])),
        ?assertEqual(403, Studio(#{peer => <<"203.0.113.9">>}, [])),
        %% With it: the address that connected, whatever peer/1 says
        {ok, L} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}, binary, {active, false}]),
        {ok, Port} = inet:port(L),
        {ok, Out} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
        {ok, S} = gen_tcp:accept(L),
        try
            Sock = #{s => {plain, S}, peer => <<"203.0.113.9">>},
            ?assertEqual(200, Studio(Sock, [])),
            ?assertEqual(200, Studio(#{s => S, peer => <<"203.0.113.9">>}, [])),
            ?assertEqual(200, Studio(Sock, [{<<"X-Forwarded-For">>, <<"127.0.0.1">>}])),
            %% Every line of a name counts, whichever comes first
            ?assertEqual(403, Studio(Sock, [{<<"X-Forwarded-For">>, <<"203.0.113.9">>}, {<<"X-Forwarded-For">>, <<"127.0.0.1">>}])),
            ?assertEqual(403, Studio(Sock, [{<<"X-Forwarded-For">>, <<"127.0.0.1">>}, {<<"x-forwarded-for">>, <<"203.0.113.9">>}])),
            ?assertEqual(403, Studio(Sock, [{<<"X-Forwarded-For">>, <<"127.0.0.1">>}, {<<"X_Forwarded_For">>, <<"203.0.113.9">>}])),
            %% Over TLS the page's address is https: its own calls are, and its cookie is for that only
            Echo = fun(Socket) ->
                Own = [Host, {<<"Origin">>, <<"https://127.0.0.1:8080">>}, {<<"Content-Type">>, <<"application/json">>}],
                {Status, Out1, _} = lyn_cowboy:handle_elli(#{m => 'POST', p => <<"/echo">>, h => Own, b => <<"{\"text\": \"x\"}">>, s => Socket}, Project),
                {Status, [ok || {<<"set-cookie">>, C} <- Out1, binary:match(C, <<"; Secure">>) =/= nomatch]}
            end,
            ?assertEqual({200, [ok]}, Echo({ssl, S})),
            ?assertEqual({200, []}, Echo({plain, S})),
            %% A connection that can't be asked: as without one
            ?assertEqual(403, Studio(#{s => {ssl, not_a_socket}, peer => <<"203.0.113.9">>}, [])),
            ok = gen_tcp:close(S),
            ?assertEqual(403, Studio(#{s => {plain, S}, peer => <<"203.0.113.9">>}, [])),
            ?assertEqual(200, Studio(#{s => {plain, S}}, []))
        after
            gen_tcp:close(Out),
            gen_tcp:close(L)
        end
    end).
