-module(lyn_activity_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% What Studio's Activity tab has to show, on the edges: when anything is kept at all, mails of every size and origin,
%% runs whose process is gone, and events sent by hand.

-define(STUDIO, #{headers => #{<<"x-lyn-studio">> => <<"1">>}}).
-define(API, "/_lyn/studio/api/").

with_app(Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    try lyn_db:close() catch _:_ -> ok end,
    lyn_studio:configure(#{}),
    lyn_schedule:clear(),
    Env = os:getenv("LYN_ENV"),
    os:unsetenv("LYN_ENV"),
    Dir = lyn_test:tmp_dir("activity"),
    File = filename:join(Dir, "ui/pages/index.lyne"),
    ok = filelib:ensure_dir(File),
    ok = file:write_file(File, <<"-page(\"/\").\nindex() -> <p>Hi</p>.\n">>),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"mail\": {\"from\": \"app@x.example\"}}">>),
    C = lyn_test:new(Dir),
    #{project := #{config := Cfg}} = C,
    lyn_activity:for_test(true),
    lyn_activity:start(Cfg),
    try Fun(C, Cfg, lyn_activity:dir(Cfg))
    after
        lyn_activity:for_test(false),
        lyn_activity:keep_in(Cfg#lyn_config{env = <<"production">>}),
        lyn_schedule:clear(),
        case Env of false -> ok; _ -> os:putenv("LYN_ENV", Env) end,
        file:del_dir_r(Dir)
    end.

get(C, Action) -> lyn_test:get(C, <<?API, Action/binary>>, ?STUDIO).
post(C, Action, Body) -> lyn_test:post_json(C, <<?API, Action/binary>>, Body, ?STUDIO).
raw(C, Action, Body) -> lyn_test:dispatch(C, <<"POST">>, <<?API, Action/binary>>, Body, #{headers => #{<<"x-lyn-studio">> => <<"1">>, <<"content-type">> => <<"application/json">>}}).
json(#{json := J}) -> J.
refusal(#{status := S, json := #{<<"error">> := E}}) -> {S, E}.

messages(C) -> maps:get(<<"messages">>, json(get(C, <<"mail">>))).
note(Subject) -> note(Subject, #{}).
note(Subject, More) ->
    lyn_activity:add_mail(maps:merge(#{from => <<"app@x.example">>, to => [<<"ann@x.example">>], subject => Subject, text => <<"hello">>, html => <<>>,
                                       headers => [], transport => <<"smtp">>, status => sent}, More)).
mode(File) -> {ok, I} = file:read_file_info(File), element(8, I) band 8#777.
kept(Dir) -> lists:sort(filelib:wildcard(filename:join(Dir, "mail/*"))).

%% ---------------------------------------------------------------------------------------------
%% When anything is kept

only_for_the_developer_test() ->
    with_app(fun(C, Cfg, Dir) ->
        On = filename:join(Dir, "on.json"),
        Kept = fun() -> note(<<"one">>), N = length(kept(Dir)), lyn_activity:clear_mails(Dir), N end,
        Say = fun(Machine, Until) -> ok = file:write_file(On, lyn_json:encode(#{<<"machine">> => Machine, <<"until">> => Until})) end,
        {ok, Host} = inet:gethostname(),
        Here = list_to_binary(Host),
        Now = erlang:system_time(second),
        ?assertEqual(1, Kept()),
        ?assertEqual({8#700, 8#600}, {mode(Dir), mode(On)}),
        %% A test run, another machine's folder, a time that is over (what was kept goes too), a file that says nothing
        lyn_activity:for_test(false),
        ?assertEqual(0, Kept()),
        lyn_activity:for_test(true),
        note(<<"kept">>),
        Say(<<"another-machine">>, Now + 3600),
        note(<<"copied">>),
        ?assertEqual(1, length(kept(Dir))),
        Say(<<"another-machine">>, Now - 1),
        note(<<"over">>),
        ?assertEqual([], kept(Dir)),
        [begin
             ok = file:write_file(On, Text),
             ?assertEqual({Text, 0}, {Text, Kept()})
         end || Text <- [<<>>, <<"{">>, <<"[]">>, <<"{\"machine\": \"", Here/binary, "\"}">>, <<"{\"machine\": \"", Here/binary, "\", \"until\": \"tomorrow\"}">>]],
        ok = file:delete(On),
        ?assertEqual(0, Kept()),
        %% Studio is used again: from now on, and a page's many requests write it once
        lyn_activity:renew(Cfg),
        ?assertEqual(1, Kept()),
        {ok, Written} = file:read_file(On),
        lyn_activity:renew(Cfg),
        ?assertEqual({ok, Written}, file:read_file(On)),
        #{<<"until">> := Until} = lyn_json:decode(Written),
        ?assert(abs(Until - Now - 86400) < 30),
        Say(Here, Now + 60),
        ?assertMatch(#{status := 200}, get(C, <<"mail">>)),
        ?assertMatch({ok, <<"{", _/binary>>}, file:read_file(On)),
        ?assertNotEqual(Now + 60, maps:get(<<"until">>, lyn_json:decode(element(2, file:read_file(On))))),
        %% Production, by this process's settings or by the project it serves
        os:putenv("LYN_ENV", "production"),
        lyn_activity:keep_in(Cfg#lyn_config{env = <<"production">>}),
        ?assertEqual(undefined, lyn_activity:keeping()),
        ?assertEqual(0, Kept()),
        lyn_activity:renew(Cfg#lyn_config{env = <<"production">>}),
        os:unsetenv("LYN_ENV"),
        lyn_activity:keep_in(Cfg),
        ?assertEqual(1, Kept())
    end).

%% A folder that can't be made, or that is a link: the mail goes out, and nothing is written
nowhere_to_keep_test() ->
    with_app(fun(C, Cfg, Dir) ->
        Send = fun() -> lyn_mail:send(#{to => <<"ann@x.example">>, subject => <<"S">>, text => <<"T">>}, #{}) end,
        ?assertEqual({ok, logged}, Send()),
        ?assertEqual(1, length(messages(C))),
        ok = file:del_dir_r(Dir),
        Elsewhere = Dir ++ "-elsewhere",
        ok = file:make_dir(Elsewhere),
        ok = file:make_symlink(Elsewhere, Dir),
        lyn_activity:renew(Cfg),
        ?assertEqual({ok, logged}, Send()),
        ?assertEqual({ok, []}, file:list_dir(Elsewhere)),
        ?assertEqual([], messages(C)),
        ok = file:delete(Dir),
        ok = file:write_file(Dir, <<"a file">>),
        lyn_activity:start(Cfg),
        ?assertEqual({ok, logged}, Send()),
        ?assertEqual([], messages(C)),
        %% (Run now has no folder for its locks then, and does without)
        {ok, Release} = lyn_activity:once(Dir, <<"key">>),
        ?assertEqual(ok, Release()),
        ?assertEqual(none, lyn_activity:run_started(<<"key">>)),
        ?assertEqual(ok, lyn_activity:run_ended(none, {ran, 1, null}, []))
    end).

%% ---------------------------------------------------------------------------------------------
%% Mails

mails_test() ->
    with_app(fun(C, _, Dir) ->
        ?assertEqual([], messages(C)),
        [note(<<"mail ", (integer_to_binary(N))/binary>>) || N <- lists:seq(1, 60)],
        Listed = messages(C),
        ?assertEqual(50, length(Listed)),
        ?assertMatch([#{<<"subject">> := <<"mail 60">>, <<"to">> := [<<"ann@x.example">>], <<"recipients">> := 1, <<"status">> := <<"sent">>, <<"error">> := null} | _], Listed),
        ?assertMatch(#{<<"subject">> := <<"mail 11">>}, lists:last(Listed)),
        ?assertEqual(50, length(kept(Dir))),
        ?assertEqual([8#600], lists:usort([mode(F) || F <- kept(Dir)])),
        ?assertEqual(8#700, mode(filename:join(Dir, "mail"))),
        %% One by its id, which is only ever compared
        #{<<"id">> := Id} = hd(Listed),
        ?assertMatch(#{<<"id">> := Id, <<"text">> := <<"hello">>, <<"html">> := null, <<"cut">> := false}, json(get(C, <<"mail/message?id=", Id/binary>>))),
        ok = file:write_file(filename:join(Dir, "secret.json"), <<"{}">>),
        [?assertEqual({Bad, {404, <<"This mail is no longer kept">>}}, {Bad, refusal(get(C, <<"mail/message?id=", Bad/binary>>))})
         || Bad <- [<<"../secret">>, <<"..%2Fsecret">>, <<"../../.env">>, <<"on">>, <<"%00">>, <<"*">>, <<Id/binary, ".json">>, <<"0">>]],
        [?assertEqual({400, <<"An id is required">>}, refusal(get(C, <<"mail/message", Q/binary>>))) || Q <- [<<>>, <<"?id=">>]],
        ?assertEqual(405, maps:get(status, get(C, <<"mail/clear">>))),
        ?assertEqual(#{<<"ok">> => true}, json(post(C, <<"mail/clear">>, #{}))),
        ?assertEqual({[], []}, {messages(C), kept(Dir)}),
        %% Everybody who got it, also those that the mail itself doesn't name
        {ok, _} = lyn_mail:send(#{to => <<"ann@x.example">>, cc => [<<"c@x.example">>, <<"d@x.example">>], bcc => <<"e@x.example">>, reply_to => <<"f@x.example">>,
                                  subject => <<"Many">>, text => <<"T">>, headers => #{<<"X-Tag">> => <<"1">>}}, #{driver => <<"log">>}),
        [#{<<"id">> := Many, <<"recipients">> := 4}] = messages(C),
        #{<<"headers">> := Own} = Whole = json(get(C, <<"mail/message?id=", Many/binary>>)),
        ?assertMatch(#{<<"to">> := [<<"ann@x.example">>], <<"cc">> := [<<"c@x.example">>, <<"d@x.example">>], <<"bcc">> := [<<"e@x.example">>], <<"replyTo">> := <<"f@x.example">>}, Whole),
        ?assert(lists:member(#{<<"name">> => <<"X-Tag">>, <<"value">> => <<"1">>}, Own)),
        ?assertEqual(#{<<"ok">> => true}, json(post(C, <<"mail/clear">>, #{}))),
        %% A transport that crashes: noted, and the app gets the same error as without Studio
        ?assertError(function_clause, lyn_mail:send(#{to => <<"ann@x.example">>, subject => <<"Never">>, text => <<"T">>},
                                                    #{driver => <<"http">>, url => <<"http://127.0.0.1:1/">>, api_key => 5})),
        ?assertMatch([#{<<"subject">> := <<"Never">>, <<"status">> := <<"failed">>, <<"error">> := <<"function_clause">>}], messages(C))
    end).

%% Large, many-sided and odd: what is kept is short and valid, and the mail itself isn't changed
odd_mails_test() ->
    with_app(fun(C, _, Dir) ->
        One = fun() -> [#{<<"id">> := Id}] = messages(C), M = json(get(C, <<"mail/message?id=", Id/binary>>)), lyn_activity:clear_mails(Dir), M end,
        note(<<"big">>, #{html => binary:copy(<<"é"/utf8>>, 150 * 1024)}),
        #{<<"html">> := Html, <<"cut">> := true, <<"text">> := <<"hello">>} = One(),
        ?assert(byte_size(Html) =< 256 * 1024 + 3),
        ?assertEqual(<<"…"/utf8>>, binary:part(Html, byte_size(Html), -3)),
        %% 12 MB that is no UTF-8, without holding it many times over
        Mail = #{to => [<<"ann@x.example">>], from => <<>>, subject => <<255, "s">>, text => binary:copy(<<255, 254, 0, $a>>, 3 * 1024 * 1024), html => <<>>,
                 transport => <<"smtp">>, status => sent},
        {Pid, Ref} = spawn_opt(fun() -> receive go -> ok end, exit({made, lyn_activity:add_mail(Mail)}) end,
                               [monitor, {max_heap_size, #{size => 6 * 1024 * 1024, kill => true, error_logger => false}}]),
        Pid ! go,
        ?assertEqual({made, ok}, receive {'DOWN', Ref, process, Pid, Why} -> Why after 30000 -> timeout end),
        #{<<"from">> := null, <<"subject">> := Subject, <<"text">> := Text, <<"cut">> := true} = One(),
        ?assert(is_list(unicode:characters_to_list(<<Subject/binary, Text/binary>>))),
        %% More recipients and headers than are listed; long ones are cut
        note(binary:copy(<<"x">>, 5000), #{to => [<<"p", (integer_to_binary(N))/binary, "@x.example">> || N <- lists:seq(1, 130)],
                                         headers => [{<<"X-", (integer_to_binary(N))/binary>>, <<"v">>} || N <- lists:seq(1, 130)]}),
        #{<<"to">> := To, <<"recipients">> := 130, <<"headers">> := Headers, <<"subject">> := Long} = One(),
        ?assertEqual({100, 100, 1003}, {length(To), length(Headers), byte_size(Long)}),
        %% A failure: its reason, without the password; one that says nothing
        note(<<"f">>, #{status => failed, error => {down, <<"smtp://app:S3cr/et@1@mail.example">>}}),
        #{<<"status">> := <<"failed">>, <<"error">> := Why1} = One(),
        ?assertEqual({nomatch, true}, {binary:match(Why1, <<"S3cr">>), binary:match(Why1, <<"@mail.example">>) =/= nomatch}),
        note(<<"f">>, #{status => failed, error => " "}),
        ?assertMatch(#{<<"error">> := <<_, _/binary>>}, One()),
        %% What isn't whole isn't a mail, and does no harm
        note(<<"good">>),
        [Good] = kept(Dir),
        {ok, Json} = file:read_file(Good),
        [ok = file:write_file(filename:join([Dir, "mail", "99999999999999" ++ integer_to_list(10 + N) ++ "-aaaaaaaa.json"]), T)
         || {N, T} <- lists:enumerate([<<>>, <<"{">>, <<"[]">>, <<"{}">>, binary:replace(Json, <<"\"sent\"">>, <<"\"maybe\"">>), binary:part(Json, 0, 40)])],
        ok = file:make_symlink(Good, filename:join([Dir, "mail", "9999999999999999-bbbbbbbb.json"])),
        ?assertMatch([#{<<"subject">> := <<"good">>}], messages(C)),
        %% Yesterday's are gone, and what a process left half written
        lyn_activity:clear_mails(Dir),
        Old = filename:join([Dir, "mail", lists:flatten(io_lib:format("~16..0b-aaaaaaaa.json", [(erlang:system_time(second) - 86500) * 1000000]))]),
        Half = filename:join([Dir, "mail", "0123456789ab.tmp"]),
        New = filename:join([Dir, "mail", "0123456789cd.tmp"]),
        [ok = file:write_file(F, Json) || F <- [Old, Half, New]],
        ok = file:change_time(Half, calendar:system_time_to_local_time(erlang:system_time(second) - 120, second)),
        ?assertEqual([], messages(C)),
        ?assertEqual([New], kept(Dir)),
        %% Two that need more room than there is: the newest stay
        [note(integer_to_binary(N), #{text => binary:copy(<<"t">>, 250 * 1024), html => binary:copy(<<"h">>, 250 * 1024)}) || N <- lists:seq(1, 20)],
        Room = messages(C),
        ?assert(length(Room) > 10 andalso length(Room) < 20),
        ?assertMatch(#{<<"subject">> := <<"20">>}, hd(Room))
    end).

%% The app's own mails: by which transport, how they ended, and those of the queue's worker process
sent_by_the_app_test() ->
    with_app(fun(C, _, _) ->
        M = #{to => <<"ann@x.example">>, subject => <<"Reset">>, text => <<"T">>, html => <<"<p>T</p>">>},
        ?assertEqual({ok, logged}, lyn_mail:send(M, #{})),
        ?assertMatch([#{<<"transport">> := <<"memory">>, <<"status">> := <<"logged">>}], messages(C)),
        {ok, L} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
        {ok, Port} = inet:port(L),
        gen_tcp:close(L),
        ?assertMatch({error, _}, lyn_mail:send(M, #{<<"driver">> => <<"http">>, <<"url">> => <<"http://127.0.0.1:", (integer_to_binary(Port))/binary, "/">>, <<"api_key">> => <<"k">>})),
        ?assertMatch([#{<<"transport">> := <<"http">>, <<"status">> := <<"failed">>, <<"error">> := <<_, _/binary>>}, _], messages(C)),
        %% A mail with no valid address was handed to nobody
        ?assertMatch({error, _}, lyn_mail:send(M#{to => <<"no address">>}, #{<<"driver">> => <<"smtp">>, <<"host">> => <<"127.0.0.1">>, <<"port">> => Port})),
        ?assertEqual(2, length(messages(C))),
        %% Twenty at once, each by a process of its own
        Refs = [element(2, spawn_monitor(fun() -> {ok, logged} = lyn_mail:send(M, #{}) end)) || _ <- lists:seq(1, 20)],
        [receive {'DOWN', R, _, _, Why} -> ?assertEqual(normal, Why) after 20000 -> error(timeout) end || R <- Refs],
        ?assertEqual(22, length(messages(C)))
    end).

%% ---------------------------------------------------------------------------------------------
%% Runs

runs_test() ->
    with_app(fun(C, _, Dir) ->
        Task = fun() -> [T] = maps:get(<<"tasks">>, json(get(C, <<"schedules">>))), T end,
        lyn_schedule:register(<<"nightly">>, <<"0 3 * * *">>, fun() -> ok end, #{description => "Cleans"}),
        ?assertMatch(#{<<"id">> := <<"nightly">>, <<"description">> := <<"Cleans">>, <<"timezone">> := <<"UTC">>, <<"problem">> := null, <<"running">> := false,
                       <<"lastRun">> := null}, Task()),
        Key = lyn_activity:task_key(<<"nightly">>),
        Runs = fun() -> maps:get(Key, lyn_activity:runs(Dir), none) end,
        %% While it runs, and after
        Mark = lyn_activity:run_started(Key),
        ?assertMatch(#{running := true, last := null}, Runs()),
        ?assertMatch(#{<<"running">> := true}, Task()),
        ok = lyn_activity:run_ended(Mark, {ran, 12.5, null}, [Key]),
        ?assertMatch(#{<<"running">> := false, <<"lastRun">> := #{<<"status">> := <<"ran">>, <<"durationMs">> := 12.5, <<"error">> := null, <<"startedAt">> := _}}, Task()),
        %% The process that ran it is gone: that is how it ended
        {Pid, Ref} = spawn_monitor(fun() -> _ = lyn_activity:run_started(Key), exit(halfway) end),
        receive {'DOWN', Ref, process, Pid, halfway} -> ok end,
        Died = <<"The task's process ended before it finished">>,
        ?assertEqual(Died, (fun Wait(0) -> none;
                                Wait(N) -> case Task() of #{<<"running">> := false, <<"lastRun">> := #{<<"error">> := E}} when is_binary(E) -> E;
                                                          _ -> timer:sleep(20), Wait(N - 1) end end)(100)),
        ?assertMatch(#{running := false, last := #{<<"status">> := <<"failed">>, <<"durationMs">> := null}}, Runs()),
        %% The next run's end takes its file away; tasks that aren't there any more are forgotten
        ok = lyn_activity:run_ended(lyn_activity:run_started(Key), {failed, 1, <<"why">>}, [Key]),
        ?assertMatch(#{last := #{<<"error">> := <<"why">>}}, Runs()),
        ?assertEqual([], filelib:wildcard(filename:join(Dir, "runs/*.run"))),
        Other = lyn_activity:task_key(<<"other">>),
        ok = lyn_activity:run_ended(lyn_activity:run_started(Other), {ran, 1, null}, [Other]),
        ?assertEqual(none, Runs()),
        %% A file that somebody damaged is as good as none
        File = filename:join(Dir, "schedule.json"),
        [begin
             ok = file:write_file(File, Text),
             ?assertEqual({Text, #{}}, {Text, lyn_activity:runs(Dir)})
         end || Text <- [<<"{">>, <<"[]">>, <<"{\"a\": 1}">>, <<"{\"a\": {\"at\": \"x\", \"status\": \"ran\", \"durationMs\": 1, \"error\": null}}">>]],
        %% Another process has the list for a moment: the end is noted all the same
        {ok, Program} = lyn_package:file(["priv", "lyn_sqlite_port"]),
        Hold = fun() ->
            P = open_port({spawn_executable, Program}, [{args, ["--lock", filename:join(Dir, "schedule.lock"), "0"]}, binary, exit_status]),
            receive {P, {data, <<"1">>}} -> P after 5000 -> error(no_lock) end
        end,
        Brief = lyn_activity:run_started(Key),
        Self = self(),
        spawn_link(fun() -> P = Hold(), Self ! held, timer:sleep(200), port_close(P) end),
        receive held -> ok after 5000 -> error(no_lock) end,
        ok = lyn_activity:run_ended(Brief, {ran, 1, null}, [Key]),
        ?assertMatch(#{last := #{<<"status">> := <<"ran">>}}, Runs()),
        ok = file:delete(File),
        %% Another process holds the list for longer than this waits: the task isn't held up, and its end isn't noted
        Port = Hold(),
        T0 = erlang:monotonic_time(millisecond),
        ok = lyn_activity:run_ended(lyn_activity:run_started(Key), {ran, 1, null}, [Key]),
        ?assert(erlang:monotonic_time(millisecond) - T0 < 3000),
        ?assertEqual(none, Runs()),
        port_close(Port),
        %% Once at a time, until it is given back
        {ok, Release} = lyn_activity:once(Dir, Key),
        ?assertEqual(busy, lyn_activity:once(Dir, Key)),
        {ok, Release2} = lyn_activity:once(Dir, Other),
        ok = Release(), ok = Release2(),
        {ok, Release3} = lyn_activity:once(Dir, Key),
        ok = Release3()
    end).

schedules_refused_test() ->
    with_app(fun(C, _, _) ->
        lyn_schedule:register(<<"7">>, <<"0 3 * * *">>, fun() -> ok end),
        [?assertEqual({B, Want}, {B, refusal(raw(C, <<"schedules/run">>, B))}) || {B, Want} <- [
            {<<"{}">>, {400, <<"An id is required">>}}, {<<"{\"id\": \"\"}">>, {400, <<"An id is required">>}}, {<<"{\"id\": null}">>, {400, <<"An id is required">>}},
            {<<"{\"id\": \"nobody\"}">>, {404, <<"No task has this id">>}}, {<<"{\"id\": 8}">>, {422, <<"\"id\" must be text">>}},
            {<<"{\"id\": \"7 \"}">>, {404, <<"No task has this id">>}}]],
        ?assertMatch({422, _}, refusal(raw(C, <<"schedules/run">>, <<"{\"id\": [7]}">>))),
        ?assertMatch({400, _}, refusal(raw(C, <<"schedules/run">>, <<"7">>))),
        ?assertEqual(405, maps:get(status, get(C, <<"schedules/run">>)))
    end).

%% ---------------------------------------------------------------------------------------------
%% Cron expressions

cron_test() ->
    At = fun(Text) -> calendar:rfc3339_to_system_time(Text) end,
    Next = fun(E, From) ->
        case lyn_schedule:next_run(E, At(From)) of undefined -> none; T -> calendar:system_time_to_rfc3339(T, [{offset, "Z"}]) end
    end,
    [?assertEqual({E, From, Want}, {E, From, Next(E, From)}) || {E, From, Want} <- [
        {<<"* * * * *">>, "2026-12-23T10:00:00Z", "2026-12-23T10:01:00Z"},
        {<<"* * * * *">>, "2026-12-23T10:00:59Z", "2026-12-23T10:01:00Z"},
        {<<"*/15 * * * *">>, "2026-12-23T10:59:00Z", "2026-12-23T11:00:00Z"},
        {<<"0 3 * * *">>, "2026-12-31T03:00:00Z", "2027-01-01T03:00:00Z"},
        {<<"30 3,5 * * *">>, "2026-12-31T03:30:00Z", "2026-12-31T05:30:00Z"},
        %% 7 is Sunday like 0; a day of the month and a weekday must both be so
        {<<"0 0 * * 7">>, "2026-12-23T00:00:00Z", "2026-12-27T00:00:00Z"}, {<<"0 0 * * 0">>, "2026-12-23T00:00:00Z", "2026-12-27T00:00:00Z"},
        {<<"0 0 * * 5-7">>, "2026-12-26T00:00:00Z", "2026-12-27T00:00:00Z"}, {<<"0 0 13 * 5">>, "2026-12-23T00:00:00Z", "2027-08-13T00:00:00Z"},
        {<<"0 0 29 2 *">>, "2026-12-23T00:00:00Z", "2028-02-29T00:00:00Z"}, {<<"0 0 31 2 *">>, "2026-12-23T00:00:00Z", none},
        {<<"@yearly">>, "2026-12-23T00:00:00Z", "2027-01-01T00:00:00Z"}, {<<"@annually">>, "2026-12-23T00:00:00Z", "2027-01-01T00:00:00Z"},
        {<<"@monthly">>, "2026-12-23T00:00:00Z", "2027-01-01T00:00:00Z"}, {<<"@weekly">>, "2026-12-23T00:00:00Z", "2026-12-27T00:00:00Z"},
        {<<"@daily">>, "2026-12-23T00:00:00Z", "2026-12-24T00:00:00Z"}, {<<"@midnight">>, "2026-12-23T00:00:00Z", "2026-12-24T00:00:00Z"},
        {<<"@hourly">>, "2026-12-23T00:00:00Z", "2026-12-23T01:00:00Z"}, {<<"@every_minute">>, "2026-12-23T00:00:00Z", "2026-12-23T00:01:00Z"},
        {<<" 5  4 * * * ">>, "2026-12-23T00:00:00Z", "2026-12-23T04:05:00Z"}, {"0 9 * * 1-5", "2026-12-25T09:00:00Z", "2026-12-28T09:00:00Z"},
        {<<"*/0 * * * *">>, "2026-12-23T00:00:00Z", none}, {<<"5/15 * * * *">>, "2026-12-23T00:06:00Z", "2026-12-23T00:20:00Z"}, {<<"nonsense">>, "2026-12-23T00:00:00Z", none}
    ]],
    %% The scheduler runs it in the minute that was announced, and in no other
    Sunday = {{2026, 12, 27}, {0, 0, 30}},
    [?assert(lyn_schedule:matches_cron(E, Sunday)) || E <- [<<"0 0 * * 7">>, <<"0 0 * * 0">>, <<"@weekly">>, <<"0 0 27 12 *">>]],
    [?assertNot(lyn_schedule:matches_cron(E, Sunday)) || E <- [<<"0 0 * * 1-6">>, <<"1 0 * * 7">>, <<"0 0 26 12 7">>, <<"0 0 * 11 *">>, <<"0 0 * * SUN">>, <<>>]],
    %% ...the first one in which it is due, looked for minute by minute
    From0 = At("2027-02-27T22:58:30Z"),
    [begin
         Search = fun Search(T) -> case lyn_schedule:matches_cron(E, calendar:system_time_to_universal_time(T, second)) of true -> T; false -> Search(T + 60) end end,
         ?assertEqual({E, Search((From0 div 60 + 1) * 60)}, {E, lyn_schedule:next_run(E, From0)})
     end || E <- [<<"* * * * *">>, <<"58,59 22 * * *">>, <<"7/20 */5 * * *">>, <<"0 0 1 * *">>, <<"30 12 * 3 1-3">>, <<"0 0 31 * *">>, <<"15 3 1-7 * 1">>, <<"@weekly">>]],
    %% What is wrong with one that never runs
    [?assertEqual({E, Why}, {E, lyn_schedule:problem(E)}) || {E, Why} <- [
        {<<"0 3 * *">>, <<"\"0 3 * *\" isn't a cron expression of five fields (minute, hour, day, month, weekday)">>},
        {<<"60 * * * *">>, <<"\"60\" is outside 0-59">>}, {<<"* * 0 * *">>, <<"\"0\" is outside 1-31">>}, {<<"* * * * 8">>, <<"\"8\" is outside 0-7">>},
        {<<"5-3 * * * *">>, <<"\"5-3\" ends before it starts">>}, {<<", * * * *">>, <<"\",\" names nothing">>},
        {<<"* * * MON *">>, <<"\"MON\" isn't a number, a range such as 1-12, * or */5">>}, {<<"*/15 * * * *">>, undefined}, {<<"*/0 * * * *">>, <<"\"/0\" is no step: the smallest is 1">>},
        {<<"70/5 * * * *">>, <<"\"70/5\" is outside 0-59">>}, {<<"5/15 * * * *">>, undefined}]].

%% One that can't be read, one that crashes and one that is killed: the others get their turn, and the caller goes on
one_bad_task_test() ->
    with_app(fun(C, _, _) ->
        Me = self(),
        [lyn_schedule:register(N, E, F, #{without_overlapping => false}) || {N, E, F} <- [
            {<<"a">>, <<"* * * * */x">>, fun() -> Me ! a end}, {<<"b">>, <<"* * * * *">>, fun() -> exit(self(), kill) end},
            {<<"c">>, <<"* * * * *">>, fun() -> error(<<"password=S3cret">>) end}, {<<"d">>, <<"* * * * *">>, fun() -> Me ! d end}]],
        ?assertMatch([{error, <<"a">>, {error, {invalid_schedule, _}}}, {error, <<"b">>, {exit, killed}}, {error, <<"c">>, {error, _}}, {ok, <<"d">>}], lyn_schedule:run_due()),
        ?assertEqual({d, none}, {receive d -> d after 0 -> none end, receive a -> a after 0 -> none end}),
        #{<<"tasks">> := [A, B, Cc, D]} = json(get(C, <<"schedules">>)),
        ?assertMatch({#{<<"problem">> := <<"\"*/x\" isn't", _/binary>>, <<"nextRun">> := null, <<"lastRun">> := null}, #{<<"lastRun">> := #{<<"status">> := <<"failed">>}},
                      #{<<"lastRun">> := #{<<"error">> := <<"error:", _/binary>>}}, #{<<"lastRun">> := #{<<"status">> := <<"ran">>}}}, {A, B, Cc, D}),
        ?assertEqual(nomatch, binary:match(lyn_json:encode(Cc), <<"S3cret">>)),
        %% In production nothing notes that a task runs, and nothing is said about it
        ?assertEqual(not_found, lyn_schedule:run_now(<<"nobody">>)),
        ?assertMatch({ran, _, null}, lyn_schedule:run_now(<<"d">>))
    end).

%% The scheduler's own loop: what is due runs once in its minute, and a task that fails doesn't end it
loop_test() ->
    with_app(fun(_, _, _) ->
        Me = self(),
        [lyn_schedule:register(N, E, F, #{without_overlapping => false}) || {N, E, F} <- [
            {<<"a">>, <<"every day">>, fun() -> Me ! a end}, {<<"b">>, <<"* * * * *">>, fun() -> error(on_purpose) end},
            {<<"c">>, <<"* * * * *">>, fun() -> Me ! {c, erlang:system_time(second) div 60} end}]],
        {Pid, Ref} = spawn_monitor(fun() -> lyn_schedule:work() end),
        try
            {c, Minute} = receive {c, _} = M -> M after 5000 -> none end,
            timer:sleep(300),
            ?assertEqual([], [Again || {messages, L} <- [process_info(self(), messages)], {c, Minute1} = Again <- L, Minute1 =:= Minute]),
            ?assert(is_process_alive(Pid)),
            ?assertEqual([], lyn_schedule:run_minute(Minute, Minute)),
            ?assertMatch([{error, <<"a">>, {error, {invalid_schedule, _}}}, {error, <<"b">>, _}, {ok, <<"c">>}], lyn_schedule:run_minute(Minute + 1, Minute))
        after
            exit(Pid, kill),
            receive {'DOWN', Ref, process, Pid, _} -> ok end
        end
    end).

%% A lock that ran out while its task went on belongs to the next run
locks_test() ->
    with_app(fun(_, _, Dir) ->
        {ok, _} = lyn_db:connect(filename:join(filename:dirname(Dir), "locks.sqlite")),
        Me = self(),
        lyn_schedule:register(<<"t">>, <<"* * * * *">>, fun() ->
            %% (the lock runs out, and another process takes it)
            _ = lyn_db:execute(<<"UPDATE lyn_schedule_locks SET expires_at = 9999999999">>),
            Me ! {again, lyn_schedule:run_now(<<"t">>)}
        end),
        ?assertMatch({ran, _, null}, lyn_schedule:run_now(<<"t">>)),
        ?assertEqual(skipped, receive {again, R} -> R after 0 -> none end),
        ?assertEqual([#{<<"expires_at">> => 9999999999}], lyn_db:query(<<"SELECT expires_at FROM lyn_schedule_locks">>)),
        ok = lyn_schedule:release_lock(<<"t">>, 9999999999),
        ?assertEqual([], lyn_db:query(<<"SELECT expires_at FROM lyn_schedule_locks">>)),
        %% The database is gone: that task failed, and nothing else happened
        ok = lyn_db:exec_raw(<<"DROP TABLE lyn_schedule_locks; CREATE VIEW lyn_schedule_locks AS SELECT 1 AS name">>),
        ?assertMatch({failed, null, <<_, _/binary>>}, lyn_schedule:run_now(<<"t">>)),
        ?assertMatch([{error, <<"t">>, {error, {sql_error, _, _, _}}}], lyn_schedule:run_due()),
        ?assertEqual(ok, lyn_schedule:release_lock(<<"t">>, 1)),
        lyn_db:close()
    end).

%% ---------------------------------------------------------------------------------------------
%% Events

live_send_test() ->
    with_app(fun(C, _, _) ->
        lyn_state:clear_global(live_channels),
        lyn_live:allow_channel(<<"orders:*">>, fun(_, _) -> true end),
        Send = fun(Channel, Payload) -> post(C, <<"live/send">>, #{<<"channel">> => Channel, <<"payload">> => Payload}) end,
        Newest = fun() -> #{<<"events">> := [E | _]} = json(get(C, <<"live">>)), E end,
        ?assertEqual(#{<<"ok">> => true, <<"registered">> => true}, json(Send(<<"orders:7">>, <<"{\"n\": 9007199254740993}">>))),
        %% Exact, as the page that follows it gets it
        ?assertMatch(#{<<"channel">> := <<"orders:7">>, <<"payload">> := <<"{\"n\":9007199254740993}">>, <<"event">> := null}, Newest()),
        #{<<"createdAt">> := Now} = Newest(),
        ?assert(abs(Now - erlang:system_time(second)) < 30),
        [begin
             ?assertMatch({P, #{status := 200}}, {P, Send(<<"orders:7">>, P)}),
             #{<<"payload">> := Shown} = Newest(),
             ?assertEqual({P, lyn_json:decode(P)}, {P, lyn_json:decode(Shown)})
         end || P <- [<<"\"</script><!--\"">>, <<"\"a\\u0000b\"">>, <<"\"🎉\""/utf8>>, <<"[]">>, <<"0">>, <<"false">>, <<"null">>, <<" {\"a\": [1.5, {}]} ">>]],
        %% Nothing at all is null
        ?assertMatch(#{status := 200}, Send(<<"orders:7">>, <<" ">>)),
        ?assertMatch(#{<<"payload">> := <<"null">>}, Newest()),
        ?assertMatch(#{status := 200}, post(C, <<"live/send">>, #{<<"channel">> => <<" orders:8 ">>})),
        ?assertMatch(#{<<"channel">> := <<"orders:8">>}, Newest()),
        %% A channel that nobody registered: sent, and said
        ?assertEqual(#{<<"ok">> => true, <<"registered">> => false}, json(Send(<<"nowhere">>, <<"1">>))),
        %% 9 KiB: shown in part, and never half a character
        ?assertMatch(#{status := 200}, Send(<<"orders:7">>, lyn_json:encode(binary:copy(<<"é"/utf8>>, 4608)))),
        #{<<"payload">> := Cut} = Newest(),
        ?assert(byte_size(Cut) =< 8192 + 3),
        ?assertEqual(<<"…"/utf8>>, binary:part(Cut, byte_size(Cut), -3)),
        %% 64 KiB go, one more byte doesn't
        Text = fun(N) -> <<"\"", (binary:copy(<<"x">>, N - 2))/binary, "\"">> end,
        ?assertMatch(#{status := 200}, Send(<<"orders:7">>, Text(65536))),
        ?assertEqual({422, <<"\"payload\" is longer than 64 KiB">>}, refusal(Send(<<"orders:7">>, Text(65537)))),
        %% Refused
        [?assertEqual({P, {422, <<"\"payload\" isn't valid JSON">>}}, {P, refusal(Send(<<"orders:7">>, P))})
         || P <- [<<"{">>, <<"{'a': 1}">>, <<"undefined">>, <<"1 2">>, <<"NaN">>, <<"[", (binary:copy(<<"[">>, 600))/binary, (binary:copy(<<"]">>, 600))/binary, "]">>]],
        ?assertEqual({422, <<"\"orders:*\" stands for many channels: write the name of one">>}, refusal(Send(<<"orders:*">>, <<"1">>))),
        [?assertEqual({B, {400, <<"A channel is required">>}}, {B, refusal(raw(C, <<"live/send">>, B))}) || B <- [<<"{}">>, <<"{\"channel\": \" \"}">>, <<"{\"channel\": null}">>]],
        [?assertMatch({B, {422, _}}, {B, refusal(raw(C, <<"live/send">>, B))}) || B <- [<<"{\"channel\": [\"a\"]}">>, <<"{\"channel\": \"a\", \"payload\": {\"a\": 1}}">>]],
        ?assertEqual(405, maps:get(status, get(C, <<"live/send">>))),
        %% Of 60 events the newest 50
        [Send(<<"orders:7">>, integer_to_binary(N)) || N <- lists:seq(1, 60)],
        #{<<"events">> := Events, <<"channels">> := Channels} = json(get(C, <<"live">>)),
        %% Each channel once, however many events it had: the app's own first
        Names = [N || #{<<"name">> := N} <- Channels],
        ?assertMatch([<<"orders:*">> | _], Names),
        ?assertEqual([<<"nowhere">>, <<"orders:7">>, <<"orders:8">>], [N || N <- lists:sort(Names), lists:member(N, [<<"orders:7">>, <<"orders:8">>, <<"nowhere">>])]),
        ?assertEqual([integer_to_binary(N) || N <- lists:seq(60, 11, -1)], [P || #{<<"payload">> := P} <- Events]),
        %% A value that JSON has no name for is shown as Erlang writes it
        lyn_live:publish(<<"orders:7">>, {a, make_ref()}),
        ?assertMatch(#{<<"payload">> := <<_, _/binary>>}, Newest()),
        lyn_state:clear_global(live_channels)
    end).

%% The features this port hasn't: as every action nobody knows
unknown_test() ->
    with_app(fun(C, _, _) ->
        [?assertEqual({A, {404, <<"Unknown studio endpoint">>}}, {A, refusal(get(C, A))}) || A <- [<<"workflows">>, <<"workflows/run?id=1">>, <<"traces">>, <<"traces/trace?id=1">>]],
        ?assertEqual({404, <<"Unknown studio endpoint">>}, refusal(post(C, <<"traces/clear">>, #{})))
    end).

%% Every new action, from elsewhere, from another site, and without the page's header
guards_test() ->
    with_app(fun(C, _, Dir) ->
        note(<<"stays">>),
        Reads = [<<"live">>, <<"schedules">>, <<"mail">>, <<"mail/message?id=1">>, <<"db/connections">>],
        Writes = [<<"live/send">>, <<"schedules/run">>, <<"mail/clear">>],
        Here = #{<<"host">> => <<"localhost">>, <<"x-lyn-studio">> => <<"1">>},
        Bad = [maps:remove(<<"x-lyn-studio">>, Here), Here#{<<"sec-fetch-site">> => <<"cross-site">>}, Here#{<<"origin">> => <<"http://other.example">>},
               Here#{<<"host">> => <<"other.example">>}, Here#{<<"x-forwarded-for">> => <<"203.0.113.9">>}, Here#{<<"forwarded">> => <<"for=203.0.113.9">>}],
        [?assertEqual({A, H, 403}, {A, H, maps:get(status, lyn_test:get(C, <<?API, A/binary>>, #{headers => H}))}) || A <- Reads, H <- Bad, maps:is_key(<<"x-lyn-studio">>, H)],
        [?assertEqual({A, H, 403}, {A, H, maps:get(status, lyn_test:post_json(C, <<?API, A/binary>>, #{}, #{headers => H}))}) || A <- Writes, H <- Bad],
        ?assertEqual(1, length(kept(Dir))),
        %% The guard of the app has the last word
        lyn_studio:configure(#{guard => fun(_) -> false end}),
        [?assertEqual({A, 403}, {A, maps:get(status, get(C, A))}) || A <- Reads],
        lyn_studio:configure(#{})
    end).
