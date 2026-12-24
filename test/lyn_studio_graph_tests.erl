-module(lyn_studio_graph_tests).
-include_lib("eunit/include/eunit.hrl").

%% Lyn Studio's component graph (`GET /_lyn/studio/api/graph`, lyn_graph)

graph(Files) ->
    {ok, _} = application:ensure_all_started(lyn),
    Dir = lyn_test:tmp_dir("graph"),
    maps:foreach(fun(F, Text) ->
        Path = filename:join(Dir, F),
        ok = filelib:ensure_dir(Path),
        ok = file:write_file(Path, Text)
    end, Files#{"lyn.json" => <<"{\"sources\": [\"ui\"], \"pages\": \"ui/pages\"}">>}),
    try
        lyn_json:decode(lyn_json:encode(lyn_graph:build(lyn_config:load_file(list_to_binary(Dir)))))
    after
        file:del_dir_r(Dir)
    end.

component(Id, #{<<"components">> := Cs}) ->
    [C] = [C || #{<<"id">> := I} = C <- Cs, I =:= Id],
    C.

component_graph_test() ->
    G = graph(#{
        "ui/pages/layout.lyne" => <<"-module(g_layout).\n\n-layout.\nlayout(Props) ->\n    <div><CartBadge />{maps:get(<<\"children\">>, Props)}</div>.\n">>,
        "ui/pages/index.lyne" => <<"-module(g_index).\n\n-page(\"/\").\nindex() ->\n    lyn:provide(<<\"cart\">>, #{}),\n"
            "    <main>\n        {[<Card title={T} count={1}>more</Card> || T <- [<<\"a\">>]]}\n"
            "        <BuyButton sku=\"tea\" key=\"k\" />\n        {badge(<<\"new\">>, <<\"info\">>)}\n        <Missing />\n    </main>.\n\n"
            "badge(Label, Tone) -> <span class={Tone}>{Label}</span>.\n">>,
        "ui/components/card.lyne" => <<"-module(g_card).\n\n-component.\ncard(#{<<\"title\">> := Title} = Props) ->\n"
            "    Count = maps:get(<<\"count\">>, Props, 0),\n    <div>{Title} {Count} {maps:get(<<\"children\">>, Props)}</div>.\n">>,
        "ui/components/shop.lyne" => <<"-module(g_shop).\n\n-component.\nbuy_button(#{<<\"sku\">> := Sku}) ->\n"
            "    Cart = context(<<\"cart\">>, #{}),\n    <button onClick={fun() -> Cart := maps:put(Sku, 1, Cart) end}>Buy</button>.\n\n"
            "-component.\ncart_badge() ->\n    Cart = context(<<\"cart\">>, #{}),\n    <span>{maps:size(Cart)}</span>.\n\n"
            "cart_now() -> lyn:context(<<\"cart\">>, #{}).\n">>,
        "ui/components/broken.lyne" => <<"-module(g_broken).\n\n-component.\nbroken() ->\n    <div>.\n">>
    }),
    #{<<"components">> := Cs, <<"contexts">> := Ctxs, <<"problems">> := Problems} = G,

    %% Sorted by file, then line
    ?assertEqual([<<"g_card:card">>, <<"g_shop:buy_button">>, <<"g_shop:cart_badge">>, <<"g_index:index">>, <<"g_index:badge">>, <<"g_layout:layout">>],
        [I || #{<<"id">> := I} <- Cs]),

    %% Props: required from the head's pattern, the default as written
    Card = component(<<"g_card:card">>, G),
    ?assertMatch(#{<<"name">> := <<"card">>, <<"file">> := <<"ui/components/card.lyne">>, <<"line">> := 4, <<"kind">> := <<"component">>}, Card),
    ?assertEqual([#{<<"name">> => <<"title">>, <<"type">> => <<>>, <<"required">> => true, <<"default">> => null},
                  #{<<"name">> => <<"count">>, <<"type">> => <<>>, <<"required">> => false, <<"default">> => <<"0">>},
                  #{<<"name">> => <<"children">>, <<"type">> => <<>>, <<"required">> => true, <<"default">> => null}],
        maps:get(<<"props">>, Card)),
    %% One prop per argument when there are several
    ?assertEqual([<<"label">>, <<"tone">>], [N || #{<<"name">> := N} <- maps:get(<<"props">>, component(<<"g_index:badge">>, G))]),

    %% A page with its route and layout; what it renders, a tag inside a list comprehension too
    Index = component(<<"g_index:index">>, G),
    ?assertMatch(#{<<"kind">> := <<"page">>, <<"route">> := <<"/">>, <<"layouts">> := [<<"g_layout:layout">>], <<"props">> := []}, Index),
    ?assertEqual([{<<"g_card:card">>, <<"Card">>, [<<"title">>, <<"count">>, <<"children">>], 7},
                  {<<"g_shop:buy_button">>, <<"BuyButton">>, [<<"sku">>], 8},
                  {<<"g_index:badge">>, <<"badge">>, [], 9},
                  {null, <<"Missing">>, [], 10}],
        [{C, T, P, L} || #{<<"component">> := C, <<"tag">> := T, <<"props">> := P, <<"line">> := L} <- maps:get(<<"renders">>, Index)]),
    ?assertMatch(#{<<"kind">> := <<"layout">>, <<"route">> := null,
                   <<"renders">> := [#{<<"component">> := <<"g_shop:cart_badge">>}]}, component(<<"g_layout:layout">>, G)),

    %% A context written by a handler and read by another component; the page gives it its value on the server
    ?assertMatch([#{<<"id">> := <<"client:cart">>, <<"key">> := <<"cart">>, <<"kind">> := <<"client">>, <<"access">> := <<"write">>, <<"variable">> := <<"Cart">>}],
        maps:get(<<"contexts">>, component(<<"g_shop:buy_button">>, G))),
    ?assertMatch([#{<<"id">> := <<"client:cart">>, <<"access">> := <<"read">>}], maps:get(<<"contexts">>, component(<<"g_shop:cart_badge">>, G))),
    ?assertMatch([#{<<"id">> := <<"client:cart">>, <<"access">> := <<"write">>}], maps:get(<<"contexts">>, Index)),
    ?assertEqual([#{<<"id">> => <<"client:cart">>, <<"key">> => <<"cart">>, <<"kind">> => <<"client">>, <<"default">> => <<"#{}">>,
                    <<"readers">> => [<<"g_shop:buy_button">>, <<"g_shop:cart_badge">>, <<"g_shop:cart_now">>],
                    <<"writers">> => [<<"g_index:index">>, <<"g_shop:buy_button">>]}],
        [C#{<<"readers">> => lists:sort(R), <<"writers">> => lists:sort(W)} || #{<<"readers">> := R, <<"writers">> := W} = C <- Ctxs]),

    %% The file that doesn't parse is reported, and the rest is still drawn
    ?assertMatch([#{<<"file">> := <<"ui/components/broken.lyne">>, <<"line">> := L, <<"message">> := <<_/binary>>}] when L > 0, Problems).

studio_has_the_graph_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    Client = lyn_test:new(<<"examples/board">>),
    Page = lyn_test:get(Client, <<"/_lyn/studio">>),
    ok = lyn_test:assert_status(Page, 200),
    ok = lyn_test:assert_see(Page, <<"data-tab=\"graph\"">>),
    ok = lyn_test:assert_see(Page, <<"LynGraph.mount">>),
    %% Text outside ASCII arrives as UTF-8, as written in the shared page
    ok = lyn_test:assert_see(Page, <<"\x{2190}"/utf8>>),
    %% The view is the same file in every port
    {ok, Js} = file:read_file("priv/ui/studio-graph.js"),
    ok = lyn_test:assert_see(Page, Js),
    Api = lyn_test:get(Client, <<"/_lyn/studio/api/graph">>),
    ok = lyn_test:assert_status(Api, 200),
    #{<<"components">> := [_ | _], <<"contexts">> := _, <<"problems">> := []} = maps:get(json, Api),
    %% Only on this computer, as the rest of Studio
    ok = lyn_test:assert_status(lyn_test:get(Client, <<"/_lyn/studio/api/graph">>, #{remote_ip => <<"203.0.113.5">>}), 403).

%% A project in a folder with letters that aren't ASCII: files are named as they are in the project, here and in Access
%% Control
folder_with_other_letters_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    Dir = lyn_test:tmp_dir("grafů ž"),
    Page = filename:join([Dir, "ui", "pages", "přehled.lyne"]),
    ok = filelib:ensure_dir(Page),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{}">>),
    ok = file:write_file(Page, <<"-module(g_prehled).\n-page(\"/p\").\nprehled() -> <main><p permission=\"reports.see\">x</p></main>.\n">>),
    try
        #{project := #{config := Cfg} = Project} = lyn_test:new(Dir),
        #{<<"components">> := Cs} = lyn_json:decode(lyn_json:encode(lyn_graph:build(Cfg))),
        ?assertEqual([<<"ui/pages/přehled.lyne"/utf8>>], [F || #{<<"file">> := F} <- Cs]),
        Permissions = lyn_rbac:discover(Project),
        ?assertEqual([<<"ui/pages/přehled.lyne"/utf8>>], [F || #{<<"key">> := <<"reports.see">>, <<"sources">> := Src} <- Permissions, #{<<"file">> := F} <- Src])
    after
        lyn_state:clear_req(),
        file:del_dir_r(Dir)
    end.
