-module(lyn_check_tests).
-include_lib("eunit/include/eunit.hrl").

%% `lyne check` finds each of these, with its line, and nothing in the demos

check(Files) ->
    {ok, _} = application:ensure_all_started(lyn),
    Dir = lyn_test:tmp_dir("check"),
    maps:foreach(fun(F, Text) ->
        Path = filename:join(Dir, F),
        ok = filelib:ensure_dir(Path),
        ok = file:write_file(Path, Text)
    end, Files#{"lyn.json" => <<"{\"sources\": [\"ui\"]}">>}),
    try
        #{errors := Errors} = lyn_project:check_all(Dir),
        [{L, M} || {_, #{line := L, message := M}} <- Errors]
    after
        file:del_dir_r(Dir)
    end.

page(Body) -> page([], Body).
page(Attrs, Body) -> check(#{"ui/index.lyne" => ["-module(chk_index).\n-page(\"/\").\n", Attrs, Body]}).

has(Errors, Line, Text) ->
    case [x || {L, M} <- Errors, L =:= Line, binary:match(M, Text) =/= nomatch] of
        [_ | _] -> ok;
        [] -> error({not_reported, Line, Text, Errors})
    end.

names_that_are_not_there_test() ->
    ok = has(page("index() ->\n    Name = <<\"Ann\">>,\n    <p>{Naem}{Name}</p>.\n"), 5, <<"Naem">>),
    Errors = page("index() ->\n    N = state(0),\n    <button onClick={fun() -> nope:gone(N) end}>{helper_missing(N)}</button>.\n"),
    ok = has(Errors, 5, <<"helper_missing/1">>),
    ok = has(Errors, 5, <<"nope">>),
    ok = has(page("index() ->\n    <p>{lists:nope([])}</p>.\n"), 4, <<"lists:nope/1">>),
    ok = has(page("index() ->\n    <p>{lists:sum([], 1, 2)}</p>.\n"), 4, <<"lists:sum/3">>),
    ok = has(page("index() ->\n    <div>\n        <Nope a={1} />\n    </div>.\n"), 5, <<"<Nope>">>),
    ok = has(page("index() ->\n    N = state(0),\n    <button onClick={fun() -> M := 1 end}>{N}</button>.\n"), 5, <<"M">>).

guards_test() ->
    ok = has(page("-permision(<<\"admin\">>).\n", "index() -> <p>secret</p>.\n"), 3, <<"-permission">>),
    ok = has(page("-atuh(true).\n", "index() -> <p>secret</p>.\n"), 3, <<"-auth">>),
    ok = has(page("-auth(admin).\n", "index() -> <p>secret</p>.\n"), 3, <<"-auth">>),
    ok = has(page("-rate_limit(often).\n", "index() -> <p>secret</p>.\n"), 3, <<"-rate_limit">>),
    ok = has(page("-middleware(not_there).\n", "index() -> <p>secret</p>.\n"), 4, <<"not_there">>),
    ok = has(page("index() -> <p><b permision=\"admin\">x</b></p>.\n"), 3, <<"permission">>),
    %% On something nobody outside can call it would look like protection and be none
    ok = has(page("index() -> <p>{total()}</p>.\n\n-permission(<<\"admin\">>).\ntotal() -> 5.\n"), 6, <<"-permission">>).

%% Every way of writing an annotation that Erlang allows; a comment is a comment
annotation_spellings_test() ->
    Auth = fun(Lines) ->
        Src = iolist_to_binary(["-module(chk_ann).\n", Lines, "\nf(A) -> A.\n"]),
        #{meta := #{server_functions := [M]}} = lyn_file_compiler:compile_source(Src, #{file => <<"ui/ann.lyne">>}),
        maps:get(auth, M)
    end,
    [?assertEqual({Lines, true}, {Lines, Auth(Lines)}) || Lines <- [
        "-rpc.\n-auth(true).", "-rpc. -auth(true).", "-auth(true).\n-rpc.", "-rpc.\n-auth(true). % -auth(false).",
        "-rpc.\n  -  auth ( true ) .", "-rpc.\n-\nauth(true).", "-rpc.\n-'auth'(true).", "-rpc.\n-auth true.", "-rpc.\n-auth.",
        "-rpc.\n-auth( % why\n    true % because\n).", "-rpc.\r\n-auth(true).\r\n", "-rpc.\n-auth(true).\n%% About f\n\n%% more",
        "-rpc.\n-auth(true).\n-spec f(term()) -> term().", "-auth(true).\n-export([f/1]).\n-rpc.", "-rpc.\n-auth(true).\n-record(r, {a})."
    ]],
    ?assertEqual(undefined, Auth("-rpc.\n%% -auth(true).")).

%% An annotation that can't be understood, or would be dropped, is an error
annotation_mistakes_test() ->
    [ok = has(page([Ann, "\n"], "index() -> <p>secret</p>.\n"), Line, Text) || {Ann, Line, Text} <- [
        {"-auth(#{role => admin}).\n-auth(true).", 4, <<"-auth stands twice">>},
        {"-rate_limit({5, 60}).\n-rate_limit({500, 60}).", 4, <<"-rate_limit stands twice">>},
        {"-auth(#{role => []}).", 3, <<"-auth takes">>}, {"-auth(#{role => 5}).", 3, <<"-auth takes">>},
        {"-auth(#{rol => admin}).", 3, <<"-auth takes">>}, {"-auth(role, admin).", 3, <<"attribute">>},
        {"-auth().", 3, <<"syntax">>}, {"-auth(true),", 4, <<"attribute">>}, {"-Auth(true).", 3, <<"syntax">>},
        {"-permission([]).", 3, <<"-permission takes">>}, {"-permission(\"\").", 3, <<"-permission takes">>},
        {"-permission({any, \"a\"}).", 3, <<"-permission takes">>}, {"-permission(5).", 3, <<"-permission takes">>},
        {"-rate_limit({0, 60}).", 3, <<"-rate_limit takes">>}, {"-rate_limit({5, -1}).", 3, <<"-rate_limit takes">>},
        {"-rate_limit(#{max => 5, windw => 1}).", 3, <<"-rate_limit takes">>},
        {"-middleware(\"lists\").", 3, <<"-middleware takes">>}, {"-middleware([]).", 3, <<"-middleware takes">>},
        {"-layout(false).", 3, <<"-layout takes no value">>}
    ]],
    [ok = has(check(#{"ui/api.lyne" => ["-module(chk_api).\n", Ann, "\nf() -> 1.\n"]}), 2, Text) || {Ann, Text} <- [
        {"-rpc(#{auth => true}).", <<"-rpc takes no value">>}, {"-server(admin).", <<"-server takes no value">>},
        {"-route({post, \"/a\", #{auth => true}}).", <<"-route takes">>}, {"-route({pots, \"/a\"}).", <<"-route takes">>},
        {"-route([post, \"/a\"]).", <<"-route takes">>}, {"-page({\"/a\", #{auth => true}}).", <<"-page takes">>},
        {"-admin(#{role => boss}).", <<"-admin takes">>}, {"-service(#{nme => x}).", <<"-service takes">>}, {"-service.", <<"syntax">>}
    ]].

%% Two permissions, or two middlewares, both count
annotations_that_add_up_test() ->
    Src = <<"-module(chk_ann).\n-rpc.\n-permission(\"a\").\n-permission([b, <<\"c\">>]).\n-middleware(m1).\n-middleware({m2, go}).\nf() -> 1.\n">>,
    #{meta := #{server_functions := [M]}} = lyn_file_compiler:compile_source(Src, #{file => <<"ui/ann.lyne">>}),
    ?assertMatch(#{permission := [<<"a">>, <<"b">>, <<"c">>], middleware := [m1, {m2, go}]}, M).

%% A guard may be a function of the project itself, which isn't loaded while it is checked
middleware_of_the_project_test() ->
    Page = fun(Mw) -> ["-module(chk_index).\n-page(\"/\").\n-middleware(", Mw, ").\nindex() -> <p>x</p>.\n"] end,
    Files = fun(Mw) -> #{"ui/index.lyne" => Page(Mw), "ui/guard.lyne" => "-module(chk_guard).\n\ncall(Req, Next) -> Next(Req).\n\nstrict(Req, Next) -> Next(Req).\n\none(Req) -> Req.\n"} end,
    [?assertEqual({Mw, []}, {Mw, check(Files(Mw))}) || Mw <- ["chk_guard", "{chk_guard, strict}", "[chk_guard, {chk_guard, strict}]"]],
    [ok = has(check(Files(Mw)), 4, <<"There is no middleware">>) || Mw <- ["{chk_guard, one}", "{chk_guard, gone}", "chk_gard"]].

modules_test() ->
    Page = fun(Mod, Path) -> ["-module(", Mod, ").\n-page(\"", Path, "\").\nindex() -> <p>x</p>.\n"] end,
    ok = has(check(#{"ui/a.lyne" => Page("chk_same", "/a"), "ui/b.lyne" => Page("chk_same", "/b")}), 1, <<"chk_same">>),
    ok = has(check(#{"ui/a.lyne" => Page("chk_a", "/x"), "ui/b.lyne" => Page("chk_b", "/x")}), 3, <<"/x">>),
    [ok = has(check(#{"ui/a.lyne" => Page(M, "/")}), 1, <<"-module">>) || M <- ["lists", "crypto", "lyn_auth"]].

%% A module of the project's own, and one of the same name from another project that is loaded already
modules_in_erlang_files_test() ->
    {ok, chk_boot, Beam} = compile:forms([{attribute, 1, module, chk_boot}], []),
    {module, chk_boot} = code:load_binary(chk_boot, "elsewhere/chk_boot.erl", Beam),
    Project = fun(Attr, Call) -> check(#{
        "chk_boot.erl" => ["-module(chk_boot).\n", Attr, "start() -> 1.\nhidden() -> 2.\n"],
        "ui/index.lyne" => ["-module(chk_index).\n-page(\"/\").\nindex() -> <p>{chk_boot:", Call, "}</p>.\n"]
    }) end,
    ?assertEqual([], Project("-export([start/0]).\n", "start()")),
    ok = has(Project("-export([start/0]).\n", "hidden()"), 3, <<"chk_boot:hidden/0">>),
    ok = has(Project("-export([start/0]).\n", "start(1)"), 3, <<"chk_boot:start/1">>),
    ?assertEqual([], Project("-compile(export_all).\n", "hidden()")).

browser_code_test() ->
    Button = fun(Call, Rest) -> page(["index() ->\n    N = state(0),\n    <button onClick={fun() -> N := ", Call, " end}>{N}</button>.\n", Rest]) end,
    ok = has(Button("crypto:strong_rand_bytes(3)", ""), 5, <<"crypto:strong_rand_bytes">>),
    ok = has(Button("secret()", "\nsecret() -> 42.\n"), 5, <<"secret">>),
    ok = has(Button("chk_index:secret()", "\nsecret() -> 42.\n"), 5, <<"secret">>),
    ok = has(Button("open(1, 2)", "\n-rpc.\nopen(X) -> X.\n"), 5, <<"open">>),
    ok = has(Button("lists:mapfoldl(fun(A, B) -> {A, B} end, 0, [])", ""), 5, <<"lists:mapfoldl">>),
    Other = check(#{
        "ui/index.lyne" => "-module(chk_index).\n-page(\"/\").\nindex() ->\n    N = state(0),\n    <button onClick={fun() -> N := chk_other:hidden() end}>{N}</button>.\n",
        "ui/other.lyne" => "-module(chk_other).\n\nhidden() -> 1.\n"
    }),
    ok = has(Other, 5, <<"chk_other:hidden">>),
    %% What waits for the server can't be in markup that the browser draws
    ok = has(page("index() ->\n    N = state(0),\n    <button onClick={fun() -> N := 1 end}>{double(N)}</button>.\n\n-rpc.\ndouble(X) -> X * 2.\n"), 5, <<"double">>).

right_code_has_no_problems_test() ->
    ?assertEqual([], page("index() ->\n    N = state(0),\n    if\n        N > 2 -> <b>many</b>;\n        true -> <button onClick={fun() -> N := N + 1 end}>{N}</button>\n    end.\n")),
    ?assertEqual([], page("-auth(#{role => [<<\"admin\">>, <<\"staff\">>], redirect => <<\"/login\">>}).\n-rate_limit({5, 60}).\n", "index() -> <p>x</p>.\n")).

the_demos_have_no_problems_test_() ->
    {ok, _} = application:ensure_all_started(lyn),
    [{Demo, {timeout, 60, fun() -> ?assertEqual([], maps:get(errors, lyn_project:check_all("examples/" ++ Demo))) end}}
        || Demo <- ["board", "site", "kanban", "roster", "coop", "forum"]].

a_project_with_mistakes_does_not_start_test() ->
    Dir = lyn_test:tmp_dir("nostart"),
    File = filename:join(Dir, "ui/index.lyne"),
    ok = filelib:ensure_dir(File),
    ok = file:write_file(File, "-module(chk_index).\n-page(\"/\").\n-permision(<<\"admin\">>).\nindex() -> <p>secret</p>.\n"),
    try ?assertThrow({lyn_compile_error, _}, lyn_project:load(Dir)) after file:del_dir_r(Dir) end.
