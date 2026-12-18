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
    app(fun(Dir, _) ->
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
        ?assertMatch({200, _, _}, Ask(<<"GET">>, <<"/_lyn/live?channels=host">>, #{}, []))
    end).

elli_test() ->
    stand_in(elli_request, "method(#{m := M}) -> M. raw_path(#{p := P}) -> P. headers(#{h := H}) -> H. body(_) -> <<>>. peer(_) -> <<\"127.0.0.1\">>."),
    app(fun(Dir, _) ->
        Project = lyn_project:load(Dir),
        Ask = fun(P, H) -> lyn_cowboy:handle_elli(#{m => 'GET', p => P, h => H}, Project) end,
        {200, _, Page} = Ask(<<"/">>, []),
        ?assertMatch({_, _}, binary:match(iolist_to_binary(Page), <<"Tea: 12">>)),
        %% Who writes X-Forwarded-For isn't this computer
        Host = {<<"Host">>, <<"127.0.0.1:8080">>},
        ?assertMatch({200, _, _}, Ask(<<"/_lyn/studio">>, [Host])),
        ?assertMatch({403, _, _}, Ask(<<"/_lyn/studio">>, [Host, {<<"X-Forwarded-For">>, <<"127.0.0.1">>}]))
    end).
