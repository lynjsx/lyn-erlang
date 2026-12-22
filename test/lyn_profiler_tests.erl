-module(lyn_profiler_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% Studio's Requests tab: what the profiler keeps of a request, and what it never keeps (secrets, Lyn's own tools).

-define(MASK, <<"••••••••"/utf8>>).

profile(ReqMap, Res) -> profile(ReqMap, Res, fun() -> ok end).
profile(ReqMap, Res, During) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    lyn_profiler:clear(),
    Req = lyn_request:new(ReqMap),
    ok = lyn_profiler:start_request(Req),
    During(),
    ok = lyn_profiler:finish_request(Req, Res),
    lyn_state:clear_req(),
    case lyn_profiler:entries() of [E] -> E; [] -> none end.

json_res(Map, Status) -> lyn_response:json(Map, Status).

tools_are_not_recorded_test() ->
    [?assertEqual({P, none}, {P, profile(#{path => P}, lyn_response:text(<<"x">>))})
     || P <- [<<"/_lyn/studio/api/overview">>, <<"/_lyn/admin">>, <<"/_lyn/hmr/ws">>, <<"/_lyn/runtime.js">>, <<"/_lyn/nav.js">>, <<"/_lyn/hmr.js">>]],
    ?assertMatch(#{<<"path">> := <<"/_lyn/rpc">>}, profile(#{path => <<"/_lyn/rpc">>}, lyn_response:text(<<"x">>))),
    %% Without start_request nothing is kept, and a response the profiler can't read doesn't break the request
    lyn_state:clear_req(),
    ?assertEqual(ok, lyn_profiler:finish_request(lyn_request:new(#{}), lyn_response:text(<<"x">>))),
    ?assertEqual(none, profile(#{path => <<"/x">>}, #lyn_res{status = 200, body = 5})).

errors_test() ->
    ?assertMatch(#{<<"status">> := 500, <<"error">> := <<"boom">>}, profile(#{path => <<"/a">>}, json_res(#{<<"error">> => <<"boom">>}, 500))),
    ?assertMatch(#{<<"error">> := <<"Server error">>}, profile(#{path => <<"/a">>}, lyn_response:text(<<"<h1>oops</h1>">>, 502))),
    ?assertMatch(#{<<"error">> := null}, profile(#{path => <<"/a">>}, lyn_response:text(<<"fine">>, 404))).

bodies_test() ->
    Big = binary:copy(<<"a">>, 5000),
    #{<<"params">> := #{<<"body">> := Truncated}} = profile(#{method => <<"POST">>, path => <<"/a">>, body => Big}, lyn_response:text(<<>>)),
    ?assertEqual(<<(binary:copy(<<"a">>, 4096))/binary, "… (truncated)"/utf8>>, Truncated),
    ?assertMatch(#{<<"params">> := #{<<"body">> := <<"plain text">>}},
                 profile(#{method => <<"POST">>, path => <<"/a">>, body => <<"plain text">>, headers => #{<<"content-type">> => <<"text/plain">>}},
                         lyn_response:text(<<>>))),
    ?assertMatch(#{<<"params">> := #{<<"body">> := <<"(3 bytes)">>}},
                 profile(#{method => <<"POST">>, path => <<"/a">>, body => <<255, 254, 253>>, headers => #{<<"content-type">> => <<"application/octet-stream">>}},
                         lyn_response:text(<<>>))),
    %% A form's password, and the same value bound to a query, are masked
    E = profile(#{method => <<"POST">>, path => <<"/login">>, body => <<"email=a%40b.c&password=hunter2">>,
                  headers => #{<<"content-type">> => <<"application/x-www-form-urlencoded">>}},
                lyn_response:text(<<"ok">>),
                fun() -> lyn_profiler:record_sql(<<"SELECT * FROM users WHERE pw = ?">>, [<<"hunter2">>, 7, <<"$2y$10$abc">>, undefined], 1500) end),
    ?assertMatch(#{<<"params">> := #{<<"body">> := #{<<"email">> := <<"a@b.c">>, <<"password">> := ?MASK}}}, E),
    ?assertMatch(#{<<"queries">> := [#{<<"bindings">> := [?MASK, 7, ?MASK, null], <<"rows">> := 0, <<"durationMs">> := 1.5}], <<"queryCount">> := 1}, E),
    ?assertEqual(nomatch, binary:match(lyn_json:encode(E), <<"hunter2">>)).

rpc_test() ->
    Rpc = fun(Args) ->
        Body = lyn_json:encode(#{<<"fn">> => <<"nowhere:unknown">>, <<"args">> => Args}),
        #{<<"params">> := #{<<"rpc">> := R}} = profile(#{method => <<"POST">>, path => <<"/_lyn/rpc">>, body => Body,
                                                        headers => #{<<"content-type">> => <<"application/json">>}}, lyn_response:text(<<>>)),
        maps:get(<<"args">>, R)
    end,
    %% A function nobody knows keeps no text arguments
    ?assertEqual([?MASK, 5, true, [1]], Rpc([<<"maybe a secret">>, 5, true, [1]])),
    ?assertEqual(#{<<"token">> => ?MASK, <<"n">> => 1}, Rpc(#{<<"token">> => <<"t">>, <<"n">> => 1})),
    ?assertEqual(7, Rpc(7)).

values_test() ->
    Deep = lists:foldl(fun(_, Acc) -> #{<<"d">> => Acc} end, <<"bottom">>, lists:seq(1, 9)),
    E = profile(#{path => <<"/v">>, query_string => <<"q=1">>, headers => #{<<"cookie">> => <<"s=1">>, <<"x-api-key">> => <<"k">>, <<"accept">> => <<"*/*">>}},
                (json_res(#{<<"deep">> => Deep, <<"list">> => "text", <<"secret">> => <<"x">>}, 200))#lyn_res{headers = #{<<"content-type">> => <<"application/json">>, x_atom => [1, 2]}},
                fun() ->
                    lyn_profiler:set_route(<<"page">>, <<"/v/:id">>, <<"m:f">>, #{id => {tuple, 1}, "list key" => ok, [16#110000] => x, 1.5 => <<"f">>}),
                    lyn_profiler:record_rpc(<<"m:f">>, 2500, ok)
                end),
    ?assertMatch(#{<<"uri">> := <<"/v?q=1">>, <<"route">> := #{<<"kind">> := <<"page">>, <<"pattern">> := <<"/v/:id">>},
                   <<"rpcs">> := [#{<<"fn">> := <<"m:f">>, <<"status">> := <<"ok">>, <<"durationMs">> := 2.5}]}, E),
    #{<<"params">> := #{<<"route">> := RouteParams}, <<"headers">> := H, <<"response">> := #{<<"preview">> := Preview, <<"headers">> := RH}} = E,
    ?assertEqual(#{<<"id">> => <<"{tuple,1}">>, <<"list key">> => <<"ok">>, <<"?">> => <<"x">>, <<"1.5">> => <<"f">>}, RouteParams),
    ?assertMatch(#{<<"cookie">> := ?MASK, <<"x-api-key">> := ?MASK, <<"accept">> := <<"*/*">>}, H),
    ?assertMatch(#{<<"x_atom">> := [1, 2]}, RH),
    ?assertMatch(#{<<"list">> := <<"text">>, <<"secret">> := ?MASK}, Preview),
    %% Deeper than six levels: cut
    ?assertNotEqual(nomatch, binary:match(lyn_json:encode(Preview), <<"…"/utf8>>)),
    %% A long body that isn't JSON: its start
    #{<<"response">> := #{<<"preview">> := Long}} = profile(#{path => <<"/l">>}, lyn_response:text(binary:copy(<<"b">>, 600))),
    ?assertEqual(<<(binary:copy(<<"b">>, 512))/binary, "…"/utf8>>, Long),
    ?assertMatch(#{<<"response">> := #{<<"preview">> := null}}, profile(#{path => <<"/e">>}, lyn_response:text(<<>>))).

compile_and_list_test() ->
    lyn_state:delete_global(profiler, last_compile),
    ?assertEqual(null, lyn_profiler:last_compile()),
    ok = lyn_profiler:record_compile(12345, 3, 4),
    ?assertMatch(#{<<"durationMs">> := 12.35, <<"compiledFiles">> := 3, <<"totalFiles">> := 4}, lyn_profiler:last_compile()),
    _ = profile(#{path => <<"/r">>}, lyn_response:text(<<>>)),
    ?assertEqual(lyn_profiler:entries(), lyn_profiler:recent()),
    %% At most 80 kept
    lyn_profiler:clear(),
    [begin
         lyn_state:clear_req(),
         Req = lyn_request:new(#{path => integer_to_binary(N)}),
         lyn_profiler:start_request(Req),
         lyn_profiler:finish_request(Req, lyn_response:text(<<>>))
     end || N <- lists:seq(1, 85)],
    ?assertEqual(80, length(lyn_profiler:entries())),
    ?assertMatch([#{<<"path">> := <<"85">>} | _], lyn_profiler:entries()),
    lyn_profiler:clear().
