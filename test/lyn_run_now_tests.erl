-module(lyn_run_now_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% Studio's Run now: a task runs in an Erlang of its own that loads the app, so whatever it does (print, crash, end its
%% program, take long, leave a transaction open) the server and its answer stay whole.

-define(STUDIO, #{headers => #{<<"x-lyn-studio">> => <<"1">>}}).
-define(NOT_RUN, <<"Not run: it is still running">>).

%% Each task leaves a line in effects.txt when it gets that far
bootstrap() ->
    <<"-module(bootstrap).\n-export([init/1]).\n-include_lib(\"lyn/include/lyn.hrl\").\n"
      "init(#lyn_config{root = Root}) ->\n"
      "    Dir = filename:absname(unicode:characters_to_list(Root)),\n"
      "    {ok, _} = lyn_db:connect(filename:join(Dir, \"app.sqlite\")),\n"
      "    ok = lyn_db:exec_raw(<<\"CREATE TABLE IF NOT EXISTS notes (n INTEGER)\">>),\n"
      "    Mark = fun(What) -> ok = file:write_file(filename:join(Dir, \"effects.txt\"), [What, $\\n], [append]) end,\n"
      "    Wait = fun() -> timer:sleep(1500) end,\n"
      "    [lyn_schedule:register(N, C, F, O) || {N, C, F, O} <- [\n"
      "        {<<\"works\">>, <<\"0 3 * * *\">>, fun() -> io:format(\"printed: ~ts~n\", [<<\"žluť\"/utf8>>]), Mark([\"works \", io_lib:format(\"~p\", [lyn_auth:user()])]) end, #{description => <<\"What it does\">>}},\n"
      "        {<<\"slow\">>, <<\"* * * * *\">>, fun() -> Wait(), Mark(\"slow\") end, #{}},\n"
      "        {<<\"other\">>, <<\"* * * * *\">>, fun() -> Wait(), Mark(\"other\") end, #{without_overlapping => false}},\n"
      "        {<<\"throws\">>, <<\"not a cron\">>, fun() -> error({refused, <<\"redis://al:S3cr/et@1@cache.example:6379\">>}) end, #{}},\n"
      "        {<<\"halts\">>, <<\"0 0 31 2 *\">>, fun() -> lyn_db:exec_raw(<<\"BEGIN IMMEDIATE; INSERT INTO notes VALUES (1)\">>), io:put_chars(\"going\"), halt(3) end, #{}},\n"
      "        {<<\"killed\">>, <<\"0 3 * * 7\">>, fun() -> exit(self(), kill), timer:sleep(1000) end, #{}},\n"
      "        {<<\"loops\">>, <<\"0 3 * * 7\">>, fun() -> spawn_link(fun() -> exit(gone) end), timer:sleep(5000) end, #{}}\n"
      "    ]],\n    ok.\n"/utf8>>.

with_app(Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    try lyn_db:close() catch _:_ -> ok end,
    lyn_schedule:clear(),
    lyn_studio:configure(#{}),
    Dir = lyn_test:tmp_dir("run now"),
    [begin
         File = filename:join(Dir, Name),
         ok = filelib:ensure_dir(File),
         ok = file:write_file(File, Text)
     end || {Name, Text} <- [{"lyn.json", <<"{\"database\": \"app.sqlite\"}">>}, {"app/bootstrap.erl", bootstrap()},
                             {"ui/pages/index.lyne", <<"-module(run_now_index).\n-page(\"/\").\nindex() -> <p>Hi</p>.\n">>}]],
    lyn_activity:for_test(true),
    C = lyn_test:new(Dir),
    #{project := #{config := Cfg}} = C,
    lyn_activity:start(Cfg),
    try Fun(C, Cfg, Dir)
    after
        lyn_activity:for_test(false),
        lyn_schedule:clear(),
        try lyn_db:close() catch _:_ -> ok end,
        file:del_dir_r(Dir)
    end.

run(C, Id) ->
    #{status := 200, json := J} = lyn_test:post_json(C, <<"/_lyn/studio/api/schedules/run">>, #{<<"id">> => Id}, ?STUDIO),
    #{<<"ok">> := Ok, <<"status">> := Status, <<"durationMs">> := Ms, <<"error">> := Error} = J,
    ?assertEqual({Id, 4, Ok}, {Id, map_size(J), Status =:= <<"ran">> orelse Status =:= <<"running">>}),
    {Status, is_number(Ms), Error}.

task(C, Id) ->
    #{status := 200, json := #{<<"tasks">> := Tasks}} = lyn_test:get(C, <<"/_lyn/studio/api/schedules">>, ?STUDIO),
    [T] = [T || #{<<"id">> := I} = T <- Tasks, I =:= Id],
    T.

effects(Dir) ->
    case file:read_file(filename:join(Dir, "effects.txt")) of {ok, B} -> binary:split(B, <<"\n">>, [global, trim]); _ -> [] end.

until(Fun) -> until(Fun, 100).
until(Fun, 0) -> Fun();
until(Fun, N) -> Fun() orelse begin timer:sleep(100), until(Fun, N - 1) end.

both(Funs) ->
    Refs = [element(2, spawn_monitor(fun() -> exit({said, F()}) end)) || F <- Funs],
    [receive {'DOWN', R, _, _, {said, Said}} -> Said; {'DOWN', R, _, _, Why} -> Why after 40000 -> timeout end || R <- Refs].

outcomes_test_() -> {timeout, 120, fun() -> with_app(fun outcomes/3) end}.
outcomes(C, _, Dir) ->
    ?assertMatch(#{<<"description">> := <<"What it does">>, <<"expression">> := <<"0 3 * * *">>, <<"timezone">> := <<"UTC">>, <<"problem">> := null,
                   <<"nextRun">> := Next, <<"running">> := false, <<"lastRun">> := null} when is_integer(Next), task(C, <<"works">>)),
    %% Signed in here, or seeing the app as somebody: nobody is there
    ?assertEqual({<<"ran">>, true, null}, run(C, <<"works">>)),
    ?assertEqual([<<"works undefined">>], effects(Dir)),
    ?assertMatch(#{<<"running">> := false, <<"lastRun">> := #{<<"status">> := <<"ran">>, <<"error">> := null, <<"durationMs">> := Ms}} when is_number(Ms), task(C, <<"works">>)),
    %% One that fails says why, without what its driver says about a password
    {<<"failed">>, true, Why} = run(C, <<"throws">>),
    ?assertMatch({nomatch, {_, _}, {_, _}}, {binary:match(Why, [<<"S3cr">>, <<"et@1">>]), binary:match(Why, <<"refused">>), binary:match(Why, <<"cache.example">>)}),
    ?assertMatch(#{<<"problem">> := <<"\"not a cron\" isn't", _/binary>>, <<"nextRun">> := null, <<"lastRun">> := #{<<"error">> := Why}}, task(C, <<"throws">>)),
    %% One that ends its program takes nothing along, and what it left open is rolled back
    ?assertEqual({<<"failed">>, false, <<"The task ended its process (exit code 3)">>}, run(C, <<"halts">>)),
    ?assertEqual([], lyn_db:query(<<"SELECT * FROM notes">>)),
    %% (...its lock against overlapping too)
    ?assertEqual({<<"failed">>, false, <<"The task ended its process (exit code 3)">>}, run(C, <<"halts">>)),
    ?assertMatch(#{<<"problem">> := null, <<"nextRun">> := null, <<"running">> := false,
                   <<"lastRun">> := #{<<"status">> := <<"failed">>, <<"durationMs">> := null, <<"error">> := <<"The task's process ended before it finished">>}}, task(C, <<"halts">>)),
    %% (the program of a task that is killed goes on, and so says what happened)
    ?assertMatch({<<"failed">>, true, <<"exit:killed">>}, run(C, <<"killed">>)),
    ?assertMatch({<<"failed">>, true, <<"exit:gone">>}, run(C, <<"loops">>)),
    %% What waits for a task ends: that is said, and the task goes on to its end
    Asker = self(),
    spawn_link(fun() -> Asker ! {answer, run(C, <<"slow">>)} end),
    ?assert(until(fun() -> is_pid(global:whereis_name({lyn_run_now, <<"slow">>})) andalso maps:get(<<"running">>, task(C, <<"slow">>)) end)),
    exit(global:whereis_name({lyn_run_now, <<"slow">>}), kill),
    ?assertEqual({<<"failed">>, false, <<"exit:killed">>}, receive {answer, A} -> A after 10000 -> timeout end),
    ?assert(until(fun() -> lists:member(<<"slow">>, effects(Dir)) andalso not maps:get(<<"running">>, task(C, <<"slow">>)) end)),
    ?assertMatch(#{<<"lastRun">> := #{<<"status">> := <<"ran">>}}, task(C, <<"slow">>)),
    %% (its folder would go with the first run after this Erlang has ended)
    [ok = file:del_dir_r(Left) || Left <- filelib:wildcard(filename:dirname(Dir) ++ "/lyn-run-now-" ++ os:getpid() ++ "-*")],
    %% Nothing of a run stays
    ?assertEqual([], filelib:wildcard("*.run", filename:join(Dir, ".lyn-cache/studio/runs"))),
    ?assertEqual(6, map_size(lyn_activity:runs(filename:join(Dir, ".lyn-cache/studio")))).

at_once_test_() -> {timeout, 120, fun() -> with_app(fun at_once/3) end}.
at_once(C, Cfg, Dir) ->
    %% The same task twice: one runs, the other is told so, and the effect is there once
    Same = both([fun() -> run(C, <<"slow">>) end || _ <- [1, 2]]),
    ?assertEqual([{<<"ran">>, true, null}, {<<"skipped">>, false, ?NOT_RUN}], lists:sort(Same)),
    ?assertEqual([<<"slow">>], effects(Dir)),
    %% Two different ones: both
    ?assertEqual([{<<"ran">>, true, null}, {<<"ran">>, true, null}], both([fun() -> run(C, T) end || T <- [<<"slow">>, <<"other">>]])),
    ?assertEqual([<<"other">>, <<"slow">>, <<"slow">>], lists:sort(effects(Dir))),
    %% Longer than Studio waits: it goes on, also when the visitor is gone
    #{status := running, ms := null, error := null} = lyn_run_now:run(Cfg, <<"other">>, 300),
    {Asker, Ref} = spawn_monitor(fun() -> lyn_run_now:run(Cfg, <<"slow">>) end),
    true = until(fun() -> maps:get(<<"running">>, task(C, <<"slow">>)) end),
    exit(Asker, kill),
    receive {'DOWN', Ref, _, _, killed} -> ok end,
    ?assertEqual({<<"skipped">>, false, ?NOT_RUN}, run(C, <<"slow">>)),
    ?assertMatch(#{<<"running">> := true, <<"lastRun">> := #{<<"status">> := <<"ran">>}}, task(C, <<"slow">>)),
    ?assertEqual(true, until(fun() -> length(effects(Dir)) =:= 5 end)),
    ?assertEqual(true, until(fun() -> not maps:get(<<"running">>, task(C, <<"slow">>)) end)),
    %% (its program needs a moment more to end after that)
    ?assertEqual(true, until(fun() -> run(C, <<"slow">>) =:= {<<"ran">>, true, null} end)).

%% The scheduler and Run now take turns, whichever comes first
with_the_scheduler_test_() -> {timeout, 120, fun() -> with_app(fun with_the_scheduler/3) end}.
with_the_scheduler(C, _, Dir) ->
    Time = {{2026, 6, 1}, {12, 30, 0}},
    [Ran, Skipped] = both([fun() -> run(C, <<"slow">>) end,
                           fun() -> true = until(fun() -> maps:get(<<"running">>, task(C, <<"slow">>)) end), lyn_schedule:run_due(Time) end]),
    ?assertEqual({{<<"ran">>, true, null}, [{ok, <<"other">>}]}, {Ran, [R || {ok, _} = R <- Skipped]}),
    ?assertEqual([<<"other">>, <<"slow">>], lists:sort(effects(Dir))),
    [Due, Now] = both([fun() -> lyn_schedule:run_due(Time) end,
                       fun() -> true = until(fun() -> maps:get(<<"running">>, task(C, <<"slow">>)) end), run(C, <<"slow">>) end]),
    ?assertEqual({[{ok, <<"slow">>}, {ok, <<"other">>}], {<<"skipped">>, false, ?NOT_RUN}}, {[R || {ok, _} = R <- Due], Now}),
    ?assertEqual([<<"other">>, <<"other">>, <<"slow">>, <<"slow">>], lists:sort(effects(Dir))).

%% An app that doesn't start in the other Erlang, and one that has no such task there
not_there_test_() -> {timeout, 60, fun() -> with_app(fun not_there/3) end}.
not_there(C, _, Dir) ->
    lyn_schedule:register(<<"only here">>, <<"* * * * *">>, fun() -> ok end),
    ?assertMatch({<<"failed">>, false, <<"The task isn't there when the app is started for it", _/binary>>}, run(C, <<"only here">>)),
    Unknown = fun(Body) -> maps:with([status, json], lyn_test:post_json(C, <<"/_lyn/studio/api/schedules/run">>, Body, ?STUDIO)) end,
    [?assertEqual({Id, #{status => 404, json => #{<<"error">> => <<"No task has this id">>}}}, {Id, Unknown(#{<<"id">> => Id})})
     || Id <- [<<"nothing">>, <<"works\n">>, <<"../works">>, <<"7">>]],
    [?assertEqual({Body, #{status => 400, json => #{<<"error">> => <<"An id is required">>}}}, {Body, Unknown(Body)}) || Body <- [#{}, #{<<"id">> => <<>>}]],
    ?assertMatch(#{status := 422, json := #{<<"error">> := <<"\"id\" must be text", _/binary>>}}, Unknown(#{<<"id">> => [1]})),
    Bootstrap = filename:join(Dir, "app/bootstrap.erl"),
    ok = file:write_file(Bootstrap, <<"-module(bootstrap).\n-export([init/1]).\ninit(_) -> error({no_server, <<\"amqp://a:b/c@d@host\">>}).\n">>),
    {<<"failed">>, false, Why} = run(C, <<"works">>),
    ?assertMatch({{_, _}, nomatch}, {binary:match(Why, <<"no_server">>), binary:match(Why, <<"b/c">>)}),
    ok = file:write_file(Bootstrap, <<"-module(bootstrap).\ninit( -> ok.\n">>),
    ?assertMatch({<<"failed">>, false, <<"The app doesn't ", _/binary>>}, run(C, <<"works">>)),
    ?assertEqual([], effects(Dir)).

%% What the other Erlang makes of it, seen from inside
outcome_test_() -> {timeout, 60, fun() -> with_app(fun outcome/3) end}.
outcome(_, _, Dir) ->
    File = filename:join(Dir, "note.json"),
    Do = fun(Task) -> lyn_run_now:outcome(unicode:characters_to_binary(Dir), Task, File) end,
    ?assertMatch(#{<<"status">> := <<"ran">>, <<"error">> := null}, Do(<<"works">>)),
    %% (the lock it had, for the server to give back if this program had ended there)
    {ok, Note} = file:read_file(File),
    ?assertMatch(#{<<"lock">> := Until} when is_integer(Until), lyn_json:decode(Note)),
    ?assertMatch(#{<<"status">> := <<"failed">>, <<"error">> := <<"error:", _/binary>>}, Do(<<"throws">>)),
    ?assertMatch(#{<<"status">> := <<"failed">>, <<"ms">> := null, <<"error">> := <<"The task isn't there", _/binary>>}, Do(<<"nobody's">>)),
    %% Another server of this folder has the task, or the scheduler
    Studio = filename:join(Dir, ".lyn-cache/studio"),
    {ok, Release} = lyn_activity:once(Studio, lyn_activity:task_key(<<"works">>)),
    ?assertEqual(#{<<"status">> => <<"skipped">>}, Do(<<"works">>)),
    ok = Release(),
    _ = lyn_db:execute(<<"INSERT INTO lyn_schedule_locks (name, expires_at) VALUES ('works', 9999999999)">>),
    ?assertEqual(#{<<"status">> => <<"skipped">>}, Do(<<"works">>)),
    %% The folder for its note is gone: the task runs all the same
    _ = lyn_db:execute(<<"DELETE FROM lyn_schedule_locks">>),
    ?assertMatch(#{<<"status">> := <<"ran">>}, lyn_run_now:outcome(unicode:characters_to_binary(Dir), <<"works">>, filename:join(Dir, "gone/note.json"))),
    %% An app that doesn't compile, doesn't start, or has no settings that can be read
    Page = filename:join(Dir, "ui/pages/index.lyne"),
    ok = file:write_file(Page, <<"-page(\"/\").\nindex() -> <p>.\n">>),
    ?assertMatch(#{<<"error">> := <<"The app doesn't compile: ", _/binary>>}, Do(<<"works">>)),
    ok = file:write_file(Page, <<"-page(\"/\").\nindex() -> <p>x</p>.\n">>),
    ok = file:write_file(filename:join(Dir, "app/bootstrap.erl"), <<"-module(bootstrap).\n-export([init/1]).\ninit(_) -> error({down, <<\"app:S3cr/et@1@host\">>}).\n">>),
    #{<<"error">> := <<"The app doesn't start: ", Why/binary>>} = Do(<<"works">>),
    ?assertEqual(nomatch, binary:match(Why, <<"S3cr">>)),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{">>),
    ?assertMatch(#{<<"status">> := <<"failed">>, <<"error">> := <<_, _/binary>>}, Do(<<"works">>)).

%% Where a task's prints go when the server that reads them may be gone: every way to print is answered
printer_test() ->
    {ok, L} = gen_tcp:listen(0, []),
    gen_tcp:close(L),
    [begin
         P = lyn_erl:printer(To),
         Ask = fun(Request) -> Ref = make_ref(), P ! {io_request, self(), Ref, Request}, receive {io_reply, Ref, R} -> R after 5000 -> timeout end end,
         ?assertEqual([ok, ok, ok, ok, {error, put_chars}, {error, nope}, {error, enotsup}, {error, enotsup}],
                      [ok = io:put_chars(P, []), io:format(P, "", []), Ask({put_chars, unicode, []}), Ask({requests, [{setopts, []}, {put_chars, unicode, ""}]}),
                       Ask({put_chars, unicode, [16#110000]}), Ask({put_chars, unicode, lyn_erl, nope, []}), Ask({requests, [{get_line, unicode, ""}, {setopts, []}]}),
                       Ask({get_line, unicode, ""})]),
         ?assertMatch([{binary, true} | _], io:getopts(P)),
         P ! something_else,
         ?assertEqual(ok, io:put_chars(P, [])),
         exit(P, kill)
     end || To <- [none, {fd, 2, 2}]].

%% Nowhere to write what the program has to know: the run failed, and it says why
no_temporary_folder_test() -> with_app(fun(C, Cfg, Dir) ->
    Before = os:getenv("TMPDIR"),
    os:putenv("TMPDIR", filename:join(Dir, "not there")),
    try
        ?assertEqual(#{status => failed, ms => null, error => <<"The temporary folder can't be written: no such file or directory">>}, lyn_run_now:run(Cfg, <<"other">>)),
        ?assertMatch({<<"failed">>, _, <<"The temporary folder", _/binary>>}, run(C, <<"other">>))
    after case Before of false -> os:unsetenv("TMPDIR"); _ -> os:putenv("TMPDIR", Before) end end
end).
