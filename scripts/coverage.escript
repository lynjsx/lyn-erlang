#!/usr/bin/env escript
%% Line coverage of the library, after `rebar3 eunit --cover` (for development and CI; the app never uses it):
%%
%%   rebar3 eunit --cover && escript scripts/coverage.escript
%%
%% Prints each module's covered lines and the total, and fails when the total, or a module of Studio, the Admin
%% Console or the project's settings, is below its minimum. The minimums are just under what the tests reach now:
%% raise them when tests are added, never lower them to let a change through.

-mode(compile).

-define(TOTAL_MIN, 78.3).
-define(MODULE_MIN, [
    {lyn_admin, 99.5}, {lyn_studio, 99.5}, {lyn_config, 96.0}, {lyn_ui_kit, 97.5}, {lyn_crud, 99.5}, {lyn_rbac, 99.0},
    {lyn_devguard, 99.5}, {lyn_sql_guard, 99.5}, {lyn_profiler, 98.0}, {lyn_port_info, 93.5}, {lyn_cowboy, 99.5}
]).

main(_) ->
    Data = "_build/test/cover/eunit.coverdata",
    Ebin = "_build/test/lib/lyn/ebin",
    filelib:is_regular(Data) orelse fail("~s isn't there: run rebar3 eunit --cover first", [Data]),
    {ok, _} = cover:start(),
    true = code:add_patha(Ebin),
    ok = cover:import(Data),
    Mods = lists:sort([list_to_atom(filename:basename(F, ".beam")) || F <- filelib:wildcard(filename:join(Ebin, "lyn*.beam"))]),
    Measured = cover:imported_modules(),
    case [M || M <- Mods, not lists:member(M, Measured)] of
        [] -> ok;
        Missing -> fail("not measured: ~p", [Missing])
    end,
    Rows = [{M, lines(M)} || M <- Mods],
    [io:format("~-26s ~6.1f%  ~5b / ~b~n", [M, pct(C, T), C, T]) || {M, {C, T}} <- Rows],
    {C, T} = lists:foldl(fun({_, {C1, T1}}, {CA, TA}) -> {CA + C1, TA + T1} end, {0, 0}, Rows),
    Total = pct(C, T),
    io:format("~-26s ~6.1f%  ~5b / ~b~n", [total, Total, C, T]),
    Low = [io_lib:format("~s ~.1f% (minimum ~.1f%)", [M, pct(MC, MT), Min])
           || {M, Min} <- ?MODULE_MIN, {MC, MT} <- [proplists:get_value(M, Rows)], pct(MC, MT) < Min]
          ++ [io_lib:format("total ~.1f% (minimum ~.1f%)", [Total, ?TOTAL_MIN]) || Total < ?TOTAL_MIN],
    case Low of
        [] -> io:format("Coverage is at or above every minimum.~n");
        _ -> fail("coverage went down: ~s", [lists:join(", ", Low)])
    end.

%% {covered lines, lines}
lines(M) ->
    {ok, Lines} = cover:analyse(M, coverage, line),
    lists:foldl(fun({{_, L}, {Cov, _}}, {C, T}) when L > 0 -> {C + min(Cov, 1), T + 1};
                   (_, Acc) -> Acc
                end, {0, 0}, Lines).

pct(_, 0) -> 100.0;
pct(C, T) -> 100 * C / T.

fail(Format, Args) ->
    io:format(standard_error, "coverage: " ++ Format ++ "~n", Args),
    halt(1).
