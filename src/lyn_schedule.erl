-module(lyn_schedule).

%% Cron Scheduler with full 5-field cron matching and SQLite-backed cross-process overlap locks.

-export([
    register/3, register/4,
    clear/0,
    tasks/0,
    matches_cron/2,
    run_due/0, run_due/1,
    work/0
]).

-define(NS, schedule_tasks).

register(Name, CronExpr, Fun) ->
    register(Name, CronExpr, Fun, #{}).

register(Name0, CronExpr0, Fun, Opts) when is_function(Fun, 0) ->
    Name = to_bin(Name0),
    Task = #{
        name => Name,
        cron => to_bin(CronExpr0),
        fun_ref => Fun,
        without_overlapping => maps:get(without_overlapping, Opts, true),
        lock_ttl => maps:get(lock_ttl, Opts, 300)
    },
    lyn_state:put_global(?NS, Name, Task),
    ok.

clear() ->
    lyn_state:clear_global(?NS).

tasks() ->
    [V || {_K, V} <- lyn_state:list_global(?NS)].

run_due() ->
    run_due(calendar:universal_time()).

run_due(DateTime) ->
    ensure_lock_table(),
    lists:filtermap(
        fun(#{name := Name, cron := Expr, fun_ref := Fun, without_overlapping := NoOverlap, lock_ttl := Ttl}) ->
            case matches_cron(Expr, DateTime) of
                false -> false;
                true ->
                    case NoOverlap of
                        true ->
                            case acquire_lock(Name, Ttl) of
                                false -> false;
                                true ->
                                    try
                                        Fun(),
                                        {true, {ok, Name}}
                                    catch
                                        C:R -> {true, {error, Name, {C, R}}}
                                    after
                                        release_lock(Name)
                                    end
                            end;
                        false ->
                            Fun(),
                            {true, {ok, Name}}
                    end
            end
        end,
        tasks()
    ).

work() ->
    io:format("[lyn-schedule] Running scheduler loop...~n"),
    work_loop().

work_loop() ->
    _ = run_due(),
    timer:sleep(60000),
    work_loop().

%% 5-field cron matcher: Min Hour Dom Month Dow
matches_cron(Expr0, {{Y, Mo, D}, {H, Mi, _S}}) ->
    Expr = expand_alias(string:trim(to_bin(Expr0))),
    case re:split(Expr, <<"\\s+">>) of
        [FMin, FHour, FDom, FMon, FDow] ->
            Dow = calendar:day_of_the_week(Y, Mo, D) rem 7, %% 0 = Sun .. 6 = Sat
            field_matches(FMin, Mi, 0, 59) andalso
            field_matches(FHour, H, 0, 23) andalso
            field_matches(FDom, D, 1, 31) andalso
            field_matches(FMon, Mo, 1, 12) andalso
            field_matches(FDow, Dow, 0, 6);
        _ ->
            false
    end.

expand_alias(<<"@yearly">>) -> <<"0 0 1 1 *">>;
expand_alias(<<"@annually">>) -> <<"0 0 1 1 *">>;
expand_alias(<<"@monthly">>) -> <<"0 0 1 * *">>;
expand_alias(<<"@weekly">>) -> <<"0 0 * * 0">>;
expand_alias(<<"@daily">>) -> <<"0 0 * * *">>;
expand_alias(<<"@hourly">>) -> <<"0 * * * *">>;
expand_alias(<<"@every_minute">>) -> <<"* * * * *">>;
expand_alias(E) -> E.

field_matches(Field, Val, Min, Max) ->
    Parts = binary:split(Field, <<",">>, [global, trim_all]),
    lists:any(fun(P) -> part_matches(P, Val, Min, Max) end, Parts).

part_matches(<<"*">>, _Val, _Min, _Max) -> true;
part_matches(Part, Val, Min, Max) ->
    case binary:split(Part, <<"/">>) of
        [RangePart, StepBin] ->
            Step = max(1, binary_to_integer(StepBin)),
            case range_bounds(RangePart, Min, Max) of
                {Lo, Hi} -> Val >= Lo andalso Val =< Hi andalso ((Val - Lo) rem Step =:= 0);
                error -> false
            end;
        [RangePart] ->
            case range_bounds(RangePart, Min, Max) of
                {Lo, Hi} -> Val >= Lo andalso Val =< Hi;
                error -> false
            end
    end.

range_bounds(<<"*">>, Min, Max) -> {Min, Max};
range_bounds(Part, _Min, _Max) ->
    case binary:split(Part, <<"-">>) of
        [A, B] ->
            try {binary_to_integer(A), binary_to_integer(B)} catch _:_ -> error end;
        [A] ->
            try N = binary_to_integer(A), {N, N} catch _:_ -> error end
    end.

ensure_lock_table() ->
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS lyn_schedule_locks ("
          "name TEXT PRIMARY KEY, "
          "expires_at INTEGER NOT NULL);">>
    ).

acquire_lock(Name, Ttl) ->
    Now = erlang:system_time(second),
    lyn_db:transaction(fun() ->
        lyn_db:execute(<<"DELETE FROM lyn_schedule_locks WHERE expires_at < ?">>, [Now]),
        case lyn_db:query_one(<<"SELECT name FROM lyn_schedule_locks WHERE name = ?">>, [Name]) of
            undefined ->
                lyn_db:execute(<<"INSERT INTO lyn_schedule_locks (name, expires_at) VALUES (?, ?)">>, [Name, Now + Ttl]),
                true;
            _ ->
                false
        end
    end).

release_lock(Name) ->
    lyn_db:execute(<<"DELETE FROM lyn_schedule_locks WHERE name = ?">>, [Name]),
    ok.

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
