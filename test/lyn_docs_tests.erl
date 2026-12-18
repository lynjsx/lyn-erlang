-module(lyn_docs_tests).
-include_lib("eunit/include/eunit.hrl").

%% What the guides show must work: each Erlang block is compiled and checked as `lyne check` does, the modules of one
%% guide as one project. A block that isn't a module is the body of a function. JSON must parse, links must lead
%% somewhere. (The block that needs Cowboy, which Lyn doesn't bring, is only parsed: see lyn_host_servers_tests.)

guides() -> ["README.md", "SECURITY.md", "llms.txt" | filelib:wildcard("docs/*.md")].

erlang_blocks_test_() ->
    {timeout, 120, fun() ->
        application:ensure_all_started(lyn),
        Problems = lists:flatmap(fun problems/1, guides()),
        [?debugFmt("~ts", [P]) || P <- Problems],
        ?assertEqual([], Problems)
    end}.

problems(Guide) ->
    Blocks = blocks(Guide, "erlang"),
    Dir = lyn_test:tmp_dir("docs"),
    Write = fun(Name, Text) ->
        Path = filename:join([Dir, "ui", Name ++ ".lyne"]),
        ok = filelib:ensure_dir(Path),
        ok = file:write_file(Path, Text)
    end,
    ok = filelib:ensure_path(Dir),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{}">>),
    try
        [write(Write, N, B) || {N, B} <- lists:enumerate(Blocks), binary:match(B, <<"cowboy_router">>) =:= nomatch],
        #{errors := Found} = lyn_project:check_all(Dir),
        [io_lib:format("~ts: ~ts", [Guide, lyn_compile_error:format(E)]) || {_, E} <- Found]
    after
        file:del_dir_r(Dir)
    end.

write(Write, N, Block) ->
    case re:run(Block, <<"^-module\\(([a-z_]+)\\)">>, [{capture, [1], list}]) of
        {match, [Mod]} -> Write(Mod, Block);
        nomatch ->
            Name = "fragment_" ++ integer_to_list(N),
            Write(Name, ["-module(", Name, ").\n\nrun() ->\n", Block])
    end.

json_blocks_test() ->
    [?assertMatch({_, _, {ok, _}}, {Guide, B, lyn_json:decode_safe(B)}) || Guide <- guides(), B <- blocks(Guide, "json")].

links_test() ->
    Missing = [{Guide, Link} || Guide <- guides(), Link <- links(Guide), not filelib:is_regular(filename:join(filename:dirname(Guide), Link))],
    ?assertEqual([], Missing).

%% Every guide is listed, in the index and for machines
index_test() ->
    Guides = [filename:basename(F) || F <- filelib:wildcard("docs/*.md"), filename:basename(F) =/= "README.md"],
    ?assertEqual([], Guides -- links("docs/README.md")),
    ?assertEqual([], Guides -- [filename:basename(L) || L <- links("llms.txt")]).

links(Guide) ->
    {ok, Text} = file:read_file(Guide),
    case re:run(Text, <<"\\]\\(([^)#:]+)\\)">>, [global, {capture, [1], list}]) of
        {match, L} -> lists:append(L);
        nomatch -> []
    end.

blocks(Guide, Lang) ->
    {ok, Text} = file:read_file(Guide),
    case re:run(Text, ["```", Lang, "\\n(.*?)\\n```"], [global, dotall, {capture, [1], binary}]) of
        {match, L} -> [<<B/binary, "\n">> || [B] <- L];
        nomatch -> []
    end.
