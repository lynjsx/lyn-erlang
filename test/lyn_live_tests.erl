-module(lyn_live_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").
-compile(nowarn_update_literal).
-export([with_app/2, with_server/2, raw/2, rest/2]).

%% The server on its port: what it answers to requests that aren't whole, aren't HTTP or never end; pages, files and
%% functions; and the two streams (live updates, reloading while you write).

app_files() ->
    #{
        "lyn.json" => <<"{\"name\": \"Live\", \"limits\": {\"headerTimeout\": 1, \"bodyTimeout\": 1, \"maxBodyBytes\": 1000, \"maxConnections\": 6}}">>,
        "public/a b.txt" => <<"hello">>,
        "public/.env" => <<"SECRET=1">>,
        "public/.well-known/ok.txt" => <<"ok">>,
        "public/.well-known/.hidden" => <<"no">>,
        "public/x.unknown" => <<0, 1>>,
        "ui/pages/index.lyne" => <<"-module(live_index).\n-page(\"/\").\nindex() ->\n    N = state(0),\n    <main><button onClick={fun() -> N := add(N, 1) end}>{N}</button></main>.\n\n-rpc.\nadd(A, B) -> A + B.\n">>,
        "ui/pages/doc.lyne" => <<"-module(live_doc).\n-page(\"/doc\").\ndoc() ->\n    lyn:title(<<\"A & <b> \\\\1\">>),\n    <html><head><title>Old</title></head><body><p>x</p></body></html>.\n">>,
        "ui/pages/bare.lyne" => <<"-module(live_bare).\n-page(\"/bare\").\nbare() ->\n    lyn:title(<<\"New\">>),\n    <html><head></head><body><p>x</p></body></html>.\n">>,
        "ui/pages/away.lyne" => <<"-module(live_away).\n-page(\"/away/:to\").\naway(#{<<\"to\">> := To}) ->\n    case To of <<\"in\">> -> lyn_page:redirect(<<\"/doc\">>); _ -> lyn_page:redirect_external(<<\"https://example.test/\">>) end,\n    <p>x</p>.\n">>,
        "ui/pages/members.lyne" => <<"-module(live_members).\n-page(\"/members\").\n-permission(<<\"see.members\">>).\nmembers() -> <p>members</p>.\n">>,
        "ui/pages/mine.lyne" => <<"-module(live_mine).\n-page(\"/mine\").\n-auth(#{redirect => <<\"/enter\">>}).\nmine() -> <p>mine</p>.\n">>,
        "ui/api/api.lyne" => <<"-module(live_api).\n-route({get, \"/api/n\"}).\nn(_) -> #{<<\"n\">> => 1}.\n\n-route({post, \"/api/n\"}).\npost_n(_) -> #{<<\"n\">> => 2}.\n\n-route({delete, \"/api/n\"}).\ngone(_) -> not_found().\n\nnot_found() -> lyn_rpc_error:not_found(\"No such ž\").\n\n-route({get, \"/api/crash\"}).\ncrash(_) -> error(<<\"secret detail\">>).\n">>
    }.

with_app(Fun) -> with_app(app_files(), Fun).
with_app(Files, Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    try lyn_db:close() catch _:_ -> ok end,
    Dir = lyn_test:tmp_dir("live é"),
    maps:foreach(fun(F, Text) -> Path = filename:join(Dir, F), ok = filelib:ensure_dir(Path), ok = file:write_file(Path, Text) end, Files),
    try Fun(lyn_test:new(Dir), Dir)
    after lyn_state:clear_req(), file:del_dir_r(Dir) end.

with_server(#{project := #{config := Cfg} = Project}, Fun) ->
    {ok, Pid, Port} = lyn_http_server:start_link(Project#{config => Cfg#lyn_config{port = 0}}),
    unlink(Pid),
    try Fun(Port) after lyn_http_server:stop(Pid) end.

open(Port, Bytes) ->
    {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    [begin ok = gen_tcp:send(S, B), timer:sleep(20) end || B <- lists:flatten([Bytes])],
    S.

raw(Port, Bytes) ->
    S = open(Port, Bytes),
    Answer = rest(S, <<>>),
    gen_tcp:close(S),
    Answer.

rest(S, Acc) ->
    case gen_tcp:recv(S, 0, 8000) of {ok, B} -> rest(S, <<Acc/binary, B/binary>>); {error, _} -> Acc end.

%% What comes until it has this text in it
until(S, Text) -> until(S, Text, <<>>).
until(S, Text, Acc) ->
    case binary:match(Acc, Text) of
        nomatch ->
            case gen_tcp:recv(S, 0, 8000) of {ok, B} -> until(S, Text, <<Acc/binary, B/binary>>); {error, Why} -> error({Why, Acc}) end;
        _ -> Acc
    end.

status(<<"HTTP/1.1 ", S:3/binary, _/binary>>) -> binary_to_integer(S);
status(<<>>) -> closed.

-define(HOST, "Host: localhost\r\n").

requests_test_() ->
    {timeout, 60, fun() ->
        with_app(fun(Client, _) ->
            with_server(Client, fun(Port) ->
                Status = fun(Bytes) -> status(raw(Port, Bytes)) end,
                Post = fun(Headers, Body) -> Status([<<"POST /api/n HTTP/1.1\r\n", ?HOST, Headers/binary, "\r\n">>, Body]) end,
                ?assertEqual(200, Status([<<"GET /api/n HTTP/1.1\r\nHost: loc">>, <<"alhost\r\n\r\n">>])),
                ?assertEqual([], [L || L <- [<<"GET http://localhost/ HTTP/1.1">>, <<"GET  / HTTP/1.1">>, <<"GET / HTTP/2">>, <<"GET /">>, <<"/">>, <<"G=T / HTTP/1.1">>], Status(<<L/binary, "\r\n\r\n">>) =/= 400]),
                %% Headers that two servers could read in two ways
                ?assertEqual([], [H || H <- [<<"no colon">>, <<" folded: x">>, <<"a b: c">>, <<"x: a", 0, "b">>, <<"x: a\nb: c">>, <<"content-length: 1\r\ncontent-length: 1">>, <<"host: a">>, <<"authorization: a\r\nauthorization: b">>,
                                             <<"content-length: +1">>, <<"content-length: 1, 1">>, <<"content-length: ">>, <<"content-length : 0">>, <<"transfer-encoding: chunked, chunked">>],
                                 Post(<<H/binary, "\r\n">>, <<>>) =/= 400]),
                Many = [<<"x-", (integer_to_binary(I))/binary, ": 1\r\n">> || I <- lists:seq(1, 300)],
                ?assertEqual(400, Status(iolist_to_binary(["GET / HTTP/1.1\r\n", ?HOST, Many, "\r\n"]))),
                ?assertEqual([431, 431], [Status(iolist_to_binary(["GET / HTTP/1.1\r\n", ?HOST, "x: ", binary:copy(<<"a">>, 200000), End])) || End <- ["\r\n\r\n", ""]]),
                %% Never finished
                ?assertEqual([408, closed, 408, 408, 408], [Status(B) || B <- [<<"GET / HT">>, <<>>, <<"POST /api/n HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nab">>,
                                                                                <<"POST /api/n HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nab">>,
                                                                                <<"POST /api/n HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n0\r\nx: 1\r\n">>]]),
                %% Bodies in pieces
                Chunked = fun(Body) -> Post(<<"Transfer-Encoding: Chunked\r\n">>, Body) end,
                ?assertEqual([200, 200], [Chunked(B) || B <- [[<<"2;note=1\r\n">>, <<"ab">>, <<"\r">>, <<"\n0\r\n">>, <<"x: 1\r\n\r\n">>], <<"0\r\n\r\n">>]]),
                ?assertEqual([], [B || B <- [<<"2\r\nabc\r\n0\r\n\r\n">>, <<"0x2\r\nab\r\n0\r\n\r\n">>, <<"\r\n">>, <<(binary:copy(<<"1">>, 1100))/binary>>, <<"0\r\n", (binary:copy(<<"x: 1\r\n">>, 30))/binary, "\r\n">>], Chunked(B) =/= 400]),
                ?assertEqual([413, 413], [Chunked(<<"3e9\r\n">>), Post(<<"Content-Length: 1001\r\n">>, <<>>)]),
                ?assertMatch(<<"HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 ", _/binary>>, raw(Port, [<<"POST /api/n HTTP/1.1\r\n", ?HOST, "Expect: 100-continue\r\nContent-Length: 2\r\n\r\n">>, <<"ab">>])),
                %% The answer to HEAD is the one to GET, without its body
                Head = raw(Port, <<"HEAD /a%20b.txt HTTP/1.1\r\n", ?HOST, "\r\n">>),
                ?assertMatch({200, {_, _}, {_, 4}}, {status(Head), binary:match(Head, <<"content-length: 5\r\n">>), {byte_size(Head), byte_size(hd(tl(binary:split(Head, <<"\r\n\r\n">>)))) + 4}}),
                %% More connections than the app allows: refused at once, and room again when some are gone
                Held = [open(Port, <<"GET / HTTP">>) || _ <- lists:seq(1, 6)],
                timer:sleep(100),
                ?assertEqual(503, status(rest(open(Port, []), <<>>))),
                [gen_tcp:close(S) || S <- Held],
                timer:sleep(1200),
                ?assertEqual(200, Status(<<"GET /api/n HTTP/1.1\r\n", ?HOST, "\r\n">>))
            end)
        end)
    end}.

answers_test() ->
    with_app(fun(Client, _) ->
        Get = fun(P) -> lyn_test:get(Client, P) end,
        S = fun(P) -> #{status := St, body := B} = Get(P), {St, B} end,
        ?assertMatch(#{json := #{<<"ok">> := true}}, Get(<<"/_lyn/health">>)),
        %% The runtime is kept for good only under its own version
        #{body := Js, headers := #{<<"cache-control">> := <<"no-cache">>}} = Get(<<"/_lyn/runtime.js?v=old">>),
        ?assertMatch(#{body := Js, headers := #{<<"cache-control">> := <<"public, max-age=31536000, immutable">>}}, Get(<<"/_lyn/runtime.js?v=", (lyn_browser_runtime:version())/binary>>)),
        [?assertMatch({200, <<_:100/binary, _/binary>>}, S(P)) || P <- [<<"/_lyn/nav.js">>, <<"/_lyn/hmr.js">>]],
        %% Files: only what is meant to be seen
        ?assertEqual([{200, <<"hello">>}, {200, <<"ok">>}], [S(P) || P <- [<<"/a%20b.txt">>, <<"/.well-known/ok.txt">>]]),
        ?assertMatch(#{headers := #{<<"content-type">> := <<"application/octet-stream">>}}, Get(<<"/x.unknown">>)),
        [?assertMatch({P, {404, _}}, {P, S(P)}) || P <- [<<"/.env">>, <<"/.well-known/.hidden">>, <<"/.well-known/../.env">>, <<"/%2e%2e/lyn.json">>, <<"/a b.txt%00">>, <<"/..%5clyn.json">>, <<"/public/a%20b.txt">>, <<"/%ff">>]],
        %% A page that is a whole document
        {200, Doc} = S(<<"/doc">>),
        ?assertMatch({_, _}, binary:match(Doc, <<"<head><title>A &amp; &lt;b&gt; \\1</title>">>)),
        ?assertEqual(nomatch, binary:match(Doc, <<"Old">>)),
        ?assertMatch({200, _}, S(<<"/bare">>)),
        ?assertMatch({_, _}, binary:match(element(2, S(<<"/bare">>)), <<"<head><title>New</title>\n">>)),
        ?assertMatch([#{status := 302, headers := #{<<"location">> := <<"/doc">>}}, #{status := 302, headers := #{<<"location">> := <<"https://example.test/">>}}, #{status := 302, headers := #{<<"location">> := <<"/enter">>}}],
                     [Get(P) || P <- [<<"/away/in">>, <<"/away/out">>, <<"/mine">>]]),
        ?assertMatch({_, #lyn_res{status = 403, body = _}}, {members, member(Client)}),
        %% Endpoints
        ?assertMatch(#{status := 200, json := #{<<"n">> := 2}}, lyn_test:post_json(Client, <<"/api/n">>, #{})),
        ?assertMatch(#{status := 404, json := #{<<"ok">> := false}}, lyn_test:post_json(Client, <<"/api/nothing">>, #{})),
        ?assertMatch(#{status := 403}, lyn_test:post_json(Client, <<"/api/n">>, #{}, #{headers => #{<<"origin">> => <<"https://evil.example">>}})),
        ?assertMatch(#lyn_res{status = 404}, handle(Client, #{method => <<"DELETE">>, path => <<"/api/n">>})),
        [?assertMatch({M, #lyn_res{status = 403}}, {M, handle(Client, #{method => M, path => <<"/api/n">>, headers => #{<<"origin">> => <<"https://evil.example">>}})}) || M <- [<<"DELETE">>, <<"PUT">>, <<"PATCH">>], M =:= <<"DELETE">>],
        %% A crash says what happened to who develops, and to nobody else
        Json = #{headers => #{<<"accept">> => <<"application/json">>}},
        Crash = fun(Debug) -> #{body := B, status := 500} = lyn_test:get(debug(Client, Debug), <<"/api/crash">>, Json), B end,
        ?assertMatch({_, _}, binary:match(Crash(true), <<"secret detail">>)),
        ?assertEqual({ok, #{<<"ok">> => false, <<"error">> => <<"Internal server error">>}}, lyn_json:decode_safe(Crash(false))),
        %% Server functions
        ?assertMatch(#{status := 405}, Get(<<"/_lyn/rpc">>)),
        ?assertMatch(#{status := 415}, lyn_test:post(Client, <<"/_lyn/rpc">>, #{<<"fn">> => <<"live_index:add">>})),
        ?assertMatch(#{status := 403}, lyn_test:post_json(Client, <<"/_lyn/rpc">>, #{<<"fn">> => <<"live_index:add">>, <<"args">> => [1, 2]})),
        #{client := C1} = Get(<<"/">>),
        ?assertMatch(#{status := 200, json := #{<<"result">> := 3}}, lyn_test:rpc(C1, "live_index:add", [1, 2]))
    end).

handle(#{project := Project}, Req) -> lyn_http_app:handle(lyn_request:new(Req), Project).
debug(#{project := #{config := Cfg} = Project} = Client, Debug) -> Client#{project := Project#{config := Cfg#lyn_config{debug = Debug}}}.

%% A visitor who is signed in and may not see the page
member(#{project := #{config := Cfg} = Project}) ->
    {Req, _} = lyn_auth:hydrate_request(lyn_request:new(#{path => <<"/">>}), Cfg),
    lyn_auth:login(#{<<"id">> => 1, <<"permissions">> => []}),
    #lyn_res{cookies = [Cookie | _]} = lyn_auth:persist_request_session(Req, lyn_response:text(<<>>), undefined, Cfg),
    lyn_http_app:handle(lyn_request:new(#{path => <<"/members">>, headers => #{<<"cookie">> => hd(binary:split(Cookie, <<";">>))}}), Project).

%% ---------------------------------------------------------------------------------------------
%% Live updates

live_test_() ->
    {timeout, 60, fun() ->
        with_app(fun(#{project := #{config := Cfg}} = Client, _) ->
            lyn_state:put_req(config, Cfg),
            Grant = lyn_live:sign_grant([<<"orders:1">>]),
            lyn_live:allow_channel(<<"news*">>, fun(_, C) -> C =/= <<"news:secret">> end),
            lyn_live:allow_channel("broken", fun(_, _) -> error(x) end),
            try
                Ask = fun(Q) -> #{status := S, json := J} = lyn_test:get(Client, <<"/_lyn/live?", Q/binary>>), {S, J} end,
                ?assertMatch([{400, _}, {400, _}, {403, _}, {403, _}, {403, _}],
                             [Ask(Q) || Q <- [<<>>, iolist_to_binary(["channels=", lists:join(",", [integer_to_binary(I) || I <- lists:seq(1, 65)])]), <<"channels=orders:1">>, <<"channels=broken,news:secret">>, <<"channels=orders:2&grants=", Grant/binary>>]]),
                {200, #{<<"cursor">> := Now}} = Ask(<<"channels=news">>),
                N = lyn_live:publish("orders:1", #{<<"n">> => <<"é\n\nevent: x"/utf8>>}),
                _ = lyn_live:publish(<<"orders:2">>, 2),
                _ = lyn_live:publish(news_today, 3),
                Since = integer_to_binary(Now),
                ?assertMatch({200, #{<<"events">> := [#{<<"id">> := N, <<"channel">> := <<"orders:1">>}, #{<<"channel">> := <<"news_today">>, <<"payload">> := 3}]}},
                             Ask(<<"channels=orders:1,orders:2,news_today&since=", Since/binary, "&grants=junk,", Grant/binary>>)),
                ?assertMatch({200, #{<<"events">> := []}}, Ask(<<"channels=news_today&since=999999999999999">>)),
                with_server(Client, fun(Port) ->
                    %% The stream: what was missed first, then what happens; each event on lines of its own
                    S = open(Port, <<"GET /_lyn/live?channels=orders:1&since=", Since/binary, "&grants=", Grant/binary, " HTTP/1.1\r\n", ?HOST, "Accept: text/event-stream\r\n\r\n">>),
                    First = until(S, <<"event: connected">>),
                    ?assertMatch({_, _}, binary:match(First, <<"content-type: text/event-stream">>)),
                    [_, Missed] = binary:split(First, <<"event: update\ndata: ">>),
                    ?assertMatch({ok, #{<<"id">> := N, <<"payload">> := #{<<"n">> := <<"é\n\nevent: x"/utf8>>}}}, lyn_json:decode_safe(hd(binary:split(Missed, <<"\n\n">>)))),
                    lyn_live:publish(<<"orders:2">>, <<"not this">>),
                    lyn_live:publish(<<"orders:1">>, <<"this">>),
                    Next = until(S, <<"\"this\"">>),
                    ?assertEqual(nomatch, binary:match(Next, <<"not this">>)),
                    gen_tcp:close(S),
                    %% It notices that the visitor has gone
                    [begin lyn_live:publish(<<"orders:1">>, I), timer:sleep(20) end || I <- [1, 2, 3]],
                    ?assertMatch(#{subs := Subs} when map_size(Subs) =:= 0, sys:get_state(lyn_live)),
                    %% Another site's page can't listen
                    ?assertEqual(403, status(raw(Port, <<"GET /_lyn/live?channels=news&stream=1 HTTP/1.1\r\n", ?HOST, "Sec-Fetch-Site: cross-site\r\n\r\n">>)))
                end),
                %% What a render read
                ?assertEqual({ok, [<<"a">>, <<"b">>]}, lyn_live:track_reads(fun() -> lyn_live:record_read(b), lyn_live:record_read(a), {inner, [<<"c">>]} = lyn_live:track_reads(fun() -> lyn_live:record_read("c"), inner end), ok end)),
                ?assertEqual(ok, lyn_live:record_read(outside)),
                %% Another user's grant, and one that ran out
                lyn_state:put_req(current_user, #{<<"id">> => 1}),
                Theirs = lyn_live:sign_grant([<<"orders:1">>]),
                ?assertEqual([true, false, false], [lyn_live:may_listen(<<"orders:1">>, [G], U, Cfg) || {G, U} <- [{Theirs, #{id => 1}}, {Theirs, #{id => 2}}, {Grant, #{id => 1}}]]),
                Old = lyn_auth:sign_token(#{<<"ch">> => [<<"orders:1">>], <<"u">> => <<>>}, lyn_config:key_for(Cfg, <<"live">>), #{typ => <<"live">>, ttl => -1}),
                ?assertEqual(false, lyn_live:may_listen(<<"orders:1">>, [Old], undefined, Cfg)),
                gen_server:cast(lyn_live, {unsubscribe, self()}),
                whereis(lyn_live) ! anything,
                ?assert(is_integer(lyn_live:latest_cursor()))
            after [lyn_state:delete_global(live_channels, C) || C <- [<<"news*">>, <<"broken">>]] end
        end)
    end}.

%% Reloading: a change is told to the pages that are open, and so is a mistake in it
hot_reload_test_() ->
    {timeout, 60, fun() ->
        with_app(fun(#{project := #{config := Cfg} = Project} = Client0, Dir) ->
            Client = Client0#{project := Project#{config := Cfg#lyn_config{hot_reload = true}}},
            _ = lyn_hmr:start_link(),
            lyn_hmr:watch_project(maps:get(project, Client)),
            with_server(Client, fun(Port) ->
                S = open(Port, <<"GET /_lyn/hmr HTTP/1.1\r\n", ?HOST, "\r\n">>),
                _ = until(S, <<"{\"ok\":true}">>),
                lyn_hmr:broadcast(#{<<"type">> => <<"note">>}),
                _ = until(S, <<"event: hmr\ndata: {\"type\":\"note\"}">>),
                Page = filename:join([Dir, "ui", "pages", "bare.lyne"]),
                Change = fun(Text, Age) -> ok = file:write_file(Page, Text), ok = file:change_time(Page, calendar:system_time_to_local_time(erlang:system_time(second) + Age, second)) end,
                Change(<<"-module(live_bare).\n-page(\"/bare\").\nbare() -> <p>changed</p>.\n">>, 10),
                Update = until(S, <<"\"update\"">>),
                ?assertMatch({_, _}, binary:match(Update, <<"bare.lyne">>)),
                ?assertMatch(#{body := B} when is_binary(B), lyn_test:get(Client#{project := lyn_project:current()}, <<"/bare">>)),
                Change(<<"-module(live_bare).\n-page(\"/bare\").\nbare() -> <p>.\n">>, 20),
                Error = until(S, <<"\"error\"">>),
                ?assertMatch({_, _}, binary:match(<<Error/binary, (until(S, <<"\n\n">>, Error))/binary>>, <<"bare.lyne">>)),
                gen_tcp:close(S),
                [begin lyn_hmr:broadcast(#{}), timer:sleep(20) end || _ <- [1, 2, 3]],
                whereis(lyn_hmr) ! anything,
                ?assertMatch(#{subs := Subs} when map_size(Subs) =:= 0, sys:get_state(lyn_hmr))
            end),
            %% Not outside development
            ?assertMatch(#lyn_res{status = 404}, handle(Client0#{project := Project#{config := Cfg#lyn_config{hot_reload = false}}}, #{path => <<"/_lyn/hmr">>, headers => #{<<"host">> => <<"localhost">>}}))
        end)
    end}.
