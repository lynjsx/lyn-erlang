-module(lyn_request_work_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% What a request costs that needs no database, session or permission: no statement, and one look at the disk for a page.

production_test_() -> {timeout, 60, fun production/0}.

production() ->
    {ok, _} = application:ensure_all_started(lyn),
    try lyn_db:close() catch _:_ -> ok end,
    Dir = lyn_test:tmp_dir("work"),
    File = fun(Name, Text) -> F = filename:join(Dir, Name), ok = filelib:ensure_dir(F), ok = file:write_file(F, Text) end,
    File("lyn.json", <<"{\"name\": \"Work\", \"env\": \"production\", \"secret\": \"0123456789abcdef0123456789abcdef\"}">>),
    File("public/a.txt", <<"a file">>),
    File("ui/pages/plain.lyne", <<"-page(\"/plain\").\nplain() -> <h1>Plain</h1>.\n">>),
    File("ui/pages/guarded.lyne", <<"-page(\"/guarded\").\nguarded() -> <div><i permission=\"notes.edit\">Edit</i></div>.\n">>),
    File("ui/pages/counter.lyne", <<"-rpc.\ntwice(N) -> N * 2.\n\n-page(\"/counter\").\ncounter() ->\n    N = state(1),\n    <button onClick={fun() -> N := twice(N) end}>{N}</button>.\n">>),
    File("ui/pages/asks.lyne", <<"-page(\"/asks\").\nasks() ->\n    N = state(1),\n    <div><button onClick={fun() -> N := N + 1 end}>{N}</button>{case N > 0 andalso is_allowed(<<\"notes.edit\">>) of true -> <b>Edit</b>; false -> undefined end}</div>.\n">>),
    File("ui/api/ping.lyne", <<"-route({get, \"/api/ping\"}).\nping() -> #{<<\"pong\">> => true}.\n">>),
    File("ui/api/enter.lyne", <<"-route({get, \"/api/enter\"}).\nenter() -> lyn_auth:login(#{<<\"id\">> => 7, <<\"role\">> => <<\"editor\">>}), #{<<\"in\">> => true}.\n">>),
    try
        #{config := Cfg} = Project = lyn_project:load(Dir),
        ?assert(lyn_config:is_prod(Cfg)),
        {ok, _} = lyn_db:connect(filename:join([Dir, "app.sqlite"])),
        ok = lyn_db:exec_raw(<<"CREATE TABLE notes (id INTEGER PRIMARY KEY)">>),
        T = lyn_test:new(Project),
        Get = fun(Path) -> fun(C) -> lyn_test:get(C, Path) end end,
        %% (the first request loads code and reads the runtime)
        Call = fun(C) -> lyn_test:rpc(C, <<"lyne_ui_pages_counter:twice">>, [4]) end,
        [_ = Ask(T) || Ask <- [Get(<<"/plain">>), Get(<<"/counter">>), Get(<<"/api/ping">>), Call]],
        [begin
             ?assertEqual({<<"plain page">>, 200, 0, 1}, cost(<<"plain page">>, T, Get(<<"/plain">>))),
             ?assertEqual({<<"interactive page">>, 200, 0, 1}, cost(<<"interactive page">>, T, Get(<<"/counter">>))),
             ?assertEqual({<<"endpoint">>, 200, 0, 1}, cost(<<"endpoint">>, T, Get(<<"/api/ping">>))),
             ?assertEqual({<<"server function">>, 200, 0, 0}, cost(<<"server function">>, T, Call))
         end || _ <- [1, 2]],
        %% Who is signed in: what the console's roles grant is in the database, and asked for where browser code asks
        _ = lyn_rbac:save_role(undefined, <<"Editor">>, <<"editor">>, <<>>, [<<"notes.edit">>]),
        #{client := In} = lyn_test:get(T, <<"/api/enter">>),
        ?assertMatch({_, 200, 0, _}, cost(<<"plain page">>, In, Get(<<"/plain">>))),
        ?assertMatch({_, 200, 0, _}, cost(<<"interactive page">>, In, Get(<<"/counter">>))),
        ?assertMatch({_, 200, N, _} when N > 0, cost(<<"asks">>, In, Get(<<"/asks">>))),
        Has = fun(C, Path, Text) -> #{body := B} = lyn_test:get(C, Path), binary:match(B, Text) =/= nomatch end,
        ?assert(Has(In, <<"/asks">>, <<"<meta name=\"lyn-permissions\" content=\"[&quot;notes.edit&quot;]\">">>)),
        ?assert(Has(T, <<"/asks">>, <<"<meta name=\"lyn-permissions\" content=\"[]\">">>)),
        ?assert(Has(In, <<"/guarded">>, <<"<i>Edit</i>">>)),
        ?assertNot(Has(In, <<"/guarded">>, <<"lyn-permissions">>)),
        ?assertMatch({_, 200, 0, _}, cost(<<"file">>, T, Get(<<"/a.txt">>))),
        File("public/plain", <<"newer">>),
        ?assertMatch(#{body := <<"newer">>}, lyn_test:get(T, <<"/plain">>))
    after
        try lyn_db:close() catch _:_ -> ok end,
        lyn_state:delete_global(project, current),
        file:del_dir_r(Dir)
    end.

%% Links are followed in every part of a path, and none that goes round in circles or leads to nothing
real_path_test() ->
    Dir = lyn_test:tmp_dir("path"),
    ok = filelib:ensure_dir(filename:join([Dir, "a", "b", "x"])),
    At = fun(Name) -> filename:join(Dir, Name) end,
    try
        ok = file:write_file(At("a/b/file"), <<"x">>),
        [ok = file:make_symlink(To, At(Name)) || {Name, To} <- [{"rel", "a/b"}, {"abs", At("a")}, {"up", "a/../a/./b/file"}, {"loop", "loop"}, {"gone", "nowhere"}]],
        {ok, File} = lyn_path:real(At("a/b/file")),
        [?assertEqual({Name, {ok, File}}, {Name, lyn_path:real(At(Name))}) || Name <- ["rel/file", "abs/b/file", "up"]],
        [?assertEqual({Name, error}, {Name, lyn_path:real(At(Name))}) || Name <- ["loop", "gone", "a/b/none", "a/b/file/none"]],
        ?assertEqual({ok, File}, lyn_path:inside(Dir, "up")),
        ?assertEqual(error, lyn_path:inside(At("a/b"), "../../rel/../file")),
        ?assertEqual(error, lyn_path:inside(Dir, "rel")),
        [?assertEqual(error, lyn_path:inside(At("a/b"), Out)) || ok <- [file:write_file(At("outside"), <<"x">>), file:make_symlink("../../outside", At("a/b/out"))], Out <- ["out"]]
    after file:del_dir_r(Dir) end.

%% {What, status, statements, looks at the disk}, by the calls of this process (and of what it starts)
cost(What, T, Ask) ->
    Self = self(),
    Counter = spawn_link(fun() -> count(Self, 0, []) end),
    Disk = [{prim_file, F, '_'} || F <- [read_file_info, read_link_info, read_link, read_link_all, read_file, open, list_dir]],
    Db = [{lyn_sqlite_port, '_', '_'}],
    [erlang:trace_pattern(P, true, [global]) || P <- Disk ++ [{file, F, '_'} || F <- [read_file_info, read_link_info, read_link, read_link_all, read_file, open, list_dir]] ++ Db],
    erlang:trace(self(), true, [call, {tracer, Counter}]),
    #{status := Status} = R = try Ask(T) after erlang:trace(self(), false, [call]), erlang:trace_pattern({'_', '_', '_'}, false, [global]) end,
    _ = R,
    Ref = erlang:trace_delivered(self()),
    receive {trace_delivered, _, Ref} -> ok end,
    Counter ! {total, Self},
    receive {counted, Statements, Looks} -> {What, Status, Statements, length(Looks)} end.

count(To, Statements, Looks) ->
    receive
        {trace, _, call, {lyn_sqlite_port, _, _}} -> count(To, Statements + 1, Looks);
        %% (`file` hands what is raw to `prim_file`, and the rest to its server)
        {trace, _, call, {prim_file, F, Args}} -> count(To, Statements, [{F, Args} | Looks]);
        {trace, _, call, {file, F, Args}} -> count(To, Statements, case lists:last(Args) of Opts when is_list(Opts), Opts =/= [], is_atom(hd(Opts)) -> Looks; _ -> [{F, Args} | Looks] end);
        {total, To} -> [io:format(user, "~0p~n", [L]) || os:getenv("LOOKS") =/= false, L <- Looks], To ! {counted, Statements, Looks}
    end.
