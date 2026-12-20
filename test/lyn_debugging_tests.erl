-module(lyn_debugging_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% Breakpoints in handlers: the source map, the files that `lyne new` writes for VS Code, and `lyne dev --reuse`

source() ->
    <<"-module(debug_page).\n"
      "secret() -> <<\"SERVER ONLY\">>.\n"
      "\n"
      "-page(\"/debug\").\n"
      "index() ->\n"
      "    Count = state(0),\n"
      "    Key = secret(),\n"
      "    Add = fun(N) ->\n"
      "        Count := Count + N,\n"
      "        case Count > 4 of\n"
      "            true -> Count := 0;\n"
      "            false -> ok\n"
      "        end\n"
      "    end,\n"
      "    <main data-n={byte_size(Key)}>\n"
      "        <button onClick={fun() -> Add(1) end}>{Count}</button>\n"
      "        <button onClick={fun() ->\n"
      "            Next = Count + 1,\n"
      "            window:setTimeout(fun() ->\n"
      "                Count := Next\n"
      "            end, 1)\n"
      "        end}>later</button>\n"
      "        <Other />\n"
      "    </main>.\n"
      "\n"
      "-component.\n"
      "other() ->\n"
      "    N = state(1),\n"
      "    <i onClick={fun() -> N := 2 end}>{N}</i>.\n">>.

vlq(Segment) -> vlq(Segment, 0, 0).
vlq(<<>>, _, _) -> [];
vlq(<<C, Rest/binary>>, Value, Shift) ->
    {D, 1} = binary:match(<<"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/">>, <<C>>),
    V = Value bor ((D band 31) bsl Shift),
    if
        D >= 32 -> vlq(Rest, V, Shift + 5);
        V band 1 =:= 1 -> [-(V bsr 1) | vlq(Rest, 0, 0)];
        true -> [V bsr 1 | vlq(Rest, 0, 0)]
    end.

%% [{line of the source, line of code}], and the map
mapped(Js) ->
    {match, [Base64]} = re:run(Js, "base64,(\\S+)", [{capture, all_but_first, binary}]),
    Map = lyn_json:decode(base64:decode(Base64)),
    Segments = binary:split(maps:get(<<"mappings">>, Map), <<";">>, [global]),
    Code = lists:sublist(binary:split(Js, <<"\n">>, [global]), length(Segments)),
    {Lines, _} = lists:mapfoldl(fun({<<>>, _}, At) -> {[], At};
        ({Segment, Text}, At) ->
            [0, 0, Down, 0] = vlq(Segment),
            {[{At + Down, Text}], At + Down}
    end, 1, lists:zip(Segments, Code)),
    {lists:append(Lines), Map}.

with_project(Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    Dir = lyn_test:tmp_dir("debugging"),
    ok = filelib:ensure_dir(filename:join(Dir, "ui/pages/x")),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{}">>),
    ok = file:write_file(filename:join(Dir, "ui/pages/debug_page.lyne"), source()),
    try Fun(Dir) after file:del_dir_r(Dir) end.

scripts(Dir, Hot) ->
    Cfg = (lyn_config:load_file(Dir))#lyn_config{hot_reload = Hot},
    #lyn_res{status = 200, body = Html} = lyn_http_app:handle(lyn_request:new(#{method => <<"GET">>, path => <<"/debug">>}), lyn_project:load(Cfg)),
    {match, Found} = re:run(Html, "<script data-lyn-components>(.*?)</script>", [global, dotall, {capture, all_but_first, binary}]),
    [Js || [Js] <- Found].

has(Text, Js) -> binary:match(Js, Text) =/= nomatch.

handler_statements_have_lines_of_their_own_test() ->
    with_project(fun(Dir) ->
        Scripts = scripts(Dir, true),
        [Js] = [S || S <- Scripts, has(<<"register(\"debug_page:index\"">>, S)],
        {Lines, Map} = mapped(Js),
        [begin
            {N, Code} = lists:keyfind(N, 1, Lines),
            [?assertNot(has(T, Code)) || T <- [<<"register">>, <<"texts:">>, <<"events:">>, <<"__lh_Add =">>]]
        end || N <- [9, 10, 11, 16, 18, 19, 20]],
        ?assert(lists:member({9, <<"s.count = (s.count + n); ">>}, Lines)),
        ?assert(has(<<"//# sourceURL=lyn:///debug_page:index.js">>, Js)),
        File = iolist_to_binary(filename:join(Dir, "ui/pages/debug_page.lyne")),
        ?assertEqual([<<"file://", File/binary>>], maps:get(<<"sources">>, Map)),
        %% The text of the handlers only, at their lines
        [Text] = maps:get(<<"sourcesContent">>, Map),
        ?assertEqual(nomatch, re:run(Text, "SERVER ONLY|secret")),
        ?assertEqual(<<"        Count := Count + N,">>, lists:nth(9, binary:split(Text, <<"\n">>, [global]))),
        %% One script for each component
        ?assertEqual(2, length([S || S <- Scripts, has(<<"sourceMappingURL">>, S)])),
        ?assertEqual([], [S || S <- Scripts, length(binary:matches(S, <<"__lyn.register(">>)) > 1])
    end).

the_code_with_a_map_does_the_same_test() ->
    with_project(fun(Dir) ->
        Page = fun(Hot) -> iolist_to_binary(["<!DOCTYPE html><html><body>", rendered(),
            [["<script data-lyn-components>", S, "</script>"] || S <- scripts(Dir, Hot)], "</body></html>"]) end,
        Click = <<"const b = document.querySelector('button'); const seen = [];\n"
                  "for (let i = 0; i < 6; i++) { b.click(); await flush(); seen.push(b.textContent); } return seen;">>,
        {ok, #{<<"result">> := Seen}} = lyn_test:browser_eval(Page(true), Click),
        ?assertEqual([<<"1">>, <<"2">>, <<"3">>, <<"4">>, <<"0">>, <<"1">>], Seen),
        ?assertMatch({ok, #{<<"result">> := Seen}}, lyn_test:browser_eval(Page(false), Click))
    end).

rendered() ->
    lyn_component_registry:reset_page_usage(),
    lyn_html:render_children(debug_page:index()).

without_hot_reloading_there_is_no_map_test() ->
    with_project(fun(Dir) ->
        [Js] = scripts(Dir, false),
        [?assertNot(has(T, Js)) || T <- [<<"sourceMappingURL">>, <<"sourceURL">>, <<1>>]],
        ?assert(has(<<"const __lh_Add = (s, p, n) => { s.count = (s.count + n); return (">>, Js))
    end).

file_urls_test() ->
    ?assertEqual(<<"file:///app/a%20b.lyne">>, lyn_source_map:file_url(<<"/app/a b.lyne">>)),
    ?assertEqual(<<"file:///C:/app/b.lyne">>, lyn_source_map:file_url(<<"C:\\app\\b.lyne">>)),
    ?assertEqual(<<"b.lyne">>, lyn_source_map:file_url(<<"b.lyne">>)).

the_project_is_a_hash_test() ->
    Id = lyn_hmr:project_id("."),
    ?assertMatch({match, _}, re:run(Id, "^[0-9a-f]{16}$")),
    ?assertNotEqual(Id, lyn_hmr:project_id("..")).

the_documented_files_are_those_that_new_writes_test() ->
    {ok, Docs} = file:read_file("docs/hot-reloading.md"),
    [?assert(has(Text, Docs)) || {Name, Text} <- lyn_vscode:files(), Name =/= "settings.json"].

%% Starts `lyne` in Dir
lyne(Dir, Args) ->
    {ok, Here} = file:get_cwd(),
    open_port({spawn_executable, filename:join(Here, "bin/lyne")},
        [binary, exit_status, stderr_to_stdout, {line, 1000}, {cd, Dir}, {args, Args}, {env, [{"LYN_PACKAGE_ROOT", false}, {"LYN_ENV", false}]}]).

%% The line that matches, or {its exit code, what it wrote}
wait(Port, Ready, Seen) ->
    receive
        {Port, {data, {_, Line}}} ->
            case re:run(Line, Ready) of nomatch -> wait(Port, Ready, [Seen, Line, "\n"]); _ -> Line end;
        {Port, {exit_status, Code}} -> {Code, iolist_to_binary(Seen)}
    after 60000 -> error({nothing_like, Ready, iolist_to_binary(Seen)})
    end.

vscode_and_reuse_test_() ->
    {timeout, 200, fun() ->
        Dir = lyn_test:tmp_dir("vscode"),
        ok = filelib:ensure_path(Dir),
        try
            [{0, _} = wait(lyne(Dir, ["new", N]), "^never$", []) || N <- ["one", "two"]],
            One = filename:join(Dir, "one"),
            Read = fun(Name) -> {ok, B} = file:read_file(filename:join([One, ".vscode", Name])), lyn_json:decode(B) end,
            #{<<"configurations">> := Configs} = Read("launch.json"),
            #{<<"tasks">> := [#{<<"label">> := Label, <<"command">> := <<"lyne dev --reuse">>, <<"problemMatcher">> := Matcher}]} = Read("tasks.json"),
            [?assertEqual(Label, maps:get(<<"preLaunchTask">>, C)) || C <- Configs],
            ?assertMatch([#{<<"name">> := <<"Lyn: browser only">>, <<"type">> := <<"chrome">>, <<"url">> := <<"http://127.0.0.1:8080">>}], Configs),
            ?assertEqual(#{<<"debug.allowBreakpointsEverywhere">> => true}, Read("settings.json")),
            #{<<"background">> := #{<<"endsPattern">> := Ready}} = Matcher,

            {ok, L} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
            {ok, N} = inet:port(L),
            PortArg = "--port=" ++ integer_to_list(N),
            %% Another program has it
            {1, Taken} = wait(lyne(One, ["dev", "--reuse", PortArg]), Ready, []),
            ?assert(has(<<"in use by another server">>, Taken)),
            ok = gen_tcp:close(L),

            First = lyne(One, ["dev", "--reuse", PortArg]),
            {os_pid, Pid} = erlang:port_info(First, os_pid),
            try
                ?assert(has(iolist_to_binary(["http://127.0.0.1:", integer_to_list(N)]), wait(First, Ready, []))),
                Again = lyne(One, ["dev", "--reuse", PortArg]),
                ?assert(is_binary(wait(Again, Ready, []))),
                ?assertMatch({0, _}, wait(Again, "^never$", [])),
                ?assertMatch({1, _}, wait(lyne(One, ["dev", PortArg]), Ready, [])),
                ?assertMatch({1, _}, wait(lyne(filename:join(Dir, "two"), ["dev", "--reuse", PortArg]), Ready, []))
            after
                os:cmd("kill " ++ integer_to_list(Pid))
            end
        after
            file:del_dir_r(Dir)
        end
    end}.
