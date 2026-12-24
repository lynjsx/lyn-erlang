#!/usr/bin/env escript
%% Line coverage of the library, after `rebar3 eunit --cover` (for development and CI; the app never uses it):
%%
%%   rebar3 eunit --cover && escript scripts/coverage.escript
%%
%% Prints each module's covered lines and the total, and fails when the total, or a module that Studio and the
%% Admin Console are made of, that decides who may do what, or that keeps the data, is below its minimum. The minimums
%% are just under what the tests reach now: raise them when tests are added, never lower them to let a change through.

-mode(compile).

-define(TOTAL_MIN, 93.0).
-define(MODULE_MIN, [
    %% Studio, the Admin Console, their guards and what they show
    {lyn_admin, 99.5}, {lyn_studio, 99.7}, {lyn_config, 98.0}, {lyn_ui_kit, 98.5}, {lyn_crud, 99.5}, {lyn_rbac, 99.5},
    {lyn_devguard, 99.5}, {lyn_sql_guard, 99.5}, {lyn_sql_columns, 99.5}, {lyn_profiler, 99.5}, {lyn_redact, 98.0}, {lyn_mask, 95.5}, {lyn_port_info, 93.5}, {lyn_dev_json, 99.5},
    {lyn_activity, 92.0}, {lyn_schedule, 98.5}, {lyn_mail, 96.5}, {lyn_graph, 91.0}, {lyn_cowboy, 99.5},
    %% (these two start another Erlang, where nothing is measured: its side is tested by what it answers)
    {lyn_remote_demo, 84.0}, {lyn_run_now, 80.0}, {lyn_temp, 99.5},
    %% What an error says, and where
    {lyn_error_page, 99.5}, {lyn_lines, 98.0}, {lyn_source_file, 99.5}, {lyn_router, 96.0},
    %% Who may do what, and what comes from outside
    {lyn_auth, 97.0}, {lyn_permissions, 98.0}, {lyn_guard, 99.5}, {lyn_origin, 95.0}, {lyn_request, 95.5}, {lyn_response, 99.5},
    {lyn_rpc_error, 99.5}, {lyn_validation, 98.0}, {lyn_storage, 93.0}, {lyn_uploaded_file, 99.5}, {lyn_oauth, 98.5}, {lyn_outbound, 94.0},
    {lyn_rate_limit, 93.0}, {lyn_http_app, 92.0}, {lyn_http_server, 92.0}, {lyn_path, 94.5}, {lyn_bytes, 94.5}, {lyn_json, 99.5},
    %% The data
    {lyn_db, 99.0}, {lyn_sqlite_port, 93.0}, {lyn_migrator, 98.5}, {lyn_schema, 99.5}, {lyn_query, 99.0}, {lyn_queue, 96.0},
    {lyn_cache, 94.5}, {lyn_service, 90.0}, {lyn_live, 94.5}, {lyn_project, 90.5}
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
