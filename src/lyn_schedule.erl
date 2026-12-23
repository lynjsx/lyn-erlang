-module(lyn_schedule).

%% Cron Scheduler with full 5-field cron matching (UTC) and SQLite-backed cross-process overlap locks.
%%
%% Each task runs in a process of its own, one after the other: one that crashes, or is killed by something it started,
%% ends neither the others nor the loop.

-export([
    register/3, register/4,
    clear/0,
    tasks/0,
    matches_cron/2, problem/1, next_run/2,
    run_due/0, run_due/1, run_minute/2,
    run_now/1, run_now/2, release_lock/2,
    work/0
]).

-define(NS, schedule_tasks).
%% 29 February comes back within these
-define(DAYS, 4 * 366).

register(Name, CronExpr, Fun) ->
    register(Name, CronExpr, Fun, #{}).

%% Options: without_overlapping (true: not while it still runs, in any process), lock_ttl (seconds after which a lock
%% that nobody gave back is void), description (for Lyn Studio)
register(Name0, CronExpr0, Fun, Opts) when is_function(Fun, 0) ->
    Name = lyn_json:sanitize_utf8(to_bin(Name0)),
    Task = #{
        name => Name,
        cron => to_bin(CronExpr0),
        fun_ref => Fun,
        without_overlapping => maps:get(without_overlapping, Opts, true),
        lock_ttl => maps:get(lock_ttl, Opts, 300),
        description => case maps:get(description, Opts, undefined) of undefined -> undefined; D -> to_bin(D) end,
        order => erlang:unique_integer([monotonic])
    },
    lyn_state:put_global(?NS, Name, Task),
    ok.

clear() ->
    lyn_state:clear_global(?NS).

%% In the order they were registered
tasks() ->
    lists:sort(fun(#{order := A}, #{order := B}) -> A =< B end, [V || {_K, V} <- lyn_state:list_global(?NS)]).

%% What became of each task that is due, and of each whose expression can't be read
-spec run_due() -> [{ok, binary()} | {error, binary(), {atom(), term()}}].
run_due() ->
    run_due(calendar:universal_time()).

run_due(DateTime) ->
    lists:filtermap(
        fun(#{name := Name, cron := Expr} = Task) ->
            case parse(Expr) of
                {error, Why} -> {true, {error, Name, {error, {invalid_schedule, Why}}}};
                {ok, Fields} ->
                    due(Fields, DateTime) andalso
                    case run_task(Task, fun(_) -> ok end) of
                        skipped -> false;
                        {_Status, _Ms, _Error, Result} -> {true, Result}
                    end
            end
        end,
        tasks()
    ).

%% One task now, whatever its time, for Lyn Studio (lyn_run_now). It takes the same lock against overlapping.
-spec run_now(binary()) -> {ran | failed, number() | null, binary() | null} | skipped | not_found.
run_now(Name) -> run_now(Name, fun(_) -> ok end).

%% ...`Locked` is called with the lock before the task starts: for release_lock/2, when this process may not get there
-spec run_now(binary(), fun((integer()) -> term())) -> {ran | failed, number() | null, binary() | null} | skipped | not_found.
run_now(Name, Locked) ->
    case lyn_state:get_global(?NS, Name) of
        undefined -> not_found;
        Task ->
            case run_task(Task, Locked) of
                skipped -> skipped;
                {Status, Ms, Error, _} -> {Status, Ms, Error}
            end
    end.

run_task(#{without_overlapping := false} = Task, _) -> ended(Task, run(Task));
run_task(#{name := Name, lock_ttl := Ttl} = Task, Locked) ->
    try acquire_lock(Name, Ttl) of
        false -> skipped;
        Until ->
            Run = try _ = Locked(Until), run(Task) after release_lock(Name, Until) end,
            %% (whoever sees that it ended can start it again)
            ended(Task, Run)
    catch
        %% (the database is down: the other tasks still get their turn)
        error:Reason -> {failed, null, lyn_mask:reason(error, Reason), {error, Name, {error, Reason}}}
    end.

run(#{name := Name, fun_ref := Fun}) ->
    Mark = lyn_activity:run_started(lyn_activity:task_key(Name)),
    T0 = erlang:monotonic_time(microsecond),
    {Pid, Ref} = spawn_monitor(fun() ->
        exit({?MODULE, try lyn_db:ended(Fun), ok catch Class:Reason -> {Class, Reason} end})
    end),
    Ended = receive
        {'DOWN', Ref, process, Pid, {?MODULE, Result}} -> Result;
        {'DOWN', Ref, process, Pid, Why} -> {exit, Why}
    end,
    {Mark, round((erlang:monotonic_time(microsecond) - T0) / 10) / 100, Ended}.

ended(#{name := Name}, {Mark, Ms, Ended}) ->
    {Status, Error} = case Ended of
        ok -> {ran, null};
        {C, R} -> {failed, lyn_mask:reason(C, R)}
    end,
    lyn_activity:run_ended(Mark, {Status, Ms, Error}, [lyn_activity:task_key(N) || #{name := N} <- tasks()]),
    {Status, Ms, Error, case Ended of ok -> {ok, Name}; {_, _} -> {error, Name, Ended} end}.

work() ->
    io:format("[lyn-schedule] Running scheduler loop...~n"),
    [io:format(standard_error, "[lyn-schedule] ~ts never runs: ~ts~n", [N, Why]) || #{name := N, cron := C} <- tasks(), Why <- [problem(C)], Why =/= undefined],
    work_loop(undefined).

%% Once in each minute: the pause ends when the next one starts, however long the tasks took
work_loop(Last) ->
    Minute = erlang:system_time(second) div 60,
    [io:format(standard_error, "[lyn-schedule] ~ts failed: ~ts~n", [Name, lyn_mask:reason(C, R)])
     || {error, Name, {C, R}} <- run_minute(Minute, Last), not (is_tuple(R) andalso element(1, R) =:= invalid_schedule)],
    timer:sleep(max(20, (Minute + 1) * 60000 - erlang:system_time(millisecond))),
    work_loop(Minute).

%% (the clock may be a little behind the timer: never twice in the same minute)
run_minute(Minute, Minute) -> [];
run_minute(_, _) -> run_due().

%% ---------------------------------------------------------------------------------------------
%% Cron expressions: Min Hour Dom Month Dow, all in UTC. A day matches when the day of the month and the weekday both do.

matches_cron(Expr, DateTime) ->
    case parse(Expr) of
        {ok, Fields} -> due(Fields, DateTime);
        {error, _} -> false
    end.

due({Mins, Hours, _, _, _} = Fields, {Date, {H, Mi, _S}}) ->
    day_matches(Fields, Date) andalso lists:member(H, Hours) andalso lists:member(Mi, Mins).

day_matches({_, _, Doms, Months, Dows}, {Y, Mo, D}) ->
    lists:member(Mo, Months) andalso lists:member(D, Doms) andalso
        lists:member(calendar:day_of_the_week(Y, Mo, D) rem 7, Dows). %% 0 = Sun .. 6 = Sat

%% Why the scheduler never runs a task with this expression; `undefined` when it can read it
-spec problem(iodata() | atom()) -> binary() | undefined.
problem(Expr) ->
    case parse(Expr) of
        {ok, _} -> undefined;
        {error, Why} -> Why
    end.

%% The first minute after this one (Unix seconds) that the expression matches, or `undefined`: there is none within four
%% years, or it can't be read
-spec next_run(iodata() | atom(), integer()) -> integer() | undefined.
next_run(Expr, Now) ->
    case parse(Expr) of
        {error, _} -> undefined;
        {ok, {Mins, Hours, _, _, _} = Fields} ->
            From = (Now div 60 + 1) * 60,
            {Date, {H0, M0, _}} = calendar:system_time_to_universal_time(From, second),
            Times = [{H, M} || H <- Hours, M <- Mins],
            Later = [T || T <- Times, T >= {H0, M0}],
            Day0 = calendar:date_to_gregorian_days(Date),
            case Later =/= [] andalso day_matches(Fields, Date) of
                true -> unix(Date, hd(Later));
                false -> next_day(Fields, hd(Times), Day0 + 1, Day0 + ?DAYS)
            end
    end.

next_day(_, _, Day, Last) when Day > Last -> undefined;
next_day(Fields, Time, Day, Last) ->
    Date = calendar:gregorian_days_to_date(Day),
    case day_matches(Fields, Date) of
        true -> unix(Date, Time);
        false -> next_day(Fields, Time, Day + 1, Last)
    end.

unix(Date, {H, M}) ->
    calendar:datetime_to_gregorian_seconds({Date, {H, M, 0}}) - calendar:datetime_to_gregorian_seconds({{1970, 1, 1}, {0, 0, 0}}).

parse(Expr0) ->
    Text = lyn_bytes:trim(to_bin(Expr0)),
    try
        case re:split(expand_alias(Text), <<"\\s+">>) of
            [Min, Hour, Dom, Month, Dow] ->
                {ok, {field(Min, 0, 59), field(Hour, 0, 23), field(Dom, 1, 31), field(Month, 1, 12),
                      %% (7 is Sunday too)
                      lists:usort([D rem 7 || D <- field(Dow, 0, 7)])}};
            _ -> throw(["\"", Text, "\" isn't a cron expression of five fields (minute, hour, day, month, weekday)"])
        end
    catch throw:Why -> {error, lyn_mask:message(Why)}
    end.

expand_alias(<<"@yearly">>) -> <<"0 0 1 1 *">>;
expand_alias(<<"@annually">>) -> <<"0 0 1 1 *">>;
expand_alias(<<"@monthly">>) -> <<"0 0 1 * *">>;
expand_alias(<<"@weekly">>) -> <<"0 0 * * 0">>;
expand_alias(<<"@daily">>) -> <<"0 0 * * *">>;
expand_alias(<<"@midnight">>) -> <<"0 0 * * *">>;
expand_alias(<<"@hourly">>) -> <<"0 * * * *">>;
expand_alias(<<"@every_minute">>) -> <<"* * * * *">>;
expand_alias(E) -> E.

%% The numbers that a field names, in order
field(Field, Min, Max) ->
    case binary:split(Field, <<",">>, [global, trim_all]) of
        [] -> throw(["\"", Field, "\" names nothing"]);
        Parts -> lists:usort(lists:append([part(P, Min, Max) || P <- Parts]))
    end.

part(Part, Min, Max) ->
    case re:run(Part, <<"^(?:(\\*)|(\\d{1,4})(?:-(\\d{1,4}))?)(?:/(\\d{1,4}))?$">>, [{capture, [1, 2, 3, 4], binary}]) of
        {match, [<<"*">>, _, _, Step]} -> lists:seq(Min, Max, step(Step));
        {match, [_, From, To, Step]} ->
            A = binary_to_integer(From),
            %% (5/15: from 5 on)
            B = case {To, Step} of {<<>>, <<>>} -> A; {<<>>, _} -> Max; _ -> binary_to_integer(To) end,
            (A >= Min andalso A =< Max andalso B =< Max) orelse throw(["\"", Part, "\" is outside ", integer_to_binary(Min), "-", integer_to_binary(Max)]),
            A =< B orelse throw(["\"", Part, "\" ends before it starts"]),
            lists:seq(A, B, step(Step));
        nomatch -> throw(["\"", Part, "\" isn't a number, a range such as ", integer_to_binary(Min), "-", integer_to_binary(Max), ", * or */5"])
    end.

step(<<>>) -> 1;
step(Digits) ->
    case binary_to_integer(Digits) of
        0 -> throw(["\"/", Digits, "\" is no step: the smallest is 1"]);
        N -> N
    end.

%% ---------------------------------------------------------------------------------------------
%% The lock against overlapping: a row with the time it is void. That time is also whose it is.

ensure_lock_table() ->
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS lyn_schedule_locks ("
          "name TEXT PRIMARY KEY, "
          "expires_at INTEGER NOT NULL);">>
    ).

acquire_lock(Name, Ttl) ->
    ensure_lock_table(),
    Now = erlang:system_time(second),
    lyn_db:transaction(fun() ->
        lyn_db:execute(<<"DELETE FROM lyn_schedule_locks WHERE expires_at < ?">>, [Now]),
        case lyn_db:query_one(<<"SELECT name FROM lyn_schedule_locks WHERE name = ?">>, [Name]) of
            undefined ->
                lyn_db:execute(<<"INSERT INTO lyn_schedule_locks (name, expires_at) VALUES (?, ?)">>, [Name, Now + Ttl]),
                Now + Ttl;
            _ ->
                false
        end
    end).

%% (a run that took longer than its lock mustn't give back the lock of the next one)
release_lock(Name, Until) ->
    try lyn_db:execute(<<"DELETE FROM lyn_schedule_locks WHERE name = ? AND expires_at = ?">>, [Name, Until]), ok
    catch error:_ -> ok
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
