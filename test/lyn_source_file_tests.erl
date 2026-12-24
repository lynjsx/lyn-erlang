-module(lyn_source_file_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% The two extensions of a source file, .lyne and .lerl: the same everywhere, side by side in one project, and the one of
%% "extension" in lyn.json for what the generators write.

with_app(Files, Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    try lyn_db:close() catch _:_ -> ok end,
    Dir = lyn_test:tmp_dir("extension"),
    write(Dir, Files),
    try Fun(Dir)
    after
        try lyn_db:close() catch _:_ -> ok end,
        lyn_state:clear_req(),
        file:del_dir_r(Dir)
    end.

write(Dir, Files) ->
    maps:foreach(fun(F, Text) ->
        Path = filename:join(Dir, F),
        ok = filelib:ensure_dir(Path),
        ok = file:write_file(Path, Text)
    end, Files).

names_test() ->
    [?assertEqual({P, Want}, {P, {lyn_source_file:is(P), lyn_source_file:name(P), lyn_source_file:path(P)}}) || {P, Want} <- [
        {<<"ui/pages/index.lyne">>, {true, <<"index">>, <<"ui/pages/index">>}}, {<<"ui/pages/index.lerl">>, {true, <<"index">>, <<"ui/pages/index">>}},
        {<<"[...slug].lerl">>, {true, <<"[...slug]">>, <<"[...slug]">>}}, {<<"a.lyne.lerl">>, {true, <<"a.lyne">>, <<"a.lyne">>}},
        {<<"é/é.lerl"/utf8>>, {true, <<"é"/utf8>>, <<"é/é"/utf8>>}},
        %% Not quite one
        {<<"card.lerl.txt">>, {false, <<"card.lerl.txt">>, <<"card.lerl.txt">>}}, {<<"x/.lerl">>, {false, <<".lerl">>, <<"x/.lerl">>}},
        {<<"card.lerl~">>, {false, <<"card.lerl~">>, <<"card.lerl~">>}}, {<<"card.LERL">>, {false, <<"card.LERL">>, <<"card.LERL">>}},
        {<<"cardlerl">>, {false, <<"cardlerl">>, <<"cardlerl">>}}, {<<"card.erl">>, {false, <<"card.erl">>, <<"card.erl">>}}]],
    ?assertEqual(<<"é"/utf8>>, lyn_source_file:name("x/é.lyne")).

both() -> #{
    "lyn.json" => <<"{}">>,
    "ui/pages/layout.lerl" => <<"-layout.\nlayout(#{<<\"children\">> := Children}) -> <main id=\"own\">{Children}</main>.\n">>,
    "ui/pages/index.lyne" => <<"-page(\"/\").\nindex() -> <New text=\"from lyne\" />.\n">>,
    "ui/pages/blog/[slug].lerl" => <<"post(#{<<\"slug\">> := Slug}) -> <Old text={Slug} />.\n">>,
    "ui/pages/not_found.lerl" => <<"-not_found.\nmissing() -> <h1>nothing here</h1>.\n">>,
    "ui/components/new.lerl" => <<"-component.\nnew(#{<<\"text\">> := T}) -> N = state(0), <b onClick={fun() -> N := N + 1 end}>New: {T} {N} <Old text=\"inner\" /></b>.\n">>,
    "ui/components/old.lyne" => <<"-component.\nold(#{<<\"text\">> := T}) -> <i>Old: {T}</i>.\n">>,
    "ui/routes.lerl" => <<"-module(ext_routes).\n-route({get, \"/said\"}).\nsaid(_) -> lyn_response:json(#{<<\"ok\">> => true}).\n">>,
    %% No sources
    "ui/components/broken.lerl.txt" => <<"(">>, "ui/components/.lerl" => <<"(">>, "ui/components/broken.lerl~" => <<"(">>
}.

body(C, Path) -> #{status := S, body := B} = lyn_test:get(C, Path), {S, B}.
has(Text, {S, B}) -> ?assertMatch({_, _, {_, _}}, {Text, B, binary:match(B, Text)}), S.

a_project_of_both_test() ->
    with_app(both(), fun(Dir) ->
        C = lyn_test:new(Dir),
        200 = has(<<"New: from lyne">>, body(C, <<"/">>)),
        200 = has(<<"Old: inner">>, body(C, <<"/">>)),
        200 = has(<<"<main id=\"own\"">>, body(C, <<"/">>)),
        200 = has(<<"Old: 7">>, body(C, <<"/blog/7">>)),
        404 = has(<<"nothing here">>, body(C, <<"/no/such">>)),
        200 = has(<<"true">>, body(C, <<"/said">>)),
        #{total := 7, errors := []} = lyn_project:check_all(Dir),
        %% A rename changes no address, no function's name, and leaves nothing of the old file
        Before = module_of(<<"/">>),
        ok = file:rename(filename:join(Dir, "ui/pages/index.lyne"), filename:join(Dir, "ui/pages/index.lerl")),
        200 = has(<<"New: from lyne">>, reloaded(C, <<"/">>)),
        ?assertEqual(Before, module_of(<<"/">>)),
        ?assertEqual([], [F || F <- maps:get(files, lyn_project:current()), filename:basename(F) =:= <<"index.lyne">>]),
        ?assertMatch([_], filelib:wildcard(filename:join([Dir, ".lyn-cache", "erl", "*index*"])))
    end).

module_of(Path) -> [M] = [M || #{pattern := P, module := M} <- lyn_router:all_pages(maps:get(router, lyn_project:current())), P =:= Path], M.

%% As the server does at each request
reloaded(#{project := Project} = C, Path) -> body(C#{project => lyn_project:for_request(Path, Project)}, Path).

%% What is wrong is said with the file's own name; hot reloading sees either kind, also one that comes or goes
errors_and_reloading_test() ->
    with_app(both(), fun(Dir) ->
        C = lyn_test:new(Dir),
        Page = filename:join(Dir, "ui/pages/blog/[slug].lerl"),
        ok = file:write_file(Page, <<"post(_) ->\n    <p>x</b>.\n">>),
        ok = file:change_time(Page, {{2030, 1, 1}, {0, 0, 0}}),
        {lyn_compile_error, #{file := File, line := 2}} = try reloaded(C, <<"/">>) catch throw:E -> E end,
        ?assertEqual(<<"[slug].lerl">>, filename:basename(File)),
        ok = file:delete(Page),
        200 = has(<<"New">>, reloaded(C, <<"/">>)),
        {404, _} = reloaded(C, <<"/blog/7">>),
        ok = file:write_file(filename:join(Dir, "ui/pages/later.lerl"), <<"later() -> <p>came later</p>.\n">>),
        200 = has(<<"came later">>, reloaded(C, <<"/later">>)),
        %% Over the stream that reloads pages
        {ok, _} = case whereis(lyn_hmr) of undefined -> lyn_hmr:start_link(); Pid -> {ok, Pid} end,
        lyn_hmr:watch_project(lyn_project:current()),
        ok = gen_server:call(lyn_hmr, {subscribe, self()}),
        ok = file:write_file(filename:join(Dir, "ui/pages/later.lerl"), <<"later() -> <p>changed</p>.\n">>),
        ok = file:change_time(filename:join(Dir, "ui/pages/later.lerl"), {{2031, 1, 1}, {0, 0, 0}}),
        try
            Files = receive {lyn_hmr_event, #{<<"type">> := <<"update">>, <<"files">> := Fs}} -> Fs after 10000 -> none end,
            ?assertEqual([<<"later.lerl">>], [filename:basename(F) || F <- Files])
        after gen_server:cast(lyn_hmr, {unsubscribe, self()})
        end
    end).

%% The same name with both extensions, and two layouts or 404 pages in one folder: an error that names both files
two_files_test() ->
    Card = <<"-component.\ncard(_) -> <i>x</i>.\n">>,
    Layout = fun(N) -> <<"-layout.\n", N/binary, "(#{<<\"children\">> := C}) -> <div>{C}</div>.\n">> end,
    [with_app(Files#{"lyn.json" => <<"{}">>, "ui/pages/index.lyne" => <<"-page(\"/\").\nindex() -> <p>x</p>.\n">>}, fun(Dir) ->
         {lyn_compile_error, #{message := M, file := F}} = try lyn_test:new(Dir) catch throw:E -> E end,
         [?assertMatch({Text, _, {_, _}}, {Text, M, binary:match(<<F/binary, " ", M/binary>>, Text)}) || Text <- [Said | Names]],
         ?assertMatch(#{errors := [_ | _]}, lyn_project:check_all(Dir))
     end) || {Files, Said, Names} <- [
        {#{"ui/components/card.lyne" => Card, "ui/components/card.lerl" => Card}, <<"This file is also there as">>, [<<"card.lyne">>, <<"card.lerl">>]},
        {#{"ui/components/card.lyne" => Card, "ui/components/deck.lerl" => <<Card/binary, "-component.\ndeck(_) -> <b>y</b>.\n">>, "ui/pages/p.lerl" => <<"p() -> <Card />.\n">>},
         <<"<Card> is in both">>, [<<"card.lyne">>, <<"deck.lerl">>]},
        {#{"ui/pages/layout.lyne" => Layout(<<"one">>), "ui/pages/layout.lerl" => Layout(<<"two">>)}, <<"a second layout">>, [<<"layout.lyne">>, <<"layout.lerl">>]},
        {#{"ui/pages/a/layout.lyne" => <<"one(#{<<\"children\">> := C}) -> <div>{C}</div>.\n">>, "ui/pages/a/frame.lerl" => Layout(<<"frame">>)}, <<"a second layout">>, [<<"a/layout.lyne">>, <<"a/frame.lerl">>]},
        {#{"ui/pages/not_found.lerl" => <<"one() -> <p>1</p>.\n">>, "ui/pages/gone.lyne" => <<"-not_found.\ntwo() -> <p>2</p>.\n">>}, <<"a second 404 page">>, [<<"not_found.lerl">>, <<"gone.lyne">>]}]],
    %% One in each folder is what they are for
    with_app(#{"lyn.json" => <<"{}">>, "ui/pages/layout.lyne" => Layout(<<"one">>), "ui/pages/a/layout.lerl" => Layout(<<"two">>)}, fun(Dir) ->
        ?assertMatch(#{errors := []}, lyn_project:check_all(Dir))
    end).

%% "extension" in lyn.json: a wrong value is named, and the default used
setting_test() ->
    [with_app(#{"lyn.json" => <<"{", Json/binary, "}">>}, fun(Dir) ->
         Cfg = lyn_config:load_file(Dir),
         ?assertEqual({Json, Want, Problems}, {Json, Cfg#lyn_config.extension, Cfg#lyn_config.problems})
     end) || {Json, Want, Problems} <- [{<<>>, <<"lyne">>, []}, {<<"\"extension\": \"lerl\"">>, <<"lerl">>, []}, {<<"\"extension\": \"lyne\"">>, <<"lyne">>, []}, {<<"\"extension\": null">>, <<"lyne">>, []}]
        ++ [{<<"\"extension\": ", V/binary>>, <<"lyne">>, [<<"lyn.json: \"extension\" is \"lyne\" or \"lerl\"">>]} || V <- [<<"\".lerl\"">>, <<"\"erl\"">>, <<"5">>, <<"[\"lerl\"]">>, <<"\"\"">>]]].

%% Studio: the kit, bundles, the CRUD generator and components from a repository write the project's extension, into the
%% file that is there when there is one
generators_test() ->
    with_app(#{"lyn.json" => <<"{\"extension\": \"lerl\", \"database\": \"app.sqlite\"}">>, "ui/pages/index.lyne" => <<"-page(\"/\").\nindex() -> <p>x</p>.\n">>,
               "ui/components/pagination.lyne" => <<"-component.\npagination(_) -> <nav>mine</nav>.\n">>}, fun(Dir) ->
        C = lyn_test:new(Dir),
        Post = fun(A, B) -> #{status := S, json := J} = lyn_test:post_json(C, <<"/_lyn/studio/api/", A/binary>>, B, #{headers => #{<<"x-lyn-studio">> => <<"1">>}}), {S, J} end,
        Get = fun(A) -> maps:get(json, lyn_test:get(C, <<"/_lyn/studio/api/", A/binary>>, #{headers => #{<<"x-lyn-studio">> => <<"1">>}})) end,
        ?assertMatch(#{<<"framework">> := #{<<"fileExt">> := <<".lerl">>}}, Get(<<"overview">>)),
        ?assertMatch({200, #{<<"path">> := <<"ui/components/virtual_list.lerl">>}}, Post(<<"ui/add">>, #{<<"name">> => <<"VirtualList">>})),
        {400, #{<<"error">> := There}} = Post(<<"ui/add">>, #{<<"name">> => <<"Pagination">>}),
        ?assertMatch({_, _}, binary:match(There, <<"ui/components/pagination.lyne">>)),
        ?assertMatch({200, #{<<"path">> := <<"ui/components/pagination.lyne">>}}, Post(<<"ui/add">>, #{<<"name">> => <<"Pagination">>, <<"force">> => true})),
        Items = #{<<"model">> => <<"items">>, <<"fields">> => <<"name:string">>},
        ?assertMatch({200, #{<<"path">> := <<"ui/pages/items.lerl">>}}, Post(<<"ui/crud">>, Items)),
        ok = file:rename(filename:join(Dir, "ui/pages/items.lerl"), filename:join(Dir, "ui/pages/items.lyne")),
        ?assertMatch({400, _}, Post(<<"ui/crud">>, Items)),
        ?assertMatch({200, #{<<"path">> := <<"ui/pages/items.lyne">>}}, Post(<<"ui/crud">>, Items#{<<"force">> => true})),
        %% Export takes either, and what comes from it is named by the project it goes to
        _ = lyn_project:load(Dir),
        C2 = C#{project => lyn_project:current()},
        #{status := 200, json := #{<<"bundle">> := Bundle}} =
            lyn_test:post_json(C2, <<"/_lyn/studio/api/ui/export">>, #{<<"file">> => <<"ui/components/virtual_list.lerl">>}, #{headers => #{<<"x-lyn-studio">> => <<"1">>}}),
        ?assertMatch(#{<<"name">> := <<"virtual_list">>}, Bundle),
        ?assertMatch({200, #{<<"path">> := <<"ui/components/copied.lerl">>}}, Post(<<"ui/install">>, #{<<"bundle">> => lyn_json:encode(Bundle#{<<"name">> => <<"copied">>, <<"source">> => <<"-component.\ncopied(_) -> <i>x</i>.\n">>})})),
        Commit = binary:copy(<<"a">>, 40),
        lyn_ui_kit:set_fetcher(fun(Url) ->
            case binary:match(Url, <<"/chip.lyne">>) of nomatch -> {404, <<>>}; _ -> {200, <<"-component.\nchip(_) -> <i>chip</i>.\n">>} end
        end),
        try ?assertMatch({200, #{<<"path">> := <<"ui/components/chip.lerl">>}}, Post(<<"ui/remote/install">>, #{<<"file">> => <<"chip.lyne">>, <<"repo">> => <<"some/repo">>, <<"commit">> => Commit}))
        after lyn_ui_kit:set_fetcher(undefined) end
    end).
