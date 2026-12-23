-module(lyn_ui_kit_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").
-include("lyn.hrl").

%% The UI kit and the Online Explorer against a fake GitHub: registry.json in every shape, repositories without
%% one (the folder layout and loose files), the cache, previews of every kind, installs checked against the lock
%% file, and GitHub failing in every way it can.

-define(SHA_S, "0123456789abcdef0123456789abcdef01234567").
-define(SHA, <<?SHA_S>>).
-define(COMPONENT, <<"-component.\nbadge(#{<<\"label\">> := L}) ->\n    <span class=\"badge\">{L}</span>.\n">>).

with_app(Fun) ->
    Dir = lyn_test:tmp_dir("ui kit"),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"name\": \"Kit\"}">>),
    Cfg = lyn_config:load(Dir),
    try Fun(Cfg, Dir)
    after
        lyn_ui_kit:set_fetcher(undefined),
        [persistent_term:erase(K) || {K, _} <- persistent_term:get(), is_tuple(K), element(1, K) =:= lyn_ui_kit, element(2, K) =:= commit],
        file:del_dir_r(Dir)
    end.

%% A GitHub with these files at ?SHA (and `main` pointing at it); counts what it was asked
github(Files) -> github(Files, #{}).
github(Files, Tree) ->
    Count = counters:new(1, []),
    lyn_ui_kit:set_fetcher(fun(Url) ->
        counters:add(Count, 1, 1),
        U = iolist_to_binary(Url),
        case {binary:match(U, <<"/commits/">>), binary:match(U, <<"/git/trees/">>)} of
            {{_, _}, _} -> {200, lyn_json:encode(#{<<"sha">> => ?SHA})};
            {_, {_, _}} ->
                case Tree of
                    {Status, Body} -> {Status, Body};
                    _ -> {200, lyn_json:encode(#{<<"tree">> => [#{<<"type">> => <<"blob">>, <<"path">> => P} || P <- maps:keys(Files)]
                                                                ++ [#{<<"type">> => <<"tree">>, <<"path">> => <<"components">>}]})}
                end;
            _ ->
                Prefix = <<"https://raw.githubusercontent.com/someone/kit/", ?SHA/binary, "/">>,
                Path = uri_string:percent_decode(binary:part(U, byte_size(Prefix), byte_size(U) - byte_size(Prefix))),
                case maps:find(Path, Files) of {ok, B} -> {200, B}; error -> {404, <<"Not Found">>} end
        end
    end),
    Count.

asked(Count) -> counters:get(Count, 1).

err(Fun) ->
    try Fun(), no_error
    catch error:{ui_kit, Msg} -> Msg
    end.

%% ---------------------------------------------------------------------------------------------
%% The kit's own components, bundles, names

add_and_names_test() ->
    with_app(fun(Cfg, Dir) ->
        Path = lyn_ui_kit:add(<<"datatable">>, Cfg, false),
        ?assertEqual(filename:join([Dir, "ui", "components", "data_table.lyne"]), Path),
        ?assert(lyn_ui_kit:installed(Cfg, <<"DataTable">>)),
        ?assertMatch(<<"Component already exists: ui/components/data_table.lyne", _/binary>>,
                     err(fun() -> lyn_ui_kit:add(<<"data_table">>, Cfg, false) end)),
        ?assertEqual(Path, lyn_ui_kit:add(<<"data_table">>, Cfg, true)),
        ?assertEqual(<<"Unknown UI component 'Grid'. Available: DataTable, Pagination, VirtualList, CrudPanel">>,
                     err(fun() -> lyn_ui_kit:add(<<"Grid">>, Cfg, false) end)),
        ?assertEqual(<<"lyne_ui_components_*">>, lyn_ui_kit:components_module(Cfg)),
        %% Names: CamelCase, kebab-case, and names that can't be files
        Bundle = fun(Name) -> lyn_json:encode(#{<<"schema">> => <<"lyn-ui/v1">>, <<"name">> => Name, <<"source">> => ?COMPONENT}) end,
        ?assertMatch("status_badge.lyne", filename:basename(lyn_ui_kit:install(Bundle(<<"StatusBadge">>), Cfg, false))),
        ?assertMatch("my_badge.lyne", filename:basename(lyn_ui_kit:install(Bundle(<<"my-badge">>), Cfg, false))),
        [?assertEqual({N, <<"Invalid component name: '", N/binary, "'">>}, {N, err(fun() -> lyn_ui_kit:install(Bundle(N), Cfg, false) end)})
         || N <- [<<"../up">>, <<"a/b">>, <<"a\\b">>, <<"123">>, <<"__">>, <<"🎉"/utf8>>, <<>>]],
        %% A components folder that can't be made (its parent is read-only)
        ok = filelib:ensure_path(filename:join(Dir, "locked")),
        ok = file:change_mode(filename:join(Dir, "locked"), 8#555),
        try
            Locked = Cfg#lyn_config{components = <<"locked/components">>},
            ?assertMatch(<<"Could not write locked/components/pagination.lyne: ", _/binary>>,
                         err(fun() -> lyn_ui_kit:add(<<"Pagination">>, Locked, false) end))
        after file:change_mode(filename:join(Dir, "locked"), 8#755) end
    end).

bundles_test() ->
    with_app(fun(Cfg, Dir) ->
        Bad = fun(Json) -> err(fun() -> lyn_ui_kit:install(iolist_to_binary(Json), Cfg, false) end) end,
        ?assertEqual(<<"Invalid .lyn-ui.json bundle: not a JSON object">>, Bad(<<"[1]">>)),
        ?assertEqual(<<"Invalid .lyn-ui.json bundle: not a JSON object">>, Bad(<<"{">>)),
        ?assertEqual(<<"Unsupported UI bundle schema (expected lyn-ui/v1)">>, Bad(<<"{\"schema\": \"lyn-ui/v2\"}">>)),
        ?assertEqual(<<"UI bundle is missing component source">>, Bad(<<"{\"schema\": \"lyn-ui/v1\", \"name\": \"x\"}">>)),
        ?assertEqual(<<"The UI bundle's \"source\" must be text">>, Bad(<<"{\"schema\": \"lyn-ui/v1\", \"name\": \"x\", \"source\": 5}">>)),
        ?assertEqual(<<"The UI bundle's \"name\" must be text">>, Bad(<<"{\"schema\": \"lyn-ui/v1\", \"name\": [\"x\"], \"source\": \"y\"}">>)),
        ?assertEqual(<<"Invalid component name: ''">>, Bad(<<"{\"schema\": \"lyn-ui/v1\", \"source\": \"y\"}">>)),
        ?assertEqual(<<"Invalid .lyn-ui.json bundle: not a JSON object">>, Bad([<<"{\"schema\": \"lyn-ui/v1\", \"x\": ">>, binary:copy(<<"[">>, 100000)])),
        %% At most 200,000 bytes: compiling takes a few hundred times the memory
        Sized = fun(N) -> <<?COMPONENT/binary, "%", (binary:copy(<<"x">>, N - byte_size(?COMPONENT) - 2))/binary, "\n">> end,
        Bundled = fun(N) -> lyn_json:encode(#{<<"schema">> => <<"lyn-ui/v1">>, <<"name">> => <<"big">>, <<"source">> => Sized(N)}) end,
        ?assertEqual(<<"big is larger than 200,000 bytes, the most a component to install may have">>, Bad(Bundled(200001))),
        ?assertEqual(200000, filelib:file_size(lyn_ui_kit:install(Bundled(200000), Cfg, false))),
        ?assertMatch(<<"The component doesn't compile: ", _/binary>>,
                     Bad(<<"{\"schema\": \"lyn-ui/v1\", \"name\": \"x\", \"source\": \"-component.\\nx() -> <div>.\"}">>)),
        %% Its -module line goes: the module comes from where it lies
        Path = lyn_ui_kit:install(lyn_json:encode(#{<<"schema">> => <<"lyn-ui/v1">>, <<"name">> => <<"Badge">>,
                                                    <<"source">> => <<"-module(theirs).\r\n", ?COMPONENT/binary>>}), Cfg, false),
        {ok, Written} = file:read_file(Path),
        ?assertEqual(?COMPONENT, Written),
        %% Exported again
        B = lyn_ui_kit:export(Path, #{version => <<"2.0.0">>, tags => [<<"ui">>]}),
        ?assertMatch(#{<<"schema">> := <<"lyn-ui/v1">>, <<"name">> := <<"badge">>, <<"version">> := <<"2.0.0">>, <<"components">> := [<<"badge">>],
                       <<"license">> := <<"MIT">>, <<"tags">> := [<<"ui">>], <<"source">> := ?COMPONENT}, B),
        NoComponents = filename:join(Dir, "plain.lyne"),
        ok = file:write_file(NoComponents, <<"helper() -> 1.\n">>),
        ?assertEqual(<<"No Lyn components found in plain.lyne">>, err(fun() -> lyn_ui_kit:export(NoComponents, #{}) end)),
        %% A link where the component would go: not written through
        Outside = filename:join(Dir, "outside.lyne"),
        ok = file:write_file(Outside, <<"keep">>),
        Link = filename:join([Dir, "ui", "components", "linked.lyne"]),
        ok = file:make_symlink(Outside, Link),
        ?assertMatch(<<_/binary>>, err(fun() -> lyn_ui_kit:install(lyn_json:encode(#{<<"schema">> => <<"lyn-ui/v1">>, <<"name">> => <<"linked">>,
                                                                                    <<"source">> => ?COMPONENT}), Cfg, true) end)),
        ?assertEqual({ok, <<"keep">>}, file:read_file(Outside))
    end).

%% ---------------------------------------------------------------------------------------------
%% Listing a repository

registry_test() ->
    with_app(fun(Cfg, Dir) ->
        Registry = #{<<"components">> => [
            #{<<"name">> => <<"Badge">>, <<"file">> => <<"/badge.lyne">>, <<"version">> => 2, <<"category">> => <<"Display">>,
              <<"tags">> => [<<"UI">>, <<" ">>, <<>>, true, #{<<"a">> => 1}, 7], <<"demo">> => <<"badge.demo.lyne">>, <<"docs">> => <<"README.md">>, <<"faq">> => <<"../x.md">>,
              <<"image">> => <<"shots/badge.PNG">>, <<"website">> => <<"https://example.com">>,
              <<"contributor">> => #{<<"name">> => <<"Ann">>, <<"date">> => <<"2026-01-01">>}},
            #{<<"file">> => <<"bundles/card.lyn-ui.json">>, <<"image">> => <<"card.exe">>, <<"website">> => <<"javascript:alert(1)">>,
              <<"contributor">> => <<"not a map">>, <<"tags">> => <<"not a list">>, <<"author">> => 7},
            #{<<"file">> => <<"notes.txt">>},
            #{<<"file">> => 5},
            <<"not a map">>,
            #{<<"file">> => <<"odd.lyne">>, <<"website">> => 5, <<"name">> => 3.5, <<"category">> => true, <<"description">> => [<<"a">>],
              <<"contributor">> => #{<<"date">> => []}, <<"date">> => <<"2026-02-02">>}
        ]},
        Count = github(#{<<"registry.json">> => lyn_json:encode(Registry)}),
        Cache = filename:join(Dir, "cache"),
        L = lyn_ui_kit:remote_list(<<"someone/kit">>, <<"main">>, Cache, false),
        ?assertMatch(#{<<"repo">> := <<"someone/kit">>, <<"branch">> := <<"main">>, <<"commit">> := ?SHA, <<"source">> := <<"registry.json">>,
                       <<"empty">> := false, <<"cached">> := false}, L),
        [Badge, Card, Odd] = maps:get(<<"items">>, L),
        ?assertMatch(#{<<"name">> := <<"Badge">>, <<"version">> := <<"2">>, <<"category">> := <<"Display">>, <<"file">> := <<"badge.lyne">>,
                       <<"author">> := <<"Ann">>, <<"contributedAt">> := <<"2026-01-01">>, <<"website">> := <<"https://example.com">>,
                       <<"demo">> := <<"badge.demo.lyne">>, <<"docs">> := <<"README.md">>, <<"faq">> := null, <<"image">> := <<"shots/badge.PNG">>,
                       <<"imageUrl">> := <<"https://raw.githubusercontent.com/someone/kit/", ?SHA_S, "/shots/badge.PNG">>,
                       <<"tags">> := [<<"UI">>, <<" ">>, <<"7">>], <<"kind">> := <<"lyn">>}, Badge),
        ?assertMatch(#{<<"name">> := <<"card">>, <<"kind">> := <<"bundle">>, <<"image">> := null, <<"imageUrl">> := null, <<"website">> := null,
                       <<"author">> := <<"7">>, <<"tags">> := [], <<"category">> := <<"General">>}, Card),
        ?assertMatch(#{<<"name">> := <<"3.5">>, <<"website">> := null, <<"category">> := <<"General">>, <<"description">> := <<>>,
                       <<"contributedAt">> := <<"2026-02-02">>, <<"version">> := <<"1.0.0">>}, Odd),
        ?assertEqual([<<"Display">>, <<"General">>], maps:get(<<"categories">>, L)),
        ?assertEqual([<<"7">>, <<"ui">>], maps:get(<<"tags">>, L)),
        %% Asked again within five minutes: from the cache, without GitHub
        Before = asked(Count),
        ?assertMatch(#{<<"cached">> := true, <<"items">> := [_, _, _]}, lyn_ui_kit:remote_list(<<"someone/kit">>, <<"main">>, Cache, false)),
        ?assertEqual(Before, asked(Count)),
        %% A cache file that was spoiled is ignored; refresh skips the cache
        [CacheFile] = filelib:wildcard(filename:join(Cache, "remote-ui-*.json")),
        ok = file:write_file(CacheFile, <<"junk">>),
        ?assertMatch(#{<<"cached">> := false}, lyn_ui_kit:remote_list(<<"someone/kit">>, <<"main">>, Cache, false)),
        ?assertMatch(#{<<"cached">> := false}, lyn_ui_kit:remote_list(<<"someone/kit">>, <<"main">>, Cache, true)),
        %% A cache folder that can't be read: listed from GitHub
        ok = file:change_mode(CacheFile, 8#000),
        try ?assertMatch(#{<<"cached">> := false}, lyn_ui_kit:remote_list(<<"someone/kit">>, <<"main">>, Cache, false))
        after file:change_mode(CacheFile, 8#644) end,
        %% A registry that is a plain list, or neither
        github(#{<<"registry.json">> => <<"[{\"file\": \"a.lyne\"}]">>}),
        ?assertMatch(#{<<"items">> := [#{<<"file">> := <<"a.lyne">>}]}, lyn_ui_kit:remote_list(<<"someone/kit">>, <<"main">>, Cache, true)),
        github(#{<<"registry.json">> => <<"{\"components\": 5}">>}),
        ?assertMatch(#{<<"items">> := [], <<"empty">> := true}, lyn_ui_kit:remote_list(<<"someone/kit">>, <<"main">>, Cache, true)),
        %% null, true and lists are as if the key weren't there; numbers are text
        github(#{<<"registry.json">> => <<"[{\"file\": \"nulls.lyne\", \"name\": null, \"version\": true, \"category\": null,"
                                           " \"author\": null, \"description\": null, \"date\": null, \"website\": null,"
                                           " \"contributor\": {\"name\": null, \"date\": 20260101}}]">>}),
        ?assertMatch(#{<<"items">> := [#{<<"name">> := <<"nulls">>, <<"version">> := <<"1.0.0">>, <<"category">> := <<"General">>,
                                         <<"author">> := <<"someone">>, <<"description">> := <<>>, <<"contributedAt">> := <<"20260101">>,
                                         <<"website">> := null}]},
                     lyn_ui_kit:remote_list(<<"someone/kit">>, <<"main">>, Cache, true)),
        %% A registry.json that is JSON but not a registry, or not JSON: the repository's files are listed instead
        [?assertMatch({Junk, #{<<"source">> := <<"github-tree">>, <<"items">> := [#{<<"file">> := <<"loose.lyne">>}]}},
                      {Junk, begin
                                 github(#{<<"registry.json">> => Junk, <<"loose.lyne">> => ?COMPONENT}),
                                 lyn_ui_kit:remote_list(<<"someone/kit">>, <<"main">>, Cache, true)
                             end})
         || Junk <- [<<"42">>, <<"\"text\"">>, <<"null">>, <<"<html>">>]],
        _ = Cfg
    end).

tree_test() ->
    with_app(fun(_Cfg, Dir) ->
        %% A folder that starts with a capital letter, or not with a letter, is its category as it is
        github(#{<<"Widgets/knob.lyne">> => <<"x">>, <<"3d/cube.lyne">> => <<"x">>}),
        ?assertEqual([{<<"3d">>, <<"cube">>}, {<<"Widgets">>, <<"knob">>}],
                     lists:sort([{Cat, N} || #{<<"category">> := Cat, <<"name">> := N}
                                                 <- maps:get(<<"items">>, lyn_ui_kit:remote_list(<<"someone/kit">>, <<"main">>, filename:join(Dir, "c0"), true))])),
        Files = maps:from_list([{P, <<"x">>} || P <- [
            <<"components/data-display/Badge/component/badge.lyne">>,
            <<"components/data-display/Badge/component/second.lyne">>,
            <<"components/data-display/Badge/demo/demo.lyne">>,
            <<"components/data-display/Badge/docs/README.md">>,
            <<"components/data-display/Badge/faq/FAQ.md">>,
            <<"components/data-display/Badge/preview/shot.png">>,
            <<"components/data-display/Badge/preview/notes.txt">>,
            <<"Chip/component/chip.lyn-ui.json">>,
            <<"components/Empty/demo/only-a-demo.lyne">>,
            <<"loose.lyne">>,
            <<"forms/input.lyne">>,
            <<"bundles/card.lyn-ui.json">>,
            <<"README.md">>,
            <<"src/main.erl">>
        ]]),
        github(Files),
        L = lyn_ui_kit:remote_list(<<"someone/kit">>, <<"main">>, filename:join(Dir, "c"), true),
        ?assertMatch(#{<<"source">> := <<"github-tree">>, <<"commit">> := ?SHA}, L),
        Items = maps:get(<<"items">>, L),
        ?assertEqual([<<"Chip">>, <<"Badge">>, <<"card">>, <<"input">>, <<"loose">>], [N || #{<<"name">> := N} <- Items]),
        [Chip, Badge, Card, Input, Loose] = Items,
        ?assertMatch(#{<<"category">> := <<"Components">>, <<"kind">> := <<"bundle">>, <<"tags">> := [<<"bundle">>, <<"components">>]}, Chip),
        ?assertMatch(#{<<"category">> := <<"Data display">>, <<"file">> := <<"components/data-display/Badge/component/badge.lyne">>,
                       <<"demo">> := <<"components/data-display/Badge/demo/demo.lyne">>, <<"docs">> := <<"components/data-display/Badge/docs/README.md">>,
                       <<"faq">> := <<"components/data-display/Badge/faq/FAQ.md">>, <<"image">> := <<"components/data-display/Badge/preview/shot.png">>,
                       <<"author">> := <<"someone">>, <<"website">> := <<"https://github.com/someone">>,
                       <<"tags">> := [<<"data display">>, <<"demo">>, <<"docs">>, <<"faq">>, <<"lyn">>]}, Badge),
        ?assertMatch(#{<<"category">> := <<"Bundles">>, <<"kind">> := <<"bundle">>, <<"tags">> := [<<"bundles">>, <<"bundle">>]}, Card),
        ?assertMatch(#{<<"category">> := <<"Forms">>, <<"kind">> := <<"lyn">>}, Input),
        ?assertMatch(#{<<"category">> := <<"General">>, <<"file">> := <<"loose.lyne">>}, Loose),
        %% Every item has every field, whatever it was found by
        Fields = lists:sort([<<"name">>, <<"version">>, <<"description">>, <<"category">>, <<"author">>, <<"website">>, <<"contributedAt">>, <<"tags">>,
                             <<"file">>, <<"demo">>, <<"docs">>, <<"faq">>, <<"image">>, <<"imageUrl">>, <<"kind">>]),
        [?assertEqual({N, Fields}, {N, lists:sort(maps:keys(I))}) || #{<<"name">> := N} = I <- Items],
        ?assertMatch(#{<<"website">> := <<"https://github.com/someone">>, <<"contributedAt">> := <<>>, <<"image">> := null, <<"imageUrl">> := null}, Loose),
        %% No tree (an empty repository), an answer that isn't a tree, an error
        github(#{}, {409, <<"Git Repository is empty.">>}),
        ?assertMatch(#{<<"items">> := [], <<"empty">> := true, <<"source">> := <<"github">>},
                     lyn_ui_kit:remote_list(<<"someone/kit">>, <<"main">>, filename:join(Dir, "c"), true)),
        github(#{}, {200, <<"{\"tree\": \"no\"}">>}),
        ?assertMatch(#{<<"items">> := []}, lyn_ui_kit:remote_list(<<"someone/kit">>, <<"main">>, filename:join(Dir, "c"), true)),
        github(#{}, {500, <<"oops">>}),
        ?assertEqual(<<"Could not query GitHub repository someone/kit (HTTP 500)">>,
                     err(fun() -> lyn_ui_kit:remote_list(<<"someone/kit">>, <<"main">>, filename:join(Dir, "c"), true) end))
    end).

%% ---------------------------------------------------------------------------------------------
%% Branches, commits, names

commits_test() ->
    with_app(fun(_Cfg, Dir) ->
        List = fun(Branch) -> lyn_ui_kit:remote_list(<<"someone/kit">>, Branch, filename:join(Dir, "c"), true) end,
        Answer = fun(Status, Body) -> lyn_ui_kit:set_fetcher(fun(_) -> {Status, Body} end) end,
        %% A branch that isn't there
        Answer(404, <<"{}">>),
        ?assertMatch(#{<<"items">> := [], <<"commit">> := null}, List(<<"gone">>)),
        Answer(422, <<"{}">>),
        ?assertMatch(#{<<"commit">> := null}, List(<<"feature/x">>)),
        Answer(301, <<>>),
        ?assertEqual(<<"someone/kit has moved on GitHub: use its current owner/name">>, err(fun() -> List(<<"moved">>) end)),
        Answer(200, <<"{\"sha\": \"not-a-sha\"}">>),
        ?assertEqual(<<"Could not resolve someone/kit@odd to a commit">>, err(fun() -> List(<<"odd">>) end)),
        Answer(200, <<"[]">>),
        ?assertEqual(<<"Could not resolve someone/kit@odd to a commit">>, err(fun() -> List(<<"odd">>) end)),
        Answer(502, <<"Bad gateway">>),
        ?assertEqual(<<"Could not resolve someone/kit@main to a commit (HTTP 502)">>, err(fun() -> List(<<"main">>) end)),
        %% A fetcher that answers nonsense
        lyn_ui_kit:set_fetcher(fun(_) -> ok end),
        ?assertEqual(<<"Could not reach GitHub: ok">>, err(fun() -> List(<<"main">>) end)),
        %% Where a branch points is remembered for a minute
        Count = github(#{<<"registry.json">> => <<"[]">>}),
        _ = List(<<"main">>),
        N = asked(Count),
        _ = List(<<"main">>),
        ?assertEqual(N + 1, asked(Count)),
        %% A commit is used as it is (lower case), without asking where it points
        Upper = string:uppercase(?SHA),
        Count2 = github(#{<<"registry.json">> => <<"[]">>}),
        ?assertMatch(#{<<"commit">> := ?SHA}, List(Upper)),
        ?assertEqual(1, asked(Count2)),
        %% Names a repository or branch can't have
        [?assertMatch({R, <<"Invalid repository", _/binary>>}, {R, err(fun() -> lyn_ui_kit:remote_list(R, <<"main">>, Dir, true) end)})
         || R <- [<<"lyn-framework/components">>, <<"a/b..c">>, <<"-a/b">>, <<"a">>, 5, <<"a/b c">>]],
        [?assertMatch({B, <<"Invalid branch", _/binary>>}, {B, err(fun() -> lyn_ui_kit:remote_list(<<"a/b">>, B, Dir, true) end)})
         || B <- [<<"/main">>, <<"-x">>, <<".x">>, <<"a..b">>, <<>>, <<"a b">>, <<"a\nb">>]],
        ?assertEqual(<<"some/branch">>, maps:get(<<"branch">>, (fun() -> github(#{<<"registry.json">> => <<"[]">>}), List(<<" some/branch ">>) end)()))
    end).

%% ---------------------------------------------------------------------------------------------
%% Previews and installs

preview_test() ->
    with_app(fun(_Cfg, _Dir) ->
        Bundle = lyn_json:encode(#{<<"schema">> => <<"lyn-ui/v1">>, <<"name">> => <<"card">>, <<"source">> => ?COMPONENT}),
        github(#{<<"a b/badge.lyne">> => ?COMPONENT, <<"card.lyn-ui.json">> => Bundle, <<"plain.lyn-ui.json">> => <<"{\"name\": \"p\"}">>,
                 <<"junk.lyn-ui.json">> => <<"not json">>, <<"README.md">> => <<"# Read me">>}),
        P = fun(F) -> lyn_ui_kit:remote_preview(F, <<"someone/kit">>, <<"main">>) end,
        ?assertMatch(#{<<"kind">> := <<"lyn">>, <<"source">> := ?COMPONENT, <<"bundle">> := null, <<"commit">> := ?SHA, <<"file">> := <<"a b/badge.lyne">>,
                       <<"url">> := <<"https://raw.githubusercontent.com/someone/kit/", ?SHA_S, "/a%20b/badge.lyne">>}, P(<<"/a b/badge.lyne">>)),
        ?assertEqual(binary:encode_hex(crypto:hash(sha256, ?COMPONENT), lowercase), maps:get(<<"sha256">>, P(<<"a b/badge.lyne">>))),
        ?assertMatch(#{<<"kind">> := <<"bundle">>, <<"source">> := ?COMPONENT, <<"bundle">> := #{<<"name">> := <<"card">>}}, P(<<"card.lyn-ui.json">>)),
        ?assertMatch(#{<<"kind">> := <<"bundle">>, <<"source">> := <<"{\"name\": \"p\"}">>, <<"bundle">> := #{<<"name">> := <<"p">>}}, P(<<"plain.lyn-ui.json">>)),
        ?assertMatch(#{<<"kind">> := <<"bundle">>, <<"source">> := <<"not json">>, <<"bundle">> := null}, P(<<"junk.lyn-ui.json">>)),
        ?assertMatch(#{<<"kind">> := <<"markdown">>, <<"source">> := <<"# Read me">>}, P(<<"README.md">>)),
        ?assertEqual(<<"Could not fetch missing.lyne from someone/kit (HTTP 404)">>, err(fun() -> P(<<"missing.lyne">>) end)),
        [?assertEqual({F, <<"Invalid remote component file path: '", (string:trim(F, leading, "/"))/binary, "'">>}, {F, err(fun() -> P(F) end)})
         || F <- [<<"../x.lyne">>, <<"a.exe">>, <<>>, <<"a?b.lyne">>, <<"a#b.lyne">>, <<"a\\b.lyne">>, <<"a", 0, "b.lyne">>]],
        lyn_ui_kit:set_fetcher(fun(_) -> {404, <<>>} end),
        ?assertEqual(<<"someone/kit has no branch or commit 'gone'">>, err(fun() -> lyn_ui_kit:remote_preview(<<"a.lyne">>, <<"someone/kit">>, <<"gone">>) end))
    end).

install_test() ->
    with_app(fun(Cfg, Dir) ->
        Bundle = lyn_json:encode(#{<<"schema">> => <<"lyn-ui/v1">>, <<"name">> => <<"Card">>, <<"source">> => ?COMPONENT}),
        github(#{<<"badge.lyne">> => ?COMPONENT, <<"card.lyn-ui.json">> => Bundle, <<"README.md">> => <<"# x">>}),
        I = fun(F, Commit, Over) -> lyn_ui_kit:remote_install(F, <<"someone/kit">>, <<"main">>, Commit, {Cfg, Over}) end,
        %% A bundle installs its source; the lock file records both checksums
        Card = I(<<"card.lyn-ui.json">>, undefined, false),
        ?assertMatch(#{<<"repo">> := <<"someone/kit">>, <<"branch">> := <<"main">>, <<"commit">> := ?SHA, <<"file">> := <<"card.lyn-ui.json">>}, Card),
        ?assertEqual(filename:join([Dir, "ui", "components", "card.lyne"]), maps:get(<<"path">>, Card)),
        {ok, LockText} = file:read_file(filename:join(Dir, "lyn-ui.lock.json")),
        #{<<"components">> := #{<<"ui/components/card.lyne">> := #{<<"sourceSha256">> := _, <<"sha256">> := _, <<"installedAt">> := _}}} = lyn_json:decode(LockText),
        %% At a commit given, and again over it
        ?assertMatch(#{<<"commit">> := ?SHA}, I(<<"badge.lyne">>, ?SHA, false)),
        ?assertMatch(#{<<"commit">> := ?SHA}, I(<<"badge.lyne">>, ?SHA, true)),
        ?assertMatch(<<"Component already exists", _/binary>>, err(fun() -> I(<<"badge.lyne">>, ?SHA, false) end)),
        %% Not a component
        ?assertEqual(<<"Only .lyne, .lerl or .lyn-ui.json component files can be installed: 'README.md'">>, err(fun() -> I(<<"README.md">>, undefined, true) end)),
        %% The same file at the same commit, with other bytes than the lock remembers: nothing installed
        Lock = lyn_json:decode(element(2, file:read_file(filename:join(Dir, "lyn-ui.lock.json")))),
        #{<<"components">> := #{<<"ui/components/badge.lyne">> := Entry} = Cs} = Lock,
        ok = file:write_file(filename:join(Dir, "lyn-ui.lock.json"),
                             lyn_json:encode(Lock#{<<"components">> => Cs#{<<"ui/components/badge.lyne">> => Entry#{<<"sourceSha256">> => <<"0000">>}}})),
        ok = file:delete(filename:join([Dir, "ui", "components", "badge.lyne"])),
        ?assertMatch(<<"badge.lyne from someone/kit@", _/binary>>, err(fun() -> I(<<"badge.lyne">>, ?SHA, true) end)),
        ?assertNot(filelib:is_file(filename:join([Dir, "ui", "components", "badge.lyne"]))),
        %% A lock file that can't be read is the record of what was installed: never overwritten, and nothing installed
        LockFile = filename:join(Dir, "lyn-ui.lock.json"),
        [begin
             ok = file:write_file(LockFile, Junk),
             ?assertEqual({Junk, <<"lyn-ui.lock.json is not a Lyn UI lock file">>}, {Junk, err(fun() -> I(<<"badge.lyne">>, ?SHA, true) end)}),
             ?assertEqual({ok, Junk}, file:read_file(LockFile)),
             ?assertNot(filelib:is_file(filename:join([Dir, "ui", "components", "badge.lyne"])))
         end || Junk <- [<<"<<junk>>">>, <<"[]">>, <<"{}">>, <<"{\"components\": []}">>, <<"{\"components\": {}">>]],
        ok = file:delete(LockFile),
        ok = file:make_dir(LockFile),
        ?assertMatch(<<"Cannot read lyn-ui.lock.json: ", _/binary>>, err(fun() -> I(<<"badge.lyne">>, ?SHA, true) end)),
        ok = file:del_dir(LockFile),
        %% It can't be written: said, and what it held before is still there
        ok = file:write_file(LockFile, <<"{\"components\": {}}">>),
        Tmp = LockFile ++ "." ++ os:getpid() ++ ".tmp",
        ok = file:make_dir(Tmp),
        ?assertMatch(<<"Installed ui/components/badge.lyne, but could not write lyn-ui.lock.json: ", _/binary>>, err(fun() -> I(<<"badge.lyne">>, ?SHA, true) end)),
        ?assertEqual({ok, <<"{\"components\": {}}">>}, file:read_file(LockFile)),
        ok = file:del_dir(Tmp),
        %% An empty one is a new one
        ok = file:write_file(LockFile, <<"\n">>),
        ?assertMatch(#{<<"commit">> := ?SHA}, I(<<"badge.lyne">>, ?SHA, true)),
        ?assertMatch(#{<<"components">> := #{<<"ui/components/badge.lyne">> := _}},
                     lyn_json:decode(element(2, file:read_file(filename:join(Dir, "lyn-ui.lock.json")))))
    end).

%% Without a fake: GitHub's names lead nowhere, or to this computer. Nothing is connected to, and the answer says why.
unreachable_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    Lookup = proplists:get_value(lookup, inet:get_rc(), [native]),
    with_app(fun(_, Dir) ->
        try
            ok = inet_db:set_lookup([file]),
            inet_db:add_host({127, 0, 0, 1}, ["api.github.com"]),
            ?assertMatch(<<"Could not reach GitHub: {ssrf_blocked,private_address}">>, err(fun() -> lyn_ui_kit:remote_list("someone/kit", "main", filename:join(Dir, "c"), true) end)),
            inet_db:del_host({127, 0, 0, 1}),
            ?assertMatch(<<"Could not reach GitHub: {ssrf_blocked,unresolvable_host}">>, err(fun() -> lyn_ui_kit:remote_preview(<<"badge.lyne">>, <<"someone/kit">>, ?SHA) end))
        after inet_db:set_lookup(Lookup) end
    end).

%% Two installs at the same moment: both are in the lock file
installs_at_once_test() ->
    with_app(fun(Cfg, Dir) ->
        Names = [<<"part", (integer_to_binary(N))/binary>> || N <- lists:seq(1, 12)],
        github(maps:from_list([{<<N/binary, ".lyne">>, <<"-component.\n", N/binary, "() -> <i>x</i>.\n">>} || N <- Names])),
        Self = self(),
        [spawn(fun() ->
             Self ! {done, try lyn_ui_kit:remote_install(<<N/binary, ".lyne">>, <<"someone/kit">>, <<"main">>, ?SHA, {Cfg, false}), ok catch C:R -> {C, R} end}
         end) || N <- Names],
        ?assertEqual([ok || _ <- Names], [receive {done, R} -> R after 30000 -> timeout end || _ <- Names]),
        #{<<"components">> := Locked, <<"lockfileVersion">> := 1} = lyn_json:decode(element(2, file:read_file(filename:join(Dir, "lyn-ui.lock.json")))),
        ?assertEqual(lists:sort([<<"ui/components/", N/binary, ".lyne">> || N <- Names]), lists:sort(maps:keys(Locked))),
        ?assertEqual([], filelib:wildcard(filename:join(Dir, "*.tmp")))
    end).

%% A component that uses another one: the bundle says so, and an install without it says what is missing
requires_test() ->
    with_app(fun(Cfg, Dir) ->
        lyn_component_registry:clear(),
        Card = filename:join([Dir, "ui", "components", "card.lyne"]),
        ok = filelib:ensure_dir(Card),
        ok = file:write_file(Card, <<"-component.\ncard() -> <div><Badge label=\"a\" /><Frame /></div>.\n\n-component.\nframe() -> <hr />.\n">>),
        Bundle = lyn_ui_kit:export(Card, #{}),
        ?assertMatch(#{<<"requires">> := [<<"Badge">>], <<"components">> := [<<"card">>, <<"frame">>]}, Bundle),
        ok = file:delete(Card),
        Install = fun() -> lyn_ui_kit:install(lyn_json:encode(Bundle), Cfg, false) end,
        ?assertEqual(<<"card needs Badge, which this project doesn't have: install that first">>, err(Install)),
        ?assertNot(filelib:is_file(Card)),
        ok = file:write_file(filename:join([Dir, "ui", "components", "badge.lyne"]), ?COMPONENT),
        ?assertEqual(Card, Install()),
        ?assertNot(maps:is_key(<<"requires">>, lyn_ui_kit:export(filename:join([Dir, "ui", "components", "badge.lyne"]), #{})))
    end).

%% raw.githubusercontent.com in trouble: the file from GitHub's API; both in trouble: the first answer's error
raw_server_down_test() ->
    with_app(fun(_Cfg, _Dir) ->
        Api = <<"https://api.github.com/repos/someone/kit/contents/a%20b/badge.lyne?ref=", ?SHA/binary>>,
        Answer = fun(ApiAnswer) ->
            lyn_ui_kit:set_fetcher(fun(U) -> case U of Api -> ApiAnswer; _ -> {503, <<"down">>} end end),
            fun() -> lyn_ui_kit:remote_preview(<<"a b/badge.lyne">>, <<"someone/kit">>, ?SHA) end
        end,
        Good = Answer({200, lyn_json:encode(#{<<"content">> => <<(base64:encode(?COMPONENT))/binary, "\n">>})}),
        ?assertMatch(#{<<"source">> := ?COMPONENT}, Good()),
        [?assertEqual(<<"Could not fetch a b/badge.lyne from someone/kit (HTTP 503)">>, err(Answer(A)))
         || A <- [{404, <<>>}, {200, <<"junk">>}, {200, <<"{\"content\": \"!!\"}">>}, {200, <<"{}">>}]]
    end).
