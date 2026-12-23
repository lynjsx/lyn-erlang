-module(lyn_error_details_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").
-export([log/2]).

%% What an error tells goes to the developer at this computer only, without passwords, and it names the .lyne file and
%% the line there.

-define(SECRET, "redis://app:S3cr/et@1@cache.example").

%% {address, file, source, line that fails}
pages() ->
    [
        {<<"/plain">>, "ui/pages/plain.lyne", <<"-page(\"/plain\").\n\nplain() ->\n    A = 1,\n    B = A + 1,\n    error({connect, <<\"", ?SECRET, "\">>, B}).\n">>, 6},
        {<<"/markup">>, "ui/pages/markup.lyne",
         <<"-page(\"/markup\").\nmarkup() ->\n    <main class=\"a\"\n          id=\"b\">\n        <h1>Several lines</h1>\n        <p>\n            {<<\"fine\">>}\n        </p>\n"
           "        <p title={\n            lists:nth(2, [1])\n        }>text</p>\n    </main>.\n">>, 10},
        {<<"/within">>, "ui/pages/within.lyne",
         <<"-page(\"/within\").\nwithin() ->\n    <main>\n        <p>{length([1])}</p>\n        <ul>\n            {[\n                <li>{binary_to_atom(X)}</li>\n"
           "                || X <- [<<\"a\">>, 7]\n            ]}\n        </ul>\n    </main>.\n">>, 7},
        {<<"/component">>, "ui/components/broken.lyne", <<"%% a comment\n\n-component.\nbroken(Props) ->\n    N = maps:get(<<\"n\">>, Props),\n    <b>\n        {N}\n        {10 div N}\n    </b>.\n">>, 8},
        {<<"/after">>, "ui/pages/after.lyne",
         <<"-page(\"/after\").\nafter_it() ->\n    <div>\n        <Broken n={5} />\n        <p>and\n           then</p>\n        {lists:nth(3, [1])}\n    </div>.\n">>, 7},
        {<<"/state">>, "ui/pages/state.lyne",
         <<"-page(\"/state\").\nstate_page() ->\n    N = state(1),\n    Wrong = lists:nth(2, [1]),\n    <button onClick={fun() -> N := N + 1 end}>\n        {N}{Wrong}\n    </button>.\n">>, 4},
        {<<"/state_markup">>, "ui/pages/state_markup.lyne",
         <<"-page(\"/state_markup\").\nstate_markup() ->\n    N = state(1),\n    <div>\n        <button onClick={fun() -> N := N + 1 end}>\n            {N}\n        </button>\n"
           "        <i>\n            {lists:nth(2, [1])}\n        </i>\n    </div>.\n">>, 9},
        {<<"/choice">>, "ui/pages/choice.lyne",
         <<"-page(\"/choice\").\nchoice() ->\n    What = case get(nothing) of\n        undefined -> 1;\n        _ -> 2\n    end,\n    F = fun(X) ->\n        case X of\n            2 -> two\n"
           "        end\n    end,\n    [begin\n        _ = V,\n        F(What)\n     end || V <- [1]].\n">>, 8},
        {<<"/api/fails">>, "ui/api.lyne",
         <<"-route({\"GET\", \"/api/fails\"}).\nfails(_Req) ->\n    Text = \"text\",\n    ok = {error,\n          Text}.\n\n-route({\"GET\", \"/api/refused\"}).\nrefused(_Req) ->\n"
           "    lyn_rpc_error:raise(<<\"Pick another name\">>, 422, #{}).\n">>, 4}
    ].

app(Name) ->
    Dir = lyn_test:tmp_dir(Name),
    Write = fun(F, Text) -> Path = filename:join(Dir, F), ok = filelib:ensure_dir(Path), ok = file:write_file(Path, Text) end,
    Write("lyn.json", <<"{\"name\": \"errors\"}">>),
    [Write(F, Source) || {_, F, Source, _} <- pages()],
    Write("ui/pages/component.lyne", <<"-page(\"/component\").\ncomponent() -> <main><Broken n={0} /></main>.\n">>),
    Dir.

ask(Project, Path, Peer, Headers) ->
    lyn_http_app:answer(lyn_request:new(#{path => Path, headers => Headers, remote_ip => Peer}), Project).

has(Body, Text) -> binary:match(iolist_to_binary(Body), Text) =/= nomatch.

quiet(Fun) ->
    #{level := Level} = logger:get_primary_config(),
    logger:set_primary_config(level, none),
    try Fun() after logger:set_primary_config(level, Level) end.

with(Fun) ->
    Dir = app("error details"),
    try quiet(fun() -> Fun(lyn_project:load(Dir)) end)
    after lyn_state:clear_global(project), file:del_dir_r(Dir) end.

%% The page and the JSON name the source and its line; the source line is on the page
lines_test() ->
    with(fun(Project) -> lines(Project) end).

lines(Project) ->
    [begin
         #lyn_res{status = 500, body = Page} = ask(Project, Path, <<"127.0.0.1">>, #{}),
         Place = iolist_to_binary([File, $:, integer_to_binary(Line)]),
         Text = lists:nth(Line, binary:split(Source, <<"\n">>, [global])),
         Shown = iolist_to_binary(["<span class=\"hl\">", integer_to_binary(Line), " | ", lyn_html:escape(lyn_mask:secrets(Text))]),
         ?assertEqual({Path, true, true}, {Path, has(Page, <<" in ", Place/binary, "</div>">>), has(Page, Shown)}),
         #lyn_res{status = 500, body = Json} = ask(Project, Path, <<"127.0.0.1">>, #{<<"accept">> => <<"application/json">>}),
         {ok, Told} = lyn_json:decode_safe(iolist_to_binary(Json)),
         ?assertMatch({Path, #{<<"ok">> := false, <<"line">> := Line}}, {Path, Told}),
         ?assertEqual(list_to_binary(File), maps:get(<<"file">>, Told))
     end || {Path, File, Source, Line} <- pages()].

%% ...also when the app's folder is reached through a link
linked_folder_test() ->
    Dir = app("error details linked"),
    Link = Dir ++ "_link",
    ok = file:make_symlink(Dir, Link),
    try quiet(fun() -> lines(lyn_project:load(Link)) end)
    after lyn_state:clear_global(project), file:delete(Link), file:del_dir_r(Dir) end.

%% Everybody else learns that there is an error, and nothing about it
only_for_the_developer_test() ->
    with(fun(#{config := Cfg} = Project) ->
        Tells = [<<"connect">>, <<"error">>, <<"S3cr">>, <<"plain.lyne">>, <<"cache.example">>, <<"badmatch">>, <<"api.lyne">>],
        Json = #{<<"accept">> => <<"application/json">>},
        Remote = [{<<"192.0.2.7">>, #{}}, {<<"127.0.0.1">>, #{<<"x-forwarded-for">> => <<"192.0.2.7">>}}, {<<"127.0.0.1">>, #{<<"host">> => <<"evil.example">>}}],
        [begin
             #lyn_res{status = 500, body = Page, headers = Headers} = ask(Project, <<"/plain">>, Peer, H),
             ?assertEqual([], [T || T <- Tells, T =/= <<"error">>, has(Page, T)]),
             ?assert(has(Page, <<"<title>Lyn error</title>">>)),
             ?assert(has(Page, <<"terminal of the development server">>)),
             ?assertMatch(#{<<"cache-control">> := <<"no-store">>}, Headers),
             [begin
                  #lyn_res{status = 500, body = Body} = ask(Project, Path, Peer, maps:merge(H, Json)),
                  ?assertEqual({ok, #{<<"ok">> => false, <<"error">> => <<"Internal server error">>}}, lyn_json:decode_safe(iolist_to_binary(Body)))
              end || Path <- [<<"/plain">>, <<"/api/fails">>]]
         end || {Peer, H} <- Remote],
        %% What the app tells its visitors is the same for everybody
        [?assertMatch(#lyn_res{status = 422, body = B} when B =/= <<>>, ask(Project, <<"/api/refused">>, Peer, H)) || {Peer, H} <- [{<<"127.0.0.1">>, #{}} | Remote]],
        ?assert(has((ask(Project, <<"/api/refused">>, <<"192.0.2.7">>, #{}))#lyn_res.body, <<"Pick another name">>)),
        %% Without "debug", and in production, nobody
        [begin
             #lyn_res{status = 500, body = Page} = lyn_error_page:exception(error, secret_reason, [], lyn_request:new(#{path => <<"/x">>, remote_ip => <<"127.0.0.1">>}), C),
             ?assertEqual({Text, false}, {Text, not has(Page, Text) orelse has(Page, <<"secret_reason">>)})
         end || {C, Text} <- [{Cfg#lyn_config{debug = false}, <<"Something went wrong">>}, {Cfg#lyn_config{env = <<"prod">>}, <<"<h1>500 Internal Server Error</h1>">>}]]
    end).

%% The developer sees the message, without the password; the log too
masked_test() ->
    with(fun(Project) ->
        [begin
             #lyn_res{body = Body} = ask(Project, <<"/plain">>, <<"127.0.0.1">>, H),
             ?assertEqual({true, true, false}, {has(Body, <<"connect">>), has(Body, <<"@cache.example">>), has(Body, <<"S3cr">>)})
         end || H <- [#{}, #{<<"accept">> => <<"application/json">>}]]
    end).

log_test() ->
    Self = self(),
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => Self}),
    try
        Dir = app("error details log"),
        try ask(lyn_project:load(Dir), <<"/plain">>, <<"192.0.2.7">>, #{})
        after lyn_state:clear_global(project), file:del_dir_r(Dir) end,
        Text = receive {logged, T} -> T after 1000 -> <<>> end,
        ?assertEqual({true, true, false}, {has(Text, <<"GET /plain failed">>), has(Text, <<"ui/pages/plain.lyne:6">>), has(Text, <<"S3cr">>)})
    after logger:remove_handler(?MODULE) end.

%% (this module is the log's handler above)
log(#{msg := {Format, Args}}, #{config := Pid}) when is_list(Args) -> Pid ! {logged, unicode:characters_to_binary(io_lib:format(Format, Args))};
log(_, _) -> ok.

%% A stack, and the reason of a process that ended, hold the arguments of a call
arguments_test() ->
    Req = lyn_request:new(#{path => <<"/x">>, remote_ip => <<"127.0.0.1">>}),
    quiet(fun() ->
        #lyn_res{body = Page} = lyn_error_page:exception(exit, {noproc, {gen_server, call, [db, {login, <<"hunter22">>}]}},
            [{m, f, [<<"hunter22">>], [{file, "src/m.erl"}, {line, 3}]}, {m, g, 0, []}], Req, #lyn_config{debug = true}),
        ?assertEqual({true, true, false}, {has(Page, <<"{gen_server,call,2}">>), has(Page, <<"m:f/1 (src/m.erl:3)">>), has(Page, <<"hunter22">>)})
    end),
    ?assertEqual(<<"{badarg,[{m,f,1,[]}]}">>, lyn_mask:reason({badarg, [{m, f, [secret], []}]})),
    ?assertEqual(<<"{m,f,[a|b]}">>, lyn_mask:reason({m, f, [a | b]})).

%% A page that doesn't compile
compile_error_test() ->
    Dir = app("error details compile"),
    Cfg = (lyn_config:load_file(Dir))#lyn_config{hot_reload = true},
    try quiet(fun() ->
        Project = lyn_project:load(Cfg),
        ok = file:write_file(filename:join(Dir, "ui/pages/bad.lyne"), <<"-page(\"/bad\").\r\nbad() ->\r\n    <p>{\"password=hunter22\" ++ <script>}</p>.\r\n">>),
        #lyn_res{status = 500, body = Page} = ask(Project, <<"/plain">>, <<"127.0.0.1">>, #{}),
        ?assertEqual({true, true, true, false}, {has(Page, <<".lyne Compile Error">>), has(Page, <<"bad.lyne:3:">>), has(Page, <<"&lt;script&gt;">>), has(Page, <<"hunter22">>)}),
        #lyn_res{status = 500, body = Plain} = ask(Project, <<"/plain">>, <<"192.0.2.7">>, #{}),
        ?assertEqual({false, true}, {has(Plain, <<"bad">>), has(Plain, <<"Something went wrong">>)}),
        #lyn_res{status = 500, body = Json} = ask(Project, <<"/plain">>, <<"127.0.0.1">>, #{<<"accept">> => <<"application/json">>}),
        ?assertMatch({ok, #{<<"line">> := 3}}, lyn_json:decode_safe(iolist_to_binary(Json))),
        %% (a file that is gone: the message alone)
        Err = lyn_compile_error:new(<<"wrong">>, <<"/nowhere/at/all.lyne">>, 1, 1),
        #lyn_res{body = NoFile} = lyn_error_page:compile_error(Err, lyn_request:new(#{remote_ip => <<"127.0.0.1">>}), Cfg),
        ?assertEqual({true, false}, {has(NoFile, <<"wrong">>), has(NoFile, <<"<pre>">>)})
    end)
    after lyn_state:clear_global(project), file:del_dir_r(Dir) end.

%% The module that Erlang's compiler gets is the one to read in .lyn-cache/erl, without the compiler's marks
readable_module_test() ->
    Compiled = lyn_file_compiler:compile_source(<<"p() ->\n    <p>\n        {<<\"é\"/utf8>>}\n    </p>.\n"/utf8>>, #{file => <<"/app/ui/p.lyne">>, root => <<"/app/">>}),
    Text = lyn_file_compiler:erlang_code(Compiled),
    ?assertEqual({nomatch, true}, {binary:match(Text, <<"lyn@line">>), has(Text, <<"-file(\"ui/p.lyne\", 1).">>)}),
    ?assertMatch({ok, _, _}, erl_scan:string(unicode:characters_to_list(Text))).

%% Every kind of expression that has another in it gets its marks (the newest ones aren't in each OTP that Lyn runs on),
%% and code that the compiler wrote itself stands on one line
marks_test() ->
    F = {call, 5, {atom, 5, f}, []},
    Marked = {call, 5, {atom, 5, 'lyn@line'}, [{integer, 5, 5}, F]},
    X = {var, 5, 'X'},
    [?assertEqual({Kind, 5, X, Marked}, lyn_lines:mark({Kind, 5, X, F}))
     || Kind <- [maybe_match, generate, generate_strict, b_generate, b_generate_strict, m_generate, m_generate_strict]],
    Text = {attribute, {1, 1}, x, {odd, "text"}},
    ?assertEqual({tuple, 9, [{atom, 9, a}, {integer, 9, 1}]}, lyn_lines:settle({tuple, {3, 7}, [{atom, 3, a}, {integer, erl_anno:new(4), 1}]}, {9, 2})),
    ?assertEqual({attribute, 9, x, {odd, "text"}}, lyn_lines:settle(Text, 9)),
    [?assertEqual(T, lyn_lines:settle(T, 9)) || T <- [{function, f, 1}, {"no node", 1}, {remote, nowhere, 1}]].

%% What only Erlang's own compiler refuses is an error of the .lyne file too
refused_by_erlang_test() ->
    Source = <<"-module(details_refused).\n-page(\"/refused\").\nrefused() ->\n    <p>x</p>.\n\nother(X) when element(X) ->\n    X.\n">>,
    try lyn_file_compiler:beam(lyn_file_compiler:compile_source(Source, #{file => <<"/a/refused.lyne">>, root => <<"/a">>})), ?assert(false)
    catch throw:{lyn_compile_error, #{file := File, line := Line}} -> ?assertEqual({<<"/a/refused.lyne">>, 6}, {File, Line})
    end.
