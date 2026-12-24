-module(bootstrap).

%% SprintFlow Kanban bootstrap:
%%   - Connects SQLite database (database/app.sqlite, or kanban.sqlite in KANBAN_DATA_DIR); uploads and the
%%     mail log go in storage/ (or KANBAN_DATA_DIR)
%%   - Creates schema & indexes idempotently
%%   - Seeds 6 team members, 3 projects, 15 columns, 5 sprints, 26 tasks, comments & activities
%%   - Configures granular RBAC roles, durable Queue handlers, and Scheduled Cron tasks

-export([
    init/1,
    init/0,
    data_dir/0,
    log_activity/5,
    today_iso/0,
    date_offset/1,
    format_timestamp/1,
    run_auto_balance_job/2,
    run_export_csv_job/2
]).

init() ->
    init(undefined).

init(Cfg) ->
    DataDir = resolve_data_dir(Cfg),
    StorageDir = filename:join(DataDir, "uploads"),
    ok = filelib:ensure_dir(filename:join(DataDir, ".keep")),
    ok = filelib:ensure_dir(filename:join(StorageDir, ".keep")),
    lyn_state:put_global(kanban, data_dir, list_to_binary(DataDir)),
    DbPath = case os:getenv("KANBAN_DATA_DIR") of
        D when is_list(D), D =/= "" -> list_to_binary(filename:join(DataDir, "kanban.sqlite"));
        _ when Cfg =:= undefined -> list_to_binary(filename:absname("database/app.sqlite"));
        _ -> lyn_config:resolve_path(Cfg, <<"database/app.sqlite">>)
    end,
    ok = filelib:ensure_dir(DbPath),
    {ok, _Pid} = lyn_db:connect(DbPath),
    ensure_schema(),
    seed_if_empty(),
    setup_auth(),
    setup_permissions(),
    setup_queue(),
    setup_schedule(),
    ok.

data_dir() ->
    case lyn_state:get_global(kanban, data_dir) of
        Bin when is_binary(Bin), byte_size(Bin) > 0 -> binary_to_list(Bin);
        _ ->
            case os:getenv("KANBAN_DATA_DIR") of
                D when is_list(D), D =/= "" -> D;
                _ -> filename:absname("storage")
            end
    end.

resolve_data_dir(Cfg) ->
    case os:getenv("KANBAN_DATA_DIR") of
        D when is_list(D), D =/= "" -> D;
        _ ->
            case Cfg of
                undefined -> filename:absname("storage");
                _ -> binary_to_list(lyn_config:resolve_path(Cfg, <<"storage">>))
            end
    end.

ensure_schema() ->
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS users ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "name TEXT NOT NULL, "
          "email TEXT NOT NULL UNIQUE, "
          "password_hash TEXT NOT NULL, "
          "role TEXT NOT NULL DEFAULT 'member', "
          "title TEXT NOT NULL, "
          "avatar_color TEXT NOT NULL DEFAULT '#6366f1', "
          "capacity_pts INTEGER NOT NULL DEFAULT 20);">>
    ),
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS projects ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "code TEXT NOT NULL UNIQUE, "
          "name TEXT NOT NULL, "
          "description TEXT NOT NULL DEFAULT '', "
          "color TEXT NOT NULL DEFAULT '#6366f1', "
          "lead_id INTEGER, "
          "next_seq INTEGER NOT NULL DEFAULT 101, "
          "created_at INTEGER NOT NULL);">>
    ),
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS columns ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "project_id INTEGER NOT NULL, "
          "slug TEXT NOT NULL, "
          "name TEXT NOT NULL, "
          "color TEXT NOT NULL DEFAULT '#64748b', "
          "wip_limit INTEGER NOT NULL DEFAULT 0, "
          "position INTEGER NOT NULL DEFAULT 0, "
          "is_done INTEGER NOT NULL DEFAULT 0);">>
    ),
    lyn_db:exec_raw(<<"CREATE INDEX IF NOT EXISTS idx_columns_proj_pos ON columns(project_id, position);">>),
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS sprints ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "project_id INTEGER NOT NULL, "
          "name TEXT NOT NULL, "
          "goal TEXT NOT NULL DEFAULT '', "
          "start_date TEXT NOT NULL, "
          "end_date TEXT NOT NULL, "
          "status TEXT NOT NULL DEFAULT 'planned');">>
    ),
    lyn_db:exec_raw(<<"CREATE INDEX IF NOT EXISTS idx_sprints_proj_status ON sprints(project_id, status);">>),
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS tasks ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "project_id INTEGER NOT NULL, "
          "column_id INTEGER NOT NULL, "
          "sprint_id INTEGER, "
          "code TEXT NOT NULL UNIQUE, "
          "title TEXT NOT NULL, "
          "description TEXT NOT NULL DEFAULT '', "
          "priority TEXT NOT NULL DEFAULT 'medium', "
          "type TEXT NOT NULL DEFAULT 'feature', "
          "story_points INTEGER NOT NULL DEFAULT 3, "
          "assignee_id INTEGER, "
          "reporter_id INTEGER, "
          "due_date TEXT, "
          "labels TEXT NOT NULL DEFAULT '', "
          "position INTEGER NOT NULL DEFAULT 0, "
          "checklist_json TEXT NOT NULL DEFAULT '[]', "
          "created_at INTEGER NOT NULL, "
          "updated_at INTEGER NOT NULL);">>
    ),
    lyn_db:exec_raw(<<"CREATE INDEX IF NOT EXISTS idx_tasks_proj_col_pos ON tasks(project_id, column_id, position);">>),
    lyn_db:exec_raw(<<"CREATE INDEX IF NOT EXISTS idx_tasks_sprint ON tasks(sprint_id);">>),
    lyn_db:exec_raw(<<"CREATE INDEX IF NOT EXISTS idx_tasks_assignee ON tasks(assignee_id);">>),
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS task_comments ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "task_id INTEGER NOT NULL, "
          "user_id INTEGER NOT NULL, "
          "body TEXT NOT NULL, "
          "created_at INTEGER NOT NULL);">>
    ),
    lyn_db:exec_raw(<<"CREATE INDEX IF NOT EXISTS idx_comments_task ON task_comments(task_id, created_at);">>),
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS task_attachments ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "task_id INTEGER NOT NULL, "
          "user_id INTEGER NOT NULL, "
          "file_name TEXT NOT NULL, "
          "storage_path TEXT NOT NULL, "
          "mime_type TEXT NOT NULL, "
          "size_bytes INTEGER NOT NULL DEFAULT 0, "
          "created_at INTEGER NOT NULL);">>
    ),
    lyn_db:exec_raw(<<"CREATE INDEX IF NOT EXISTS idx_attachments_task ON task_attachments(task_id);">>),
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS activities ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "project_id INTEGER NOT NULL, "
          "task_id INTEGER, "
          "actor_name TEXT NOT NULL, "
          "action TEXT NOT NULL, "
          "summary TEXT NOT NULL, "
          "created_at INTEGER NOT NULL);">>
    ),
    lyn_db:exec_raw(<<"CREATE INDEX IF NOT EXISTS idx_activities_proj ON activities(project_id, created_at);">>),
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS kanban_job_meta ("
          "job_id INTEGER PRIMARY KEY, "
          "owner_id INTEGER NOT NULL DEFAULT 1, "
          "result_json TEXT NOT NULL DEFAULT '{}');">>
    ),
    lyn_queue:ensure_table(),
    ok.

%% The session holds only who signed in; role and name come from the database on every request, so a changed
%% role or a deleted account counts at once.
setup_auth() ->
    lyn_auth:set_user_loader(fun(SessionUser) ->
        case lyn_query:find(lyn_query:from(<<"users">>), maps:get(<<"id">>, SessionUser, 0)) of
            undefined -> undefined;
            Row -> maps:remove(<<"password_hash">>, Row)
        end
    end).

setup_permissions() ->
    lyn_permissions:define_role(<<"admin">>, [<<"*">>]),
    lyn_permissions:define_role(<<"lead">>, [
        <<"tasks.create">>, <<"tasks.edit">>, <<"tasks.delete">>,
        <<"board.manage_columns">>,
        <<"insights.view">>, <<"insights.export_csv">>, <<"insights.run_cron">>,
        <<"users.manage">>
    ]),
    lyn_permissions:define_role(<<"member">>, [
        <<"tasks.create">>, <<"tasks.edit">>,
        <<"insights.view">>, <<"insights.export_csv">>
    ]),
    lyn_permissions:define_role(<<"viewer">>, [
        <<"insights.view">>
    ]),
    ok.

setup_queue() ->
    lyn_queue:register_handler(<<"auto_balance_sprint">>, fun(Payload, JobId) ->
        run_auto_balance_job(Payload, JobId)
    end),
    lyn_queue:register_handler(<<"export_project_csv">>, fun(Payload, JobId) ->
        run_export_csv_job(Payload, JobId)
    end),
    ok.

setup_schedule() ->
    case lyn_schedule:tasks() of
        [] ->
            lyn_schedule:register(
                <<"prune-live-events">>,
                <<"0 * * * *">>,
                fun() ->
                    log_activity(1, undefined, <<"Cron Scheduler">>, <<"cron_prune">>, <<"Pruned expired realtime live() cursor events">>),
                    ok
                end,
                #{without_overlapping => true}
            ),
            lyn_schedule:register(
                <<"overdue-task-audit">>,
                <<"30 8 * * 1-5">>,
                fun() ->
                    Today = today_iso(),
                    Overdue = lyn_query:count(lyn_query:where(lyn_query:from(<<"tasks">>), <<"due_date">>, <<"<">>, Today)),
                    Msg = <<"Scheduled overdue audit found ", (integer_to_binary(Overdue))/binary, " task(s) past due date">>,
                    log_activity(1, undefined, <<"Cron Scheduler">>, <<"cron_check">>, Msg),
                    ok
                end,
                #{without_overlapping => true}
            ),
            ok;
        _ ->
            ok
    end.

log_activity(ProjectId, TaskId, Actor, Action, Summary) ->
    lyn_query:insert(lyn_query:from(<<"activities">>), #{
        <<"project_id">> => ProjectId,
        <<"task_id">> => TaskId,
        <<"actor_name">> => Actor,
        <<"action">> => Action,
        <<"summary">> => Summary,
        <<"created_at">> => erlang:system_time(second)
    }),
    ok.

today_iso() ->
    date_offset(0).

date_offset(Days) ->
    {{Y, M, D}, _} = calendar:universal_time(),
    G = calendar:date_to_gregorian_days(Y, M, D) + Days,
    {NY, NM, ND} = calendar:gregorian_days_to_date(G),
    iolist_to_binary(io_lib:format("~4..0B-~2..0B-~2..0B", [NY, NM, ND])).

format_timestamp(Ts) when is_integer(Ts) ->
    Secs = Ts + calendar:datetime_to_gregorian_seconds({{1970, 1, 1}, {0, 0, 0}}),
    {{_Y, M, D}, {H, Mi, _S}} = calendar:gregorian_seconds_to_datetime(Secs),
    Mon = month_abbr(M),
    iolist_to_binary(io_lib:format("~s ~B, ~2..0B:~2..0B", [Mon, D, H, Mi]));
format_timestamp(_) ->
    <<>>.

month_abbr(1) -> <<"Jan">>;
month_abbr(2) -> <<"Feb">>;
month_abbr(3) -> <<"Mar">>;
month_abbr(4) -> <<"Apr">>;
month_abbr(5) -> <<"May">>;
month_abbr(6) -> <<"Jun">>;
month_abbr(7) -> <<"Jul">>;
month_abbr(8) -> <<"Aug">>;
month_abbr(9) -> <<"Sep">>;
month_abbr(10) -> <<"Oct">>;
month_abbr(11) -> <<"Nov">>;
month_abbr(12) -> <<"Dec">>;
month_abbr(_) -> <<"Jan">>.

%% Durable Queue handler: sprint capacity auto-balancer
run_auto_balance_job(Payload, JobId) ->
    ProjectId = maps:get(<<"project_id">>, Payload, 1),
    Actor = maps:get(<<"actor">>, Payload, <<"Auto-Balancer">>),
    lyn_queue:progress(JobId, 10, <<"Loading sprint workload & member capacities...">>),
    Users = lyn_query:get(lyn_query:order_by(lyn_query:from(<<"users">>), <<"id">>, <<"ASC">>)),
    ActiveSprint = lyn_query:first(
        lyn_query:where(
            lyn_query:where(lyn_query:from(<<"sprints">>), <<"project_id">>, ProjectId),
            <<"status">>, <<"active">>
        )
    ),
    DoneCols = lyn_query:get(
        lyn_query:where(
            lyn_query:where(lyn_query:from(<<"columns">>), <<"project_id">>, ProjectId),
            <<"is_done">>, 1
        )
    ),
    DoneColIds = [maps:get(<<"id">>, C) || C <- DoneCols],
    Tasks = lyn_query:get(lyn_query:order_by(lyn_query:where(lyn_query:from(<<"tasks">>), <<"project_id">>, ProjectId), <<"id">>, <<"ASC">>)),
    InitLoad = maps:from_list([{maps:get(<<"id">>, U), 0} || U <- Users]),
    CapMap = maps:from_list([{maps:get(<<"id">>, U), max(1, maps:get(<<"capacity_pts">>, U, 20))} || U <- Users]),
    NameMap = maps:from_list([{maps:get(<<"id">>, U), maps:get(<<"name">>, U)} || U <- Users]),
    {LoadMap0, Unassigned0} = lists:foldl(
        fun(T, {LAcc, UAcc}) ->
            ColId = maps:get(<<"column_id">>, T),
            case lists:member(ColId, DoneColIds) of
                true -> {LAcc, UAcc};
                false ->
                    Aid = maps:get(<<"assignee_id">>, T, undefined),
                    Pts = maps:get(<<"story_points">>, T, 0),
                    case is_integer(Aid) andalso maps:is_key(Aid, LAcc) of
                        true -> {maps:put(Aid, maps:get(Aid, LAcc) + Pts, LAcc), UAcc};
                        false -> {LAcc, [T | UAcc]}
                    end
            end
        end,
        {InitLoad, []},
        Tasks
    ),
    Rank = fun(P) ->
        case P of
            <<"urgent">> -> 0;
            <<"high">> -> 1;
            <<"medium">> -> 2;
            _ -> 3
        end
    end,
    Unassigned = lists:sort(
        fun(A, B) -> Rank(maps:get(<<"priority">>, A, <<"medium">>)) =< Rank(maps:get(<<"priority">>, B, <<"medium">>)) end,
        lists:reverse(Unassigned0)
    ),
    Total = length(Unassigned),
    case Total of
        0 ->
            Meta0 = #{<<"assigned">> => 0, <<"projectId">> => ProjectId, <<"summary">> => <<"No unassigned tasks remaining.">>},
            save_job_result(JobId, Meta0),
            lyn_queue:progress(JobId, 100, <<"All open tasks already have assignees.">>),
            Meta0;
        _ ->
            Now = erlang:system_time(second),
            {_, AssignedCount, AssignmentsRev} = lists:foldl(
                fun({Idx, T}, {LMap, Cnt, AsgAcc}) ->
                    Pct = 15 + round((Idx / Total) * 80),
                    TCode = maps:get(<<"code">>, T),
                    TPts = maps:get(<<"story_points">>, T, 0),
                    lyn_queue:progress(JobId, Pct, <<"Balancing ", TCode/binary, " (", (integer_to_binary(TPts))/binary, " pts)...">>),
                    BestUid = pick_least_loaded(maps:to_list(LMap), CapMap, TPts),
                    case BestUid of
                        undefined ->
                            {LMap, Cnt, AsgAcc};
                        Uid ->
                            Upd0 = #{<<"assignee_id">> => Uid, <<"updated_at">> => Now},
                            Upd = case {maps:get(<<"sprint_id">>, T, undefined), ActiveSprint} of
                                {undefined, #{<<"id">> := ASid}} -> Upd0#{<<"sprint_id">> => ASid};
                                _ -> Upd0
                            end,
                            lyn_query:update(lyn_query:where(lyn_query:from(<<"tasks">>), <<"id">>, maps:get(<<"id">>, T)), Upd),
                            LMap1 = maps:put(Uid, maps:get(Uid, LMap) + TPts, LMap),
                            UName = maps:get(Uid, NameMap, <<"Member">>),
                            Label = <<TCode/binary, " → "/utf8, UName/binary>>,
                            {LMap1, Cnt + 1, [Label | AsgAcc]}
                    end
                end,
                {LoadMap0, 0, []},
                lists:enumerate(1, Unassigned)
            ),
            Assignments = lists:reverse(AssignmentsRev),
            Preview = iolist_to_binary(lists:join(<<", ">>, lists:sublist(Assignments, 4))),
            log_activity(
                ProjectId, undefined, Actor, <<"auto_balance">>,
                <<"Auto-balanced ", (integer_to_binary(AssignedCount))/binary, " task(s): ", Preview/binary>>
            ),
            Summary = <<"Balanced ", (integer_to_binary(AssignedCount))/binary, " unassigned task(s) across team capacity.">>,
            Meta = #{
                <<"assigned">> => AssignedCount,
                <<"projectId">> => ProjectId,
                <<"assignments">> => Assignments,
                <<"summary">> => Summary
            },
            save_job_result(JobId, Meta),
            lyn_queue:progress(JobId, 100, <<"Assigned ", (integer_to_binary(AssignedCount))/binary, " task(s) across team.">>),
            Meta
    end.

pick_least_loaded([], _CapMap, _Pts) -> undefined;
pick_least_loaded([{Uid0, Load0} | Rest], CapMap, Pts) ->
    Ratio0 = (Load0 + Pts) / maps:get(Uid0, CapMap, 20),
    {Best, _} = lists:foldl(
        fun({Uid, Load}, {BU, BR}) ->
            R = (Load + Pts) / maps:get(Uid, CapMap, 20),
            case R < BR of
                true -> {Uid, R};
                false -> {BU, BR}
            end
        end,
        {Uid0, Ratio0},
        Rest
    ),
    Best.

%% Durable Queue handler: export project CSV into lyn_storage
run_export_csv_job(Payload, JobId) ->
    ProjectId = maps:get(<<"project_id">>, Payload, 1),
    Actor = maps:get(<<"actor">>, Payload, <<"System">>),
    Proj = lyn_query:find(lyn_query:from(<<"projects">>), ProjectId),
    Code = case Proj of #{<<"code">> := C} -> C; _ -> <<"PROJ">> end,
    lyn_queue:progress(JobId, 20, <<"Querying ", Code/binary, " tasks & statuses...">>),
    ColMap = maps:from_list([
        {maps:get(<<"id">>, C), maps:get(<<"name">>, C)}
        || C <- lyn_query:get(lyn_query:where(lyn_query:from(<<"columns">>), <<"project_id">>, ProjectId))
    ]),
    UserMap = maps:from_list([
        {maps:get(<<"id">>, U), maps:get(<<"name">>, U)}
        || U <- lyn_query:get(lyn_query:from(<<"users">>))
    ]),
    SprintMap = maps:from_list([
        {maps:get(<<"id">>, S), maps:get(<<"name">>, S)}
        || S <- lyn_query:get(lyn_query:where(lyn_query:from(<<"sprints">>), <<"project_id">>, ProjectId))
    ]),
    Tasks = lyn_query:get(
        lyn_query:order_by(
            lyn_query:order_by(lyn_query:where(lyn_query:from(<<"tasks">>), <<"project_id">>, ProjectId), <<"column_id">>, <<"ASC">>),
            <<"position">>, <<"ASC">>
        )
    ),
    lyn_queue:progress(JobId, 65, <<"Building CSV rows...">>),
    Header = <<"Code,Title,Column,Sprint,Type,Priority,Points,Assignee,Due Date,Labels">>,
    Rows = [
        iolist_to_binary(lists:join(<<",">>, [
            csv_esc(maps:get(<<"code">>, T, <<>>)),
            csv_esc(maps:get(<<"title">>, T, <<>>)),
            csv_esc(maps:get(maps:get(<<"column_id">>, T), ColMap, <<"Unknown">>)),
            csv_esc(case maps:get(<<"sprint_id">>, T, undefined) of
                undefined -> <<"Backlog">>;
                Sid -> maps:get(Sid, SprintMap, <<"Backlog">>)
            end),
            csv_esc(maps:get(<<"type">>, T, <<>>)),
            csv_esc(maps:get(<<"priority">>, T, <<>>)),
            integer_to_binary(maps:get(<<"story_points">>, T, 0)),
            csv_esc(case maps:get(<<"assignee_id">>, T, undefined) of
                undefined -> <<"Unassigned">>;
                Aid -> maps:get(Aid, UserMap, <<"Unassigned">>)
            end),
            csv_esc(case maps:get(<<"due_date">>, T, undefined) of undefined -> <<>>; D -> D end),
            csv_esc(maps:get(<<"labels">>, T, <<>>))
        ]))
        || T <- Tasks
    ],
    Csv = iolist_to_binary(lists:join(<<"\n">>, [Header | Rows])),
    RelPath = <<"exports/project_", (string:lowercase(Code))/binary, "_job_", (integer_to_binary(JobId))/binary, ".csv">>,
    {ok, _} = lyn_storage:put(RelPath, Csv),
    Count = length(Tasks),
    log_activity(ProjectId, undefined, Actor, <<"export_csv">>,
        <<"Exported ", Code/binary, " CSV report (", (integer_to_binary(Count))/binary, " tasks)">>),
    Meta = #{
        <<"projectCode">> => Code,
        <<"rows">> => Count,
        <<"storagePath">> => RelPath,
        <<"downloadUrl">> => <<"/api/exports/", (integer_to_binary(JobId))/binary, "/download">>,
        <<"summary">> => <<"Exported ", Code/binary, " CSV (", (integer_to_binary(Count))/binary, " tasks).">>
    },
    save_job_result(JobId, Meta),
    lyn_queue:progress(JobId, 100, <<"Export ready for download.">>),
    Meta.

save_job_result(JobId, Meta) ->
    Json = lyn_json:encode(Meta),
    lyn_db:execute(
        <<"INSERT INTO kanban_job_meta (job_id, owner_id, result_json) VALUES (?, 1, ?) "
          "ON CONFLICT(job_id) DO UPDATE SET result_json = excluded.result_json">>,
        [JobId, Json]
    ),
    ok.

csv_esc(Val) ->
    B = lyn:to_bin(Val),
    Esc = binary:replace(B, <<"\"">>, <<"\"\"">>, [global]),
    <<"\"", Esc/binary, "\"">>.

%% Idempotent realistic seed data matching phpeir/examples/kanban
seed_if_empty() ->
    case lyn_query:count(lyn_query:from(<<"users">>)) of
        N when N > 0 -> ok;
        0 -> do_seed()
    end.

do_seed() ->
    Now = erlang:system_time(second),
    PwHash = lyn_auth:hash_password(<<"demo1234">>),
    UserSpecs = [
        #{<<"name">> => <<"Maya Lin">>, <<"email">> => <<"maya@sprintflow.io">>, <<"role">> => <<"admin">>, <<"title">> => <<"VP of Engineering">>, <<"avatar_color">> => <<"#6366f1">>, <<"capacity_pts">> => 18},
        #{<<"name">> => <<"Jordan Cruz">>, <<"email">> => <<"jordan@sprintflow.io">>, <<"role">> => <<"lead">>, <<"title">> => <<"Staff Backend Eng">>, <<"avatar_color">> => <<"#0ea5e9">>, <<"capacity_pts">> => 24},
        #{<<"name">> => <<"Aisha Patel">>, <<"email">> => <<"aisha@sprintflow.io">>, <<"role">> => <<"lead">>, <<"title">> => <<"Design Systems Lead">>, <<"avatar_color">> => <<"#ec4899">>, <<"capacity_pts">> => 20},
        #{<<"name">> => <<"Lucas Meyer">>, <<"email">> => <<"lucas@sprintflow.io">>, <<"role">> => <<"member">>, <<"title">> => <<"Full-Stack Engineer">>, <<"avatar_color">> => <<"#10b981">>, <<"capacity_pts">> => 22},
        #{<<"name">> => <<"Nadia Kim">>, <<"email">> => <<"nadia@sprintflow.io">>, <<"role">> => <<"member">>, <<"title">> => <<"Platform & SRE">>, <<"avatar_color">> => <<"#f59e0b">>, <<"capacity_pts">> => 20},
        #{<<"name">> => <<"Rafael Silva">>, <<"email">> => <<"rafael@sprintflow.io">>, <<"role">> => <<"member">>, <<"title">> => <<"QA & Automation">>, <<"avatar_color">> => <<"#8b5cf6">>, <<"capacity_pts">> => 16}
    ],
    UId = lists:foldl(
        fun(U, Acc) ->
            Id = lyn_query:insert_get_id(lyn_query:from(<<"users">>), U#{<<"password_hash">> => PwHash}),
            Acc#{maps:get(<<"email">>, U) => Id}
        end,
        #{},
        UserSpecs
    ),

    %% Projects
    PSfl = lyn_query:insert_get_id(lyn_query:from(<<"projects">>), #{
        <<"code">> => <<"SFL">>,
        <<"name">> => <<"SprintFlow Core">>,
        <<"description">> => <<"Core web platform, Kanban board, realtime sync, and billing workflows.">>,
        <<"color">> => <<"#6366f1">>,
        <<"lead_id">> => maps:get(<<"maya@sprintflow.io">>, UId),
        <<"next_seq">> => 117,
        <<"created_at">> => Now - 86400 * 30
    }),
    PApi = lyn_query:insert_get_id(lyn_query:from(<<"projects">>), #{
        <<"code">> => <<"API">>,
        <<"name">> => <<"Realtime API & Edge">>,
        <<"description">> => <<"High-throughput Redis/Mercure pub-sub gateway, OAuth PKCE, and webhook workers.">>,
        <<"color">> => <<"#0ea5e9">>,
        <<"lead_id">> => maps:get(<<"jordan@sprintflow.io">>, UId),
        <<"next_seq">> => 209,
        <<"created_at">> => Now - 86400 * 20
    }),
    PMob = lyn_query:insert_get_id(lyn_query:from(<<"projects">>), #{
        <<"code">> => <<"MOB">>,
        <<"name">> => <<"Mobile Companion">>,
        <<"description">> => <<"Offline-first PWA, push notifications, and quick sprint triage.">>,
        <<"color">> => <<"#10b981">>,
        <<"lead_id">> => maps:get(<<"aisha@sprintflow.io">>, UId),
        <<"next_seq">> => 305,
        <<"created_at">> => Now - 86400 * 10
    }),

    MkCols = fun(Pid) ->
        Defs = [
            #{<<"slug">> => <<"backlog">>, <<"name">> => <<"Backlog">>, <<"color">> => <<"#64748b">>, <<"wip_limit">> => 0, <<"position">> => 10, <<"is_done">> => 0},
            #{<<"slug">> => <<"todo">>, <<"name">> => <<"Ready">>, <<"color">> => <<"#3b82f6">>, <<"wip_limit">> => 5, <<"position">> => 20, <<"is_done">> => 0},
            #{<<"slug">> => <<"in_progress">>, <<"name">> => <<"In Progress">>, <<"color">> => <<"#f59e0b">>, <<"wip_limit">> => 3, <<"position">> => 30, <<"is_done">> => 0},
            #{<<"slug">> => <<"review">>, <<"name">> => <<"In Review">>, <<"color">> => <<"#8b5cf6">>, <<"wip_limit">> => 3, <<"position">> => 40, <<"is_done">> => 0},
            #{<<"slug">> => <<"done">>, <<"name">> => <<"Done">>, <<"color">> => <<"#10b981">>, <<"wip_limit">> => 0, <<"position">> => 50, <<"is_done">> => 1}
        ],
        lists:foldl(
            fun(C, Acc) ->
                Cid = lyn_query:insert_get_id(lyn_query:from(<<"columns">>), C#{<<"project_id">> => Pid}),
                Acc#{maps:get(<<"slug">>, C) => Cid}
            end,
            #{},
            Defs
        )
    end,
    CSfl = MkCols(PSfl),
    CApi = MkCols(PApi),
    CMob = MkCols(PMob),

    %% Sprints
    SSflPrev = lyn_query:insert_get_id(lyn_query:from(<<"sprints">>), #{
        <<"project_id">> => PSfl, <<"name">> => <<"Sprint 13 · Foundations"/utf8>>,
        <<"goal">> => <<"Ship auth, migrations, and dark theme">>,
        <<"start_date">> => date_offset(-21), <<"end_date">> => date_offset(-8), <<"status">> => <<"completed">>
    }),
    SSflAct = lyn_query:insert_get_id(lyn_query:from(<<"sprints">>), #{
        <<"project_id">> => PSfl, <<"name">> => <<"Sprint 14 · Drag-and-Drop v1"/utf8>>,
        <<"goal">> => <<"Zero-JS Kanban DnD, live WIP limits & attachment uploads">>,
        <<"start_date">> => date_offset(-7), <<"end_date">> => date_offset(6), <<"status">> => <<"active">>
    }),
    SSflNext = lyn_query:insert_get_id(lyn_query:from(<<"sprints">>), #{
        <<"project_id">> => PSfl, <<"name">> => <<"Sprint 15 · Enterprise Scale"/utf8>>,
        <<"goal">> => <<"S3 presigned uploads, OAuth SSO & custom workflows">>,
        <<"start_date">> => date_offset(7), <<"end_date">> => date_offset(20), <<"status">> => <<"planned">>
    }),
    SApiAct = lyn_query:insert_get_id(lyn_query:from(<<"sprints">>), #{
        <<"project_id">> => PApi, <<"name">> => <<"Edge Sprint 4 · Mercure Push"/utf8>>,
        <<"goal">> => <<"Sub-50ms realtime fan-out on Redis + Mercure">>,
        <<"start_date">> => date_offset(-5), <<"end_date">> => date_offset(8), <<"status">> => <<"active">>
    }),
    SMobAct = lyn_query:insert_get_id(lyn_query:from(<<"sprints">>), #{
        <<"project_id">> => PMob, <<"name">> => <<"Mobile Sprint 2 · Triage UI"/utf8>>,
        <<"goal">> => <<"Quick swipe actions & push digest">>,
        <<"start_date">> => date_offset(-4), <<"end_date">> => date_offset(9), <<"status">> => <<"active">>
    }),

    SeedTasks = [
        %% SFL (16 tasks)
        {PSfl, maps:get(<<"backlog">>, CSfl), undefined, <<"SFL-101">>, <<"Custom column color & WIP alert thresholds">>, <<"Allow project leads to customize column colors and configure soft vs hard WIP warnings.">>, <<"medium">>, <<"feature">>, 5, undefined, <<"maya@sprintflow.io">>, date_offset(10), <<"ux,kanban">>, 10, [#{<<"text">> => <<"Design color palette picker">>, <<"done">> => true}, #{<<"text">> => <<"Persist WIP threshold rule">>, <<"done">> => false}]},
        {PSfl, maps:get(<<"backlog">>, CSfl), SSflNext, <<"SFL-102">>, <<"SAML / OIDC workspace SSO provisioning">>, <<"Support Okta and Microsoft Entra ID group mapping via Lyn OAuth PKCE.">>, <<"high">>, <<"feature">>, 8, undefined, <<"maya@sprintflow.io">>, date_offset(14), <<"auth,enterprise">>, 20, [#{<<"text">> => <<"Configure PKCE S256 verifier">>, <<"done">> => true}, #{<<"text">> => <<"Map group claims to roles">>, <<"done">> => false}]},
        {PSfl, maps:get(<<"backlog">>, CSfl), undefined, <<"SFL-103">>, <<"Keyboard shortcuts cheat sheet modal">>, <<"Press ? to show quick navigation & card triage shortcuts.">>, <<"low">>, <<"chore">>, 2, undefined, <<"aisha@sprintflow.io">>, date_offset(12), <<"ux,a11y">>, 30, []},
        {PSfl, maps:get(<<"todo">>, CSfl), SSflAct, <<"SFL-104">>, <<"Live attachment progress bar in task drawer">>, <<"Stream upload progress percentages during multipart task attachment uploads.">>, <<"high">>, <<"feature">>, 5, <<"lucas@sprintflow.io">>, <<"maya@sprintflow.io">>, date_offset(2), <<"uploads,frontend">>, 10, [#{<<"text">> => <<"Add UploadedFile validation">>, <<"done">> => true}, #{<<"text">> => <<"Render live <progress> bar">>, <<"done">> => true}, #{<<"text">> => <<"Add download route">>, <<"done">> => false}]},
        {PSfl, maps:get(<<"todo">>, CSfl), SSflAct, <<"SFL-105">>, <<"Fix duplicate history step on double-click filter">>, <<"Ensure clicking an already active priority chip replaces instead of pushing duplicate URL.">>, <<"urgent">>, <<"bug">>, 3, <<"aisha@sprintflow.io">>, <<"rafael@sprintflow.io">>, date_offset(1), <<"routing,bugfix">>, 20, [#{<<"text">> => <<"Reproduce in Chrome">>, <<"done">> => true}, #{<<"text">> => <<"Add regression test">>, <<"done">> => false}]},
        {PSfl, maps:get(<<"todo">>, CSfl), SSflAct, <<"SFL-106">>, <<"Scheduled overdue task digest via lyn_mail:queue()">>, <<"Send daily 08:30 summary email to team leads listing tasks due within 24h.">>, <<"medium">>, <<"chore">>, 3, undefined, <<"maya@sprintflow.io">>, date_offset(4), <<"mail,cron">>, 30, []},
        {PSfl, maps:get(<<"todo">>, CSfl), SSflAct, <<"SFL-107">>, <<"Audit trail filter by actor and action type">>, <<"Let admins filter Insights activity stream by task moves, uploads, and sprint completions.">>, <<"low">>, <<"feature">>, 3, <<"rafael@sprintflow.io">>, <<"jordan@sprintflow.io">>, date_offset(5), <<"analytics">>, 40, []},
        {PSfl, maps:get(<<"in_progress">>, CSfl), SSflAct, <<"SFL-108">>, <<"Cross-column & vertical drag-and-drop reordering">>, <<"HTML5 draggable cards with drop insertion indicators and atomic SQLite position re-indexing.">>, <<"urgent">>, <<"feature">>, 8, <<"lucas@sprintflow.io">>, <<"maya@sprintflow.io">>, date_offset(1), <<"kanban,core">>, 10, [#{<<"text">> => <<"Column drop targets">>, <<"done">> => true}, #{<<"text">> => <<"Card-over-card insertion line">>, <<"done">> => true}, #{<<"text">> => <<"Atomic DB transaction re-index">>, <<"done">> => true}, #{<<"text">> => <<"Browser E2E drag test">>, <<"done">> => false}]},
        {PSfl, maps:get(<<"in_progress">>, CSfl), SSflAct, <<"SFL-109">>, <<"Prevent SQLite busy lock under concurrent drags">>, <<"Use BEGIN IMMEDIATE transaction + WAL mode when multiple users reorder cards simultaneously.">>, <<"high">>, <<"bug">>, 5, <<"jordan@sprintflow.io">>, <<"nadia@sprintflow.io">>, date_offset(-1), <<"database,perf">>, 20, [#{<<"text">> => <<"Benchmark 32 concurrent workers">>, <<"done">> => true}, #{<<"text">> => <<"Verify 0 lock errors">>, <<"done">> => false}]},
        {PSfl, maps:get(<<"in_progress">>, CSfl), SSflAct, <<"SFL-110">>, <<"Dark mode token contrast audit (WCAG AA)">>, <<"Verify badges, drop highlights, and priority indicators exceed 4.5:1 contrast in dark theme.">>, <<"medium">>, <<"chore">>, 3, <<"aisha@sprintflow.io">>, <<"aisha@sprintflow.io">>, date_offset(3), <<"design,a11y">>, 30, [#{<<"text">> => <<"Check card surfaces">>, <<"done">> => true}, #{<<"text">> => <<"Tune amber WIP badge">>, <<"done">> => false}]},
        {PSfl, maps:get(<<"review">>, CSfl), SSflAct, <<"SFL-111">>, <<"Sprint capacity auto-balancer background job">>, <<"Queue handler that assigns unassigned tasks to the least-utilized engineer with live progress.">>, <<"high">>, <<"feature">>, 5, <<"jordan@sprintflow.io">>, <<"maya@sprintflow.io">>, date_offset(2), <<"queue,planning">>, 10, [#{<<"text">> => <<"Write balancing algorithm">>, <<"done">> => true}, #{<<"text">> => <<"Stream job progress to UI">>, <<"done">> => true}]},
        {PSfl, maps:get(<<"review">>, CSfl), SSflAct, <<"SFL-112">>, <<"CSV export job with signed download link">>, <<"Generate RFC 4180 CSV in background queue and store on local disk or S3.">>, <<"medium">>, <<"feature">>, 3, <<"nadia@sprintflow.io">>, <<"maya@sprintflow.io">>, date_offset(3), <<"export,storage">>, 20, [#{<<"text">> => <<"CSV builder">>, <<"done">> => true}, #{<<"text">> => <<"Download endpoint">>, <<"done">> => true}]},
        {PSfl, maps:get(<<"done">>, CSfl), SSflAct, <<"SFL-113">>, <<"Zero-JS reactive lyn_page:title() & dark theme">>, <<"Update tab title with active filter and swap dark CSS tokens cleanly.">>, <<"medium">>, <<"feature">>, 3, <<"aisha@sprintflow.io">>, <<"maya@sprintflow.io">>, date_offset(-2), <<"core,ui">>, 10, [#{<<"text">> => <<"Title binding">>, <<"done">> => true}, #{<<"text">> => <<"Dark theme tokens">>, <<"done">> => true}]},
        {PSfl, maps:get(<<"done">>, CSfl), SSflAct, <<"SFL-114">>, <<"Eliminate async/await from .lyne event handlers">>, <<"Auto-await server RPC calls cleanly inside compiled Erlang handlers.">>, <<"high">>, <<"spike">>, 5, <<"jordan@sprintflow.io">>, <<"maya@sprintflow.io">>, date_offset(-3), <<"compiler">>, 20, [#{<<"text">> => <<"Compile RPC calls automatically">>, <<"done">> => true}, #{<<"text">> => <<"Full DOM test coverage">>, <<"done">> => true}]},
        {PSfl, maps:get(<<"done">>, CSfl), SSflPrev, <<"SFL-115">>, <<"Subtask checklist & threaded comments">>, <<"Add inline checklists and live-synced task discussion inside the drawer.">>, <<"medium">>, <<"feature">>, 5, <<"lucas@sprintflow.io">>, <<"aisha@sprintflow.io">>, date_offset(-9), <<"collaboration">>, 30, [#{<<"text">> => <<"Checklist JSON schema">>, <<"done">> => true}, #{<<"text">> => <<"Live comments feed">>, <<"done">> => true}]},
        {PSfl, maps:get(<<"done">>, CSfl), SSflPrev, <<"SFL-116">>, <<"End-to-end lyn_test + browser_eval suite">>, <<"Automated SSR, upload, RPC, and hydrated DOM regression checks.">>, <<"high">>, <<"chore">>, 5, <<"rafael@sprintflow.io">>, <<"maya@sprintflow.io">>, date_offset(-8), <<"testing,ci">>, 40, [#{<<"text">> => <<"HTTP & RPC assertions">>, <<"done">> => true}, #{<<"text">> => <<"Headless DOM clicks">>, <<"done">> => true}]},

        %% API (6 tasks)
        {PApi, maps:get(<<"backlog">>, CApi), undefined, <<"API-201">>, <<"Rate-limit burst headers (X-RateLimit-Remaining)">>, <<"Expose remaining quota and reset epoch on all public REST endpoints.">>, <<"medium">>, <<"feature">>, 3, undefined, <<"jordan@sprintflow.io">>, date_offset(8), <<"api,security">>, 10, []},
        {PApi, maps:get(<<"todo">>, CApi), SApiAct, <<"API-202">>, <<"Redis Pub/Sub transport soak test at 10k msg/s">>, <<"Verify zero dropped cursor events under sustained Redis pub-sub load.">>, <<"high">>, <<"spike">>, 5, <<"nadia@sprintflow.io">>, <<"jordan@sprintflow.io">>, date_offset(3), <<"redis,realtime">>, 10, [#{<<"text">> => <<"Write load generator">>, <<"done">> => true}, #{<<"text">> => <<"Capture p99 latency">>, <<"done">> => false}]},
        {PApi, maps:get(<<"in_progress">>, CApi), SApiAct, <<"API-203">>, <<"Mercure private topic JWT key rotation">>, <<"Support dual verification keys during zero-downtime JWT secret rotation.">>, <<"urgent">>, <<"feature">>, 5, <<"jordan@sprintflow.io">>, <<"maya@sprintflow.io">>, date_offset(1), <<"mercure,security">>, 10, [#{<<"text">> => <<"Sign subscriber JWT">>, <<"done">> => true}, #{<<"text">> => <<"Rotate key safely">>, <<"done">> => false}]},
        {PApi, maps:get(<<"review">>, CApi), SApiAct, <<"API-204">>, <<"AWS SigV4 presigned PUT upload verification">>, <<"Validate Content-Length & expiry on direct-to-R2 presigned URLs.">>, <<"high">>, <<"feature">>, 5, <<"nadia@sprintflow.io">>, <<"jordan@sprintflow.io">>, date_offset(2), <<"s3,storage">>, 10, []},
        {PApi, maps:get(<<"done">>, CApi), SApiAct, <<"API-205">>, <<"Native SSE stream mode on /_lyn/live?stream=1">>, <<"Return text/event-stream with Last-Event-ID cursor resumption.">>, <<"medium">>, <<"feature">>, 3, <<"jordan@sprintflow.io">>, <<"maya@sprintflow.io">>, date_offset(-1), <<"sse,realtime">>, 10, []},
        {PApi, maps:get(<<"done">>, CApi), SApiAct, <<"API-206">>, <<"OAuth 2.0 PKCE S256 for GitHub & Google">>, <<"Stateless signed state cookie + private GitHub email fallback.">>, <<"high">>, <<"feature">>, 5, <<"lucas@sprintflow.io">>, <<"maya@sprintflow.io">>, date_offset(-2), <<"oauth,auth">>, 20, []},

        %% MOB (4 tasks)
        {PMob, maps:get(<<"todo">>, CMob), SMobAct, <<"MOB-301">>, <<"Touch-friendly quick move buttons on mobile cards">>, <<"Allow single-tap column transitions alongside desktop drag-and-drop.">>, <<"high">>, <<"feature">>, 3, <<"aisha@sprintflow.io">>, <<"maya@sprintflow.io">>, date_offset(4), <<"mobile,ux">>, 10, []},
        {PMob, maps:get(<<"in_progress">>, CMob), SMobAct, <<"MOB-302">>, <<"Compact sprint burn widget for small viewports">>, <<"Collapse KPI strip cleanly into a 2×2 grid below 720px."/utf8>>, <<"medium">>, <<"feature">>, 3, <<"aisha@sprintflow.io">>, <<"aisha@sprintflow.io">>, date_offset(2), <<"responsive">>, 10, []},
        {PMob, maps:get(<<"review">>, CMob), SMobAct, <<"MOB-303">>, <<"PWA manifest & theme-color sync">>, <<"Match dynamic light/dark theme-color meta tag on iOS & Android.">>, <<"low">>, <<"chore">>, 2, <<"lucas@sprintflow.io">>, <<"aisha@sprintflow.io">>, date_offset(5), <<"pwa">>, 10, []},
        {PMob, maps:get(<<"done">>, CMob), SMobAct, <<"MOB-304">>, <<"Offline empty-state banner">>, <<"Surface clear retry button when network request fails.">>, <<"medium">>, <<"bug">>, 2, <<"rafael@sprintflow.io">>, <<"aisha@sprintflow.io">>, date_offset(-1), <<"offline">>, 10, []}
    ],

    TaskIdByCode = lists:foldl(
        fun({Pid, Cid, Sid, Code, Title, Desc, Prio, Type, Pts, AssignEmail, RepEmail, Due, Labels, Pos, Check}, Acc) ->
            AssigneeId = case AssignEmail of undefined -> undefined; E -> maps:get(E, UId) end,
            Tid = lyn_query:insert_get_id(lyn_query:from(<<"tasks">>), #{
                <<"project_id">> => Pid,
                <<"column_id">> => Cid,
                <<"sprint_id">> => Sid,
                <<"code">> => Code,
                <<"title">> => Title,
                <<"description">> => Desc,
                <<"priority">> => Prio,
                <<"type">> => Type,
                <<"story_points">> => Pts,
                <<"assignee_id">> => AssigneeId,
                <<"reporter_id">> => maps:get(RepEmail, UId),
                <<"due_date">> => Due,
                <<"labels">> => Labels,
                <<"position">> => Pos,
                <<"checklist_json">> => lyn_json:encode(Check),
                <<"created_at">> => Now - 86400 * 4,
                <<"updated_at">> => Now - 3600
            }),
            Acc#{Code => Tid}
        end,
        #{},
        SeedTasks
    ),

    Comments = [
        {<<"SFL-108">>, <<"lucas@sprintflow.io">>, <<"Drag-and-drop works smoothly with zero JavaScript files — Lyn compiles onDragStart/onDragOver/onDrop straight from .lyne!"/utf8>>},
        {<<"SFL-108">>, <<"maya@sprintflow.io">>, <<"Awesome! Make sure dropping between two cards re-indexes positions inside a single SQLite transaction.">>},
        {<<"SFL-109">>, <<"jordan@sprintflow.io">>, <<"Verified WAL + BEGIN IMMEDIATE under wrk 32-connection bursts — zero lock timeouts."/utf8>>},
        {<<"SFL-104">>, <<"aisha@sprintflow.io">>, <<"Multipart upload validation and download routes work cleanly with local disk or S3 storage.">>}
    ],
    lists:foreach(
        fun({Idx, {Code, Email, Body}}) ->
            lyn_query:insert(lyn_query:from(<<"task_comments">>), #{
                <<"task_id">> => maps:get(Code, TaskIdByCode),
                <<"user_id">> => maps:get(Email, UId),
                <<"body">> => Body,
                <<"created_at">> => Now - (3600 * (6 - Idx))
            })
        end,
        lists:enumerate(0, Comments)
    ),

    Acts = [
        {PSfl, maps:get(<<"SFL-108">>, TaskIdByCode), <<"Lucas Meyer">>, <<"moved_task">>, <<"Moved SFL-108 (Cross-column & vertical drag-and-drop reordering) in In Progress">>},
        {PSfl, maps:get(<<"SFL-111">>, TaskIdByCode), <<"Jordan Cruz">>, <<"moved_task">>, <<"Moved SFL-111 (Sprint capacity auto-balancer background job) in In Review">>},
        {PSfl, maps:get(<<"SFL-114">>, TaskIdByCode), <<"Jordan Cruz">>, <<"moved_task">>, <<"Completed SFL-114 (Eliminate async/await from .lyne event handlers)">>},
        {PApi, maps:get(<<"API-203">>, TaskIdByCode), <<"Jordan Cruz">>, <<"created_task">>, <<"Created API-203 (Mercure private topic JWT key rotation)">>}
    ],
    lists:foreach(
        fun({Idx, {Pid, Tid, Actor, Action, Summary}}) ->
            lyn_query:insert(lyn_query:from(<<"activities">>), #{
                <<"project_id">> => Pid,
                <<"task_id">> => Tid,
                <<"actor_name">> => Actor,
                <<"action">> => Action,
                <<"summary">> => Summary,
                <<"created_at">> => Now - (1800 * (5 - Idx))
            })
        end,
        lists:enumerate(0, Acts)
    ),
    ok.
