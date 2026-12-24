-module(bootstrap).

%% Bootstrap + Core Domain Engine for ShiftGrid (Lyn Erlang Team Roster):
%%   - SQLite schema & idempotent demo seeder matching phpeir/examples/roster
%%   - Week calendar math & shift duration calculation (including overnight wrap-around)
%%   - Conflict detection (overlapping shifts, approved time-off, clopening rest < 10h, overtime)
%%   - Labor budget & 1.5x overtime cost calculation
%%   - Constraint-aware greedy Auto-Scheduler & Weekly Payroll CSV exporter via lyn_queue
%%   - Built-in holiday reference (US / PH / GB) + current-week safety day fallback

-export([
    init/0,
    init/1,
    export_dir/0,
    overtime_multiplier/0,
    min_rest_hours/0,
    today_iso/0,
    add_days/2,
    monday_of/0,
    monday_of/1,
    shift_week/2,
    week_days/1,
    week_range_label/1,
    time_to_mins/1,
    shift_interval/3,
    paid_hours/3,
    check_conflicts/6,
    audit/3,
    holidays_for/2,
    format_timestamp/1,
    record_job_meta/3,
    get_job_meta/1,
    run_auto_schedule_job/2,
    run_payroll_export_job/2,
    round_n/2,
    dot/0,
    times/0,
    to_int/1,
    to_float/1,
    to_bin/1
]).

-define(MIN_REST_HOURS, 10.0).
-define(OVERTIME_MULTIPLIER, 1.5).

overtime_multiplier() -> ?OVERTIME_MULTIPLIER.
min_rest_hours() -> ?MIN_REST_HOURS.
dot() -> <<" · "/utf8>>.
times() -> <<"×"/utf8>>.

init() ->
    init(undefined).

init(Cfg) ->
    DataDir = resolve_data_dir(Cfg),
    ok = filelib:ensure_dir(filename:join(DataDir, "x")),
    lyn_state:put_global(roster_cfg, data_dir, list_to_binary(DataDir)),
    DbPath = case os:getenv("ROSTER_DATA_DIR") of
        D when is_list(D), D =/= "" -> list_to_binary(filename:join(DataDir, "roster.sqlite"));
        _ when Cfg =:= undefined -> list_to_binary(filename:absname("database/app.sqlite"));
        _ -> lyn_config:resolve_path(Cfg, <<"database/app.sqlite">>)
    end,
    ok = filelib:ensure_dir(DbPath),
    {ok, _Pid} = lyn_db:connect(DbPath),
    ensure_schema(),
    lyn_queue:ensure_table(),
    seed_if_empty(),
    configure_auth(),
    configure_permissions(),
    register_queue_handlers(),
    ok.

resolve_data_dir(Cfg) ->
    case os:getenv("ROSTER_DATA_DIR") of
        Dir when is_list(Dir), Dir =/= "" ->
            Dir;
        _ ->
            case Cfg of
                undefined ->
                    filename:absname("storage");
                _ ->
                    binary_to_list(lyn_config:resolve_path(Cfg, <<"storage">>))
            end
    end.

export_dir() ->
    Base = case os:getenv("ROSTER_DATA_DIR") of
        Dir when is_list(Dir), Dir =/= "" ->
            Dir;
        _ ->
            case lyn_state:get_global(roster_cfg, data_dir) of
                B when is_binary(B), B =/= <<>> -> binary_to_list(B);
                _ -> filename:absname("storage")
            end
    end,
    filename:join(Base, "exports").

%% The session holds only who signed in; role and name come from the database on every request, so a changed
%% role or a switched-off account counts at once.
configure_auth() ->
    lyn_auth:set_user_loader(fun(SessionUser) ->
        case lyn_query:find(lyn_db:table(<<"employees">>), maps:get(<<"id">>, SessionUser, 0)) of
            #{<<"active">> := 1} = Row -> maps:remove(<<"password_hash">>, Row);
            _ -> undefined
        end
    end).

configure_permissions() ->
    lyn_permissions:define_role(<<"manager">>, [<<"manage_roster">>, <<"admin_staff">>, <<"*">>]),
    lyn_permissions:define_role(<<"lead">>, [<<"manage_roster">>]),
    lyn_permissions:define_role(<<"staff">>, [<<"claim_shift">>]),
    ok.

register_queue_handlers() ->
    lyn_queue:register_handler(<<"auto_schedule_week">>, fun bootstrap:run_auto_schedule_job/2),
    lyn_queue:register_handler(<<"export_payroll_csv">>, fun bootstrap:run_payroll_export_job/2),
    ok.

ensure_schema() ->
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS departments ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "code TEXT NOT NULL UNIQUE, "
          "name TEXT NOT NULL, "
          "color TEXT NOT NULL DEFAULT '#3b82f6', "
          "min_daily_staff INTEGER NOT NULL DEFAULT 2, "
          "weekly_budget REAL NOT NULL DEFAULT 4500.0);">>
    ),
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS employees ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "department_id INTEGER NOT NULL, "
          "name TEXT NOT NULL, "
          "email TEXT NOT NULL UNIQUE, "
          "password_hash TEXT NOT NULL, "
          "role TEXT NOT NULL DEFAULT 'staff', "
          "title TEXT NOT NULL, "
          "hourly_rate REAL NOT NULL DEFAULT 28.0, "
          "max_hours_week INTEGER NOT NULL DEFAULT 40, "
          "skills TEXT NOT NULL DEFAULT '', "
          "active INTEGER NOT NULL DEFAULT 1);">>
    ),
    lyn_db:exec_raw(
        <<"CREATE INDEX IF NOT EXISTS idx_employees_department_id ON employees(department_id);">>
    ),
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS shifts ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "employee_id INTEGER, "
          "department_id INTEGER NOT NULL, "
          "work_date TEXT NOT NULL, "
          "start_time TEXT NOT NULL, "
          "end_time TEXT NOT NULL, "
          "break_mins INTEGER NOT NULL DEFAULT 30, "
          "shift_type TEXT NOT NULL DEFAULT 'morning', "
          "status TEXT NOT NULL DEFAULT 'draft', "
          "notes TEXT NOT NULL DEFAULT '');">>
    ),
    lyn_db:exec_raw(
        <<"CREATE INDEX IF NOT EXISTS idx_shifts_work_date_dept ON shifts(work_date, department_id);">>
    ),
    lyn_db:exec_raw(
        <<"CREATE INDEX IF NOT EXISTS idx_shifts_emp_work_date ON shifts(employee_id, work_date);">>
    ),
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS swap_requests ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "shift_id INTEGER NOT NULL, "
          "requester_id INTEGER NOT NULL, "
          "target_employee_id INTEGER, "
          "reason TEXT NOT NULL DEFAULT '', "
          "status TEXT NOT NULL DEFAULT 'pending', "
          "reviewed_by TEXT, "
          "created_at INTEGER NOT NULL);">>
    ),
    lyn_db:exec_raw(
        <<"CREATE INDEX IF NOT EXISTS idx_swap_requests_status_created ON swap_requests(status, created_at);">>
    ),
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS time_off ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "employee_id INTEGER NOT NULL, "
          "start_date TEXT NOT NULL, "
          "end_date TEXT NOT NULL, "
          "type TEXT NOT NULL DEFAULT 'pto', "
          "reason TEXT NOT NULL DEFAULT '', "
          "status TEXT NOT NULL DEFAULT 'pending', "
          "reviewed_by TEXT, "
          "created_at INTEGER NOT NULL);">>
    ),
    lyn_db:exec_raw(
        <<"CREATE INDEX IF NOT EXISTS idx_time_off_emp_status ON time_off(employee_id, status);">>
    ),
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS audit_logs ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "actor_name TEXT NOT NULL, "
          "action TEXT NOT NULL, "
          "summary TEXT NOT NULL, "
          "created_at INTEGER NOT NULL);">>
    ),
    lyn_db:exec_raw(
        <<"CREATE INDEX IF NOT EXISTS idx_audit_logs_created ON audit_logs(created_at);">>
    ),
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS job_results ("
          "job_id INTEGER PRIMARY KEY, "
          "owner_id INTEGER NOT NULL, "
          "result_json TEXT NOT NULL DEFAULT '{}', "
          "updated_at INTEGER NOT NULL);">>
    ),
    ok.

%% ============================================================================
%% Date / Calendar & Shift Duration Math
%% ============================================================================

today_date() ->
    {Date, _Time} = calendar:local_time(),
    Date.

today_iso() ->
    format_date(today_date()).

parse_iso_date(Bin) when is_binary(Bin) ->
    case re:run(string:trim(Bin), <<"^(\\d{4})-(\\d{2})-(\\d{2})$">>, [{capture, [1, 2, 3], binary}]) of
        {match, [YB, MB, DB]} ->
            Y = binary_to_integer(YB),
            M = binary_to_integer(MB),
            D = binary_to_integer(DB),
            case calendar:valid_date({Y, M, D}) of
                true -> {ok, {Y, M, D}};
                false -> error
            end;
        _ ->
            error
    end;
parse_iso_date(_) ->
    error.

format_date({Y, M, D}) ->
    iolist_to_binary(io_lib:format("~4..0B-~2..0B-~2..0B", [Y, M, D])).

add_days(IsoBin, Delta) ->
    Date = case parse_iso_date(to_bin(IsoBin)) of
        {ok, D} -> D;
        error -> today_date()
    end,
    Days = calendar:date_to_gregorian_days(Date) + Delta,
    format_date(calendar:gregorian_days_to_date(Days)).

monday_of() ->
    monday_of(<<>>).

monday_of(DateBin) ->
    Date = case parse_iso_date(to_bin(DateBin)) of
        {ok, D} -> D;
        error -> today_date()
    end,
    Dow = calendar:day_of_the_week(Date), %% 1 (Mon) .. 7 (Sun)
    Days = calendar:date_to_gregorian_days(Date) - (Dow - 1),
    format_date(calendar:gregorian_days_to_date(Days)).

shift_week(Monday, DeltaWeeks) ->
    Mon = monday_of(Monday),
    add_days(Mon, DeltaWeeks * 7).

dow_short(1) -> <<"Mon">>;
dow_short(2) -> <<"Tue">>;
dow_short(3) -> <<"Wed">>;
dow_short(4) -> <<"Thu">>;
dow_short(5) -> <<"Fri">>;
dow_short(6) -> <<"Sat">>;
dow_short(7) -> <<"Sun">>.

month_short(1) -> <<"Jan">>;
month_short(2) -> <<"Feb">>;
month_short(3) -> <<"Mar">>;
month_short(4) -> <<"Apr">>;
month_short(5) -> <<"May">>;
month_short(6) -> <<"Jun">>;
month_short(7) -> <<"Jul">>;
month_short(8) -> <<"Aug">>;
month_short(9) -> <<"Sep">>;
month_short(10) -> <<"Oct">>;
month_short(11) -> <<"Nov">>;
month_short(12) -> <<"Dec">>.

week_days(Monday0) ->
    Mon = monday_of(Monday0),
    {ok, StartDate} = parse_iso_date(Mon),
    StartDays = calendar:date_to_gregorian_days(StartDate),
    Today = today_iso(),
    [
        begin
            Date = {_, M, D} = calendar:gregorian_days_to_date(StartDays + I),
            Iso = format_date(Date),
            DowNum = calendar:day_of_the_week(Date),
            Dow = dow_short(DowNum),
            Month = month_short(M),
            DayNum = integer_to_binary(D),
            #{
                <<"date">> => Iso,
                <<"dow">> => Dow,
                <<"dayNum">> => DayNum,
                <<"month">> => Month,
                <<"label">> => <<Dow/binary, ", ", Month/binary, " ", DayNum/binary>>,
                <<"isWeekend">> => DowNum >= 6,
                <<"isToday">> => Iso =:= Today
            }
        end
        || I <- lists:seq(0, 6)
    ].

week_range_label(Monday0) ->
    Mon = monday_of(Monday0),
    {ok, {SY, SM, SD}} = parse_iso_date(Mon),
    EndIso = add_days(Mon, 6),
    {ok, {EY, EM, ED}} = parse_iso_date(EndIso),
    SMName = month_short(SM),
    EMName = month_short(EM),
    SDBin = integer_to_binary(SD),
    EDBin = integer_to_binary(ED),
    EYBin = integer_to_binary(EY),
    Dash = <<" – "/utf8>>,
    case SY =:= EY andalso SM =:= EM of
        true ->
            <<SMName/binary, " ", SDBin/binary, Dash/binary, EDBin/binary, ", ", EYBin/binary>>;
        false ->
            <<SMName/binary, " ", SDBin/binary, Dash/binary, EMName/binary, " ", EDBin/binary, ", ", EYBin/binary>>
    end.

time_to_mins(Hhmm) ->
    Bin = string:trim(to_bin(Hhmm)),
    case re:run(Bin, <<"^(\\d{1,2}):(\\d{2})$">>, [{capture, [1, 2], binary}]) of
        {match, [HB, MB]} ->
            min(23, binary_to_integer(HB)) * 60 + min(59, binary_to_integer(MB));
        _ ->
            0
    end.

shift_interval(WorkDate, StartTime, EndTime) ->
    Date = case parse_iso_date(to_bin(WorkDate)) of
        {ok, D} -> D;
        error -> today_date()
    end,
    BaseMin = calendar:date_to_gregorian_days(Date) * 1440,
    SMin = time_to_mins(StartTime),
    EMin0 = time_to_mins(EndTime),
    EMin = case EMin0 =< SMin of
        true -> EMin0 + 1440;
        false -> EMin0
    end,
    {BaseMin + SMin, BaseMin + EMin}.

paid_hours(StartTime, EndTime, BreakMins) ->
    S = time_to_mins(StartTime),
    E0 = time_to_mins(EndTime),
    E = case E0 =< S of true -> E0 + 1440; false -> E0 end,
    Worked = max(0, (E - S) - max(0, to_int(BreakMins))),
    round_n(Worked / 60.0, 2).

format_timestamp(EpochSec) when is_integer(EpochSec) ->
    GregSecs = EpochSec + 62167219200,
    {{_, M, D}, {H, Min, _}} = calendar:universal_time_to_local_time(calendar:gregorian_seconds_to_datetime(GregSecs)),
    MName = month_short(M),
    iolist_to_binary(io_lib:format("~s ~B, ~2..0B:~2..0B", [MName, D, H, Min]));
format_timestamp(_) ->
    <<>>.

%% ============================================================================
%% Conflict & Compliance Engine
%% ============================================================================

check_conflicts(EmployeeId, WorkDate0, StartTime0, EndTime0, BreakMins0, IgnoreShiftId) ->
    WorkDate = to_bin(WorkDate0),
    StartTime = to_bin(StartTime0),
    EndTime = to_bin(EndTime0),
    BreakMins = to_int(BreakMins0),
    case lyn_query:first(lyn_query:where(lyn_db:table(<<"employees">>), <<"id">>, EmployeeId)) of
        undefined ->
            #{<<"hard">> => [<<"Employee not found.">>], <<"warnings">> => []};
        Emp ->
            EmpName = to_bin(maps:get(<<"name">>, Emp, <<"Staff">>)),
            Hard0 = case to_int(maps:get(<<"active">>, Emp, 1)) =/= 1 of
                true -> [<<EmpName/binary, " is marked inactive.">>];
                false -> []
            end,
            %% 1. Approved time-off check
            OffQ0 = lyn_db:table(<<"time_off">>),
            OffQ1 = lyn_query:where(OffQ0, <<"employee_id">>, EmployeeId),
            OffQ2 = lyn_query:where(OffQ1, <<"status">>, <<"approved">>),
            OffQ3 = lyn_query:where(OffQ2, <<"start_date">>, <<"<=">>, WorkDate),
            OffQ4 = lyn_query:where(OffQ3, <<"end_date">>, <<">=">>, WorkDate),
            Hard1 = case lyn_query:first(OffQ4) of
                undefined ->
                    Hard0;
                Off ->
                    TypeLabel = string:uppercase(to_bin(maps:get(<<"type">>, Off, <<"pto">>))),
                    SD = to_bin(maps:get(<<"start_date">>, Off, <<>>)),
                    ED = to_bin(maps:get(<<"end_date">>, Off, <<>>)),
                    Hard0 ++ [<<EmpName/binary, " has approved ", TypeLabel/binary, " (", SD/binary, " to ", ED/binary, ").">>]
            end,
            %% 2. Overlap + rest gap check across adjacent days [workDate - 1, workDate + 1]
            PrevDate = add_days(WorkDate, -1),
            NextDate = add_days(WorkDate, 1),
            {NewStart, NewEnd} = shift_interval(WorkDate, StartTime, EndTime),
            NearQ0 = lyn_db:table(<<"shifts">>),
            NearQ1 = lyn_query:where(NearQ0, <<"employee_id">>, EmployeeId),
            NearQ2 = lyn_query:where(NearQ1, <<"work_date">>, <<">=">>, PrevDate),
            NearQ3 = lyn_query:where(NearQ2, <<"work_date">>, <<"<=">>, NextDate),
            Nearby = lyn_query:get(NearQ3),
            Dash = <<"–"/utf8>>,
            {Hard2, Warnings0} = lists:foldl(
                fun(S, {HAcc, WAcc}) ->
                    SId = to_int(maps:get(<<"id">>, S, 0)),
                    case IgnoreShiftId =/= undefined andalso IgnoreShiftId > 0 andalso SId =:= IgnoreShiftId of
                        true ->
                            {HAcc, WAcc};
                        false ->
                            SWD = to_bin(maps:get(<<"work_date">>, S, <<>>)),
                            SST = to_bin(maps:get(<<"start_time">>, S, <<>>)),
                            SET = to_bin(maps:get(<<"end_time">>, S, <<>>)),
                            {SStart, SEnd} = shift_interval(SWD, SST, SET),
                            case NewStart < SEnd andalso SStart < NewEnd of
                                true ->
                                    Msg = <<"Overlaps existing shift on ", SWD/binary, " (", SST/binary, Dash/binary, SET/binary, ").">>,
                                    {HAcc ++ [Msg], WAcc};
                                false ->
                                    GapMins = case NewStart >= SEnd of
                                        true -> NewStart - SEnd;
                                        false -> SStart - NewEnd
                                    end,
                                    GapHours = round_n(GapMins / 60.0, 1),
                                    case GapHours < ?MIN_REST_HOURS of
                                        true ->
                                            GHBin = format_num(GapHours),
                                            WMsg = <<"Short turnaround (", GHBin/binary, "h rest vs 10h policy) near ", SWD/binary, " ", SST/binary, Dash/binary, SET/binary, ".">>,
                                            {HAcc, WAcc ++ [WMsg]};
                                        false ->
                                            {HAcc, WAcc}
                                    end
                            end
                    end
                end,
                {Hard1, []},
                Nearby
            ),
            %% 3. Weekly overtime check
            Monday = monday_of(WorkDate),
            Sunday = add_days(Monday, 6),
            WeekQ0 = lyn_db:table(<<"shifts">>),
            WeekQ1 = lyn_query:where(WeekQ0, <<"employee_id">>, EmployeeId),
            WeekQ2 = lyn_query:where(WeekQ1, <<"work_date">>, <<">=">>, Monday),
            WeekQ3 = lyn_query:where(WeekQ2, <<"work_date">>, <<"<=">>, Sunday),
            WeekShifts = lyn_query:get(WeekQ3),
            BaseHours = paid_hours(StartTime, EndTime, BreakMins),
            WeekHours = lists:foldl(
                fun(WS, AccH) ->
                    WId = to_int(maps:get(<<"id">>, WS, 0)),
                    case IgnoreShiftId =/= undefined andalso IgnoreShiftId > 0 andalso WId =:= IgnoreShiftId of
                        true -> AccH;
                        false ->
                            AccH + paid_hours(
                                maps:get(<<"start_time">>, WS, <<"00:00">>),
                                maps:get(<<"end_time">>, WS, <<"00:00">>),
                                maps:get(<<"break_mins">>, WS, 0)
                            )
                    end
                end,
                BaseHours,
                WeekShifts
            ),
            Cap = to_int(maps:get(<<"max_hours_week">>, Emp, 40)),
            Warnings1 = case WeekHours > Cap of
                true ->
                    Over = round_n(WeekHours - Cap, 1),
                    OverBin = format_num(Over),
                    CapBin = integer_to_binary(Cap),
                    Times = <<"×"/utf8>>,
                    Warnings0 ++ [<<"Exceeds ", EmpName/binary, "'s ", CapBin/binary, "h weekly cap by ", OverBin/binary, "h (1.5", Times/binary, " overtime applies).">>];
                false ->
                    Warnings0
            end,
            #{<<"hard">> => Hard2, <<"warnings">> => Warnings1}
    end.

audit(Actor, Action, Summary) ->
    lyn_query:insert(lyn_db:table(<<"audit_logs">>), #{
        <<"actor_name">> => to_bin(Actor),
        <<"action">> => to_bin(Action),
        <<"summary">> => to_bin(Summary),
        <<"created_at">> => erlang:system_time(second)
    }),
    ok.

%% ============================================================================
%% Durable Queue Job Metadata & Handlers
%% ============================================================================

record_job_meta(JobId, OwnerId, ResultMap) ->
    Now = erlang:system_time(second),
    Json = lyn_json:encode(ResultMap),
    lyn_db:execute(
        <<"INSERT INTO job_results (job_id, owner_id, result_json, updated_at) "
          "VALUES (?, ?, ?, ?) "
          "ON CONFLICT(job_id) DO UPDATE SET owner_id = excluded.owner_id, "
          "result_json = excluded.result_json, updated_at = excluded.updated_at">>,
        [JobId, OwnerId, Json, Now]
    ),
    ok.

get_job_meta(JobId) ->
    case lyn_query:first(lyn_query:where(lyn_db:table(<<"job_results">>), <<"job_id">>, JobId)) of
        undefined -> undefined;
        Row ->
            Res = case lyn_json:decode_safe(maps:get(<<"result_json">>, Row, <<"{}">>)) of
                {ok, M} when is_map(M) -> M;
                _ -> #{}
            end,
            #{
                <<"job_id">> => to_int(maps:get(<<"job_id">>, Row, JobId)),
                <<"owner_id">> => to_int(maps:get(<<"owner_id">>, Row, 0)),
                <<"result">> => Res
            }
    end.

run_auto_schedule_job(Payload, JobId) ->
    Monday = monday_of(maps:get(<<"week">>, Payload, <<>>)),
    Sunday = add_days(Monday, 6),
    Actor = to_bin(maps:get(<<"actor">>, Payload, <<"Auto-Scheduler">>)),
    OwnerId = to_int(maps:get(<<"owner_id">>, Payload, 0)),

    lyn_queue:progress(JobId, 10, <<"Scanning open shifts for week of ", Monday/binary, "...">>),

    OpenQ0 = lyn_db:table(<<"shifts">>),
    OpenQ1 = lyn_query:where(OpenQ0, <<"work_date">>, <<">=">>, Monday),
    OpenQ2 = lyn_query:where(OpenQ1, <<"work_date">>, <<"<=">>, Sunday),
    OpenQ3 = lyn_query:where_null(OpenQ2, <<"employee_id">>),
    OpenQ4 = lyn_query:order_by(OpenQ3, <<"work_date">>, <<"ASC">>),
    OpenQ5 = lyn_query:order_by(OpenQ4, <<"start_time">>, <<"ASC">>),
    OpenShifts = lyn_query:get(OpenQ5),
    Total = length(OpenShifts),

    case Total of
        0 ->
            Res0 = #{
                <<"week">> => Monday,
                <<"assigned">> => 0,
                <<"unfilled">> => 0,
                <<"details">> => []
            },
            record_job_meta(JobId, OwnerId, Res0),
            lyn_queue:progress(JobId, 100, <<"All shifts in this week are already staffed!">>),
            Res0;
        _ ->
            Employees = lyn_query:get(
                lyn_query:order_by(
                    lyn_query:where(lyn_db:table(<<"employees">>), <<"active">>, 1),
                    <<"id">>, <<"ASC">>
                )
            ),
            Dash = <<"–"/utf8>>,
            Arrow = <<" → "/utf8>>,
            {Assigned, Unfilled, DetailsRev, _} = lists:foldl(
                fun(Shift, {Asgn, Unf, DetAcc, Idx}) ->
                    DeptId = to_int(maps:get(<<"department_id">>, Shift, 0)),
                    WD = to_bin(maps:get(<<"work_date">>, Shift, <<>>)),
                    ST = to_bin(maps:get(<<"start_time">>, Shift, <<>>)),
                    ET = to_bin(maps:get(<<"end_time">>, Shift, <<>>)),
                    Brk = to_int(maps:get(<<"break_mins">>, Shift, 0)),
                    Hours = paid_hours(ST, ET, Brk),
                    Best = pick_best_candidate(Employees, DeptId, WD, ST, ET, Brk, Hours, Monday, Sunday),
                    {Asgn1, Unf1, Line} = case Best of
                        undefined ->
                            {Asgn, Unf + 1, <<WD/binary, " ", ST/binary, Dash/binary, ET/binary, Arrow/binary, "No conflict-free candidate">>};
                        Emp ->
                            EmpId = to_int(maps:get(<<"id">>, Emp, 0)),
                            EmpName = to_bin(maps:get(<<"name">>, Emp, <<"Staff">>)),
                            OldNotes = to_bin(maps:get(<<"notes">>, Shift, <<>>)),
                            NewNotes = string:trim(<<OldNotes/binary, " [Auto-filled]">>),
                            ShiftId = to_int(maps:get(<<"id">>, Shift, 0)),
                            lyn_query:update(
                                lyn_query:where(lyn_db:table(<<"shifts">>), <<"id">>, ShiftId),
                                #{<<"employee_id">> => EmpId, <<"status">> => <<"draft">>, <<"notes">> => NewNotes}
                            ),
                            {Asgn + 1, Unf, <<WD/binary, " ", ST/binary, Dash/binary, ET/binary, Arrow/binary, EmpName/binary>>}
                    end,
                    Pct = min(95, 15 + round((Idx / Total) * 80)),
                    Msg = iolist_to_binary(io_lib:format("Evaluated ~B / ~B open shifts (~B assigned)", [Idx, Total, Asgn1])),
                    lyn_queue:progress(JobId, Pct, Msg),
                    {Asgn1, Unf1, [Line | DetAcc], Idx + 1}
                end,
                {0, 0, [], 1},
                OpenShifts
            ),
            Details = lists:reverse(DetailsRev),
            AuditMsg = iolist_to_binary(io_lib:format("Auto-filled ~B/~B open shifts for week of ~s", [Assigned, Total, Monday])),
            audit(Actor, <<"auto_schedule">>, AuditMsg),
            DoneMsg = iolist_to_binary(io_lib:format("Done: ~B shift(s) assigned, ~B left open.", [Assigned, Unfilled])),
            Res = #{
                <<"week">> => Monday,
                <<"assigned">> => Assigned,
                <<"unfilled">> => Unfilled,
                <<"details">> => Details
            },
            record_job_meta(JobId, OwnerId, Res),
            lyn_queue:progress(JobId, 100, DoneMsg),
            Res
    end.

pick_best_candidate(Employees, DeptId, WD, ST, ET, Brk, Hours, Monday, Sunday) ->
    {_BestScore, BestEmp} = lists:foldl(
        fun(Emp, {BestSc, BestE}) ->
            EmpId = to_int(maps:get(<<"id">>, Emp, 0)),
            Check = check_conflicts(EmpId, WD, ST, ET, Brk, undefined),
            case maps:get(<<"hard">>, Check, []) of
                [_ | _] ->
                    {BestSc, BestE};
                [] ->
                    EQ0 = lyn_db:table(<<"shifts">>),
                    EQ1 = lyn_query:where(EQ0, <<"employee_id">>, EmpId),
                    EQ2 = lyn_query:where(EQ1, <<"work_date">>, <<">=">>, Monday),
                    EQ3 = lyn_query:where(EQ2, <<"work_date">>, <<"<=">>, Sunday),
                    EmpShifts = lyn_query:get(EQ3),
                    CurHours = lists:foldl(
                        fun(ES, HAcc) ->
                            HAcc + paid_hours(
                                maps:get(<<"start_time">>, ES, <<"00:00">>),
                                maps:get(<<"end_time">>, ES, <<"00:00">>),
                                maps:get(<<"break_mins">>, ES, 0)
                            )
                        end,
                        0.0,
                        EmpShifts
                    ),
                    SameDeptPen = case to_int(maps:get(<<"department_id">>, Emp, 0)) =:= DeptId of
                        true -> 0.0;
                        false -> 40.0
                    end,
                    WarnPen = length(maps:get(<<"warnings">>, Check, [])) * 25.0,
                    Cap = to_int(maps:get(<<"max_hours_week">>, Emp, 40)),
                    OtPen = case CurHours + Hours > Cap of
                        true -> 50.0;
                        false -> 0.0
                    end,
                    Score = CurHours + SameDeptPen + WarnPen + OtPen,
                    case BestE =:= undefined orelse Score < BestSc of
                        true -> {Score, Emp};
                        false -> {BestSc, BestE}
                    end
            end
        end,
        {1.0e18, undefined},
        Employees
    ),
    BestEmp.

run_payroll_export_job(Payload, JobId) ->
    Monday = monday_of(maps:get(<<"week">>, Payload, <<>>)),
    Sunday = add_days(Monday, 6),
    Actor = to_bin(maps:get(<<"actor">>, Payload, <<"Payroll">>)),
    OwnerId = to_int(maps:get(<<"owner_id">>, Payload, 0)),

    lyn_queue:progress(JobId, 15, <<"Loading shifts & rates for week of ", Monday/binary, "...">>),

    DeptsList = lyn_query:get(lyn_db:table(<<"departments">>)),
    DeptsMap = maps:from_list([{to_int(maps:get(<<"id">>, D, 0)), D} || D <- DeptsList]),

    EmpQ0 = lyn_db:table(<<"employees">>),
    EmpQ1 = lyn_query:where(EmpQ0, <<"active">>, 1),
    EmpQ2 = lyn_query:order_by(EmpQ1, <<"department_id">>, <<"ASC">>),
    EmpQ3 = lyn_query:order_by(EmpQ2, <<"name">>, <<"ASC">>),
    Employees = lyn_query:get(EmpQ3),

    ShQ0 = lyn_db:table(<<"shifts">>),
    ShQ1 = lyn_query:where(ShQ0, <<"work_date">>, <<">=">>, Monday),
    ShQ2 = lyn_query:where(ShQ1, <<"work_date">>, <<"<=">>, Sunday),
    Shifts = lyn_query:get(ShQ2),

    {HoursByEmp, CountByEmp} = lists:foldl(
        fun(S, {HMap, CMap}) ->
            case maps:get(<<"employee_id">>, S, undefined) of
                undefined -> {HMap, CMap};
                null -> {HMap, CMap};
                EId0 ->
                    EId = to_int(EId0),
                    Hrs = paid_hours(
                        maps:get(<<"start_time">>, S, <<"00:00">>),
                        maps:get(<<"end_time">>, S, <<"00:00">>),
                        maps:get(<<"break_mins">>, S, 0)
                    ),
                    {
                        maps:put(EId, maps:get(EId, HMap, 0.0) + Hrs, HMap),
                        maps:put(EId, maps:get(EId, CMap, 0) + 1, CMap)
                    }
            end
        end,
        {#{}, #{}},
        Shifts
    ),

    Header = <<"Employee,Department,Role,Shifts,Regular Hours,Overtime Hours,Hourly Rate,Regular Pay,Overtime Pay,Total Pay">>,
    EmpCount = max(1, length(Employees)),
    {LinesRev, GrandTotal, TotalOt, _} = lists:foldl(
        fun(Emp, {LAcc, GTAcc, OtAcc, Idx}) ->
            EId = to_int(maps:get(<<"id">>, Emp, 0)),
            Hrs = round_n(maps:get(EId, HoursByEmp, 0.0), 2),
            Cap = to_float(maps:get(<<"max_hours_week">>, Emp, 40)),
            RegHrs = min(Hrs, Cap),
            OtHrs = max(0.0, round_n(Hrs - Cap, 2)),
            Rate = to_float(maps:get(<<"hourly_rate">>, Emp, 0.0)),
            RegPay = round_n(RegHrs * Rate, 2),
            OtPay = round_n(OtHrs * Rate * ?OVERTIME_MULTIPLIER, 2),
            TotPay = round_n(RegPay + OtPay, 2),
            DeptId = to_int(maps:get(<<"department_id">>, Emp, 0)),
            DeptName = case maps:find(DeptId, DeptsMap) of
                {ok, D} -> to_bin(maps:get(<<"name">>, D, <<"General">>));
                error -> <<"General">>
            end,
            EmpName = to_bin(maps:get(<<"name">>, Emp, <<>>)),
            Title = to_bin(maps:get(<<"title">>, Emp, <<>>)),
            Line = iolist_to_binary(lists:join(<<",">>, [
                csv_esc(EmpName),
                csv_esc(DeptName),
                csv_esc(Title),
                integer_to_binary(maps:get(EId, CountByEmp, 0)),
                fmt_dec2(RegHrs),
                fmt_dec2(OtHrs),
                fmt_dec2(Rate),
                fmt_dec2(RegPay),
                fmt_dec2(OtPay),
                fmt_dec2(TotPay)
            ])),
            Pct = min(90, 20 + round((Idx / EmpCount) * 70)),
            Msg = iolist_to_binary(io_lib:format("Calculated payroll for ~s (~B/~B)", [EmpName, Idx, EmpCount])),
            lyn_queue:progress(JobId, Pct, Msg),
            {[Line | LAcc], GTAcc + TotPay, OtAcc + OtHrs, Idx + 1}
        end,
        {[Header], 0.0, 0.0, 1},
        Employees
    ),
    CsvBody = <<(iolist_to_binary(lists:join(<<"\n">>, lists:reverse(LinesRev))))/binary, "\n">>,
    ExpDir = export_dir(),
    File = filename:join(ExpDir, "payroll-" ++ integer_to_list(JobId) ++ ".csv"),
    ok = filelib:ensure_dir(File),
    ok = file:write_file(File, CsvBody),

    GrandFmt = lyn_ui:number_format(GrandTotal, 2),
    audit(Actor, <<"payroll_export">>, <<"Exported weekly payroll CSV for ", Monday/binary, " ($", GrandFmt/binary, ")">>),
    DownloadUrl = <<"/api/payroll/", (integer_to_binary(JobId))/binary, "/download">>,
    Res = #{
        <<"week">> => Monday,
        <<"rows">> => length(Employees),
        <<"overtimeHours">> => round_n(TotalOt, 2),
        <<"totalCost">> => round_n(GrandTotal, 2),
        <<"downloadUrl">> => DownloadUrl
    },
    record_job_meta(JobId, OwnerId, Res),
    lyn_queue:progress(JobId, 100, <<"Payroll CSV ready for download.">>),
    Res.

csv_esc(Bin) ->
    Esc = binary:replace(Bin, <<"\"">>, <<"\"\"">>, [global]),
    <<"\"", Esc/binary, "\"">>.

fmt_dec2(Num) ->
    iolist_to_binary(io_lib:format("~.2f", [to_float(Num)])).

%% ============================================================================
%% Built-in Holiday Reference
%% ============================================================================

holidays_for(Year, Country0) ->
    YBin = integer_to_binary(Year),
    Country = string:uppercase(string:trim(to_bin(Country0))),
    BaseList = case Country of
        <<"PH">> ->
            [
                #{<<"date">> => <<YBin/binary, "-01-01">>, <<"localName">> => <<"New Year's Day">>, <<"name">> => <<"New Year's Day">>},
                #{<<"date">> => <<YBin/binary, "-04-09">>, <<"localName">> => <<"Araw ng Kagitingan">>, <<"name">> => <<"Day of Valor">>},
                #{<<"date">> => <<YBin/binary, "-05-01">>, <<"localName">> => <<"Labor Day">>, <<"name">> => <<"Labor Day">>},
                #{<<"date">> => <<YBin/binary, "-06-12">>, <<"localName">> => <<"Independence Day">>, <<"name">> => <<"Independence Day">>},
                #{<<"date">> => <<YBin/binary, "-11-30">>, <<"localName">> => <<"Bonifacio Day">>, <<"name">> => <<"Bonifacio Day">>},
                #{<<"date">> => <<YBin/binary, "-12-25">>, <<"localName">> => <<"Christmas Day">>, <<"name">> => <<"Christmas Day">>},
                #{<<"date">> => <<YBin/binary, "-12-30">>, <<"localName">> => <<"Rizal Day">>, <<"name">> => <<"Rizal Day">>}
            ];
        <<"GB">> ->
            [
                #{<<"date">> => <<YBin/binary, "-01-01">>, <<"localName">> => <<"New Year's Day">>, <<"name">> => <<"New Year's Day">>},
                #{<<"date">> => <<YBin/binary, "-05-04">>, <<"localName">> => <<"Early May Bank Holiday">>, <<"name">> => <<"Early May Bank Holiday">>},
                #{<<"date">> => <<YBin/binary, "-08-31">>, <<"localName">> => <<"Summer Bank Holiday">>, <<"name">> => <<"Summer Bank Holiday">>},
                #{<<"date">> => <<YBin/binary, "-12-25">>, <<"localName">> => <<"Christmas Day">>, <<"name">> => <<"Christmas Day">>},
                #{<<"date">> => <<YBin/binary, "-12-26">>, <<"localName">> => <<"Boxing Day">>, <<"name">> => <<"Boxing Day">>}
            ];
        _ ->
            [
                #{<<"date">> => <<YBin/binary, "-01-01">>, <<"localName">> => <<"New Year's Day">>, <<"name">> => <<"New Year's Day">>},
                #{<<"date">> => <<YBin/binary, "-05-25">>, <<"localName">> => <<"Memorial Day">>, <<"name">> => <<"Memorial Day">>},
                #{<<"date">> => <<YBin/binary, "-06-19">>, <<"localName">> => <<"Juneteenth">>, <<"name">> => <<"Juneteenth">>},
                #{<<"date">> => <<YBin/binary, "-07-04">>, <<"localName">> => <<"Independence Day">>, <<"name">> => <<"Independence Day">>},
                #{<<"date">> => <<YBin/binary, "-09-07">>, <<"localName">> => <<"Labor Day">>, <<"name">> => <<"Labor Day">>},
                #{<<"date">> => <<YBin/binary, "-11-11">>, <<"localName">> => <<"Veterans Day">>, <<"name">> => <<"Veterans Day">>},
                #{<<"date">> => <<YBin/binary, "-11-26">>, <<"localName">> => <<"Thanksgiving Day">>, <<"name">> => <<"Thanksgiving Day">>},
                #{<<"date">> => <<YBin/binary, "-12-25">>, <<"localName">> => <<"Christmas Day">>, <<"name">> => <<"Christmas Day">>}
            ]
    end,
    CurMon = monday_of(),
    CurSun = add_days(CurMon, 6),
    CurWed = add_days(CurMon, 2),
    HasCurrentWeek = lists:any(
        fun(H) ->
            D = maps:get(<<"date">>, H, <<>>),
            D >= CurMon andalso D =< CurSun
        end,
        BaseList
    ),
    case (not HasCurrentWeek) andalso (string:prefix(CurWed, YBin) =/= nomatch) of
        true ->
            BaseList ++ [#{
                <<"date">> => CurWed,
                <<"localName">> => <<"Facility Safety Day (1.5×)"/utf8>>,
                <<"name">> => <<"Facility Safety Day">>
            }];
        false ->
            BaseList
    end.

%% ============================================================================
%% Idempotent Demo Seeder (100% parity with phpeir/examples/roster)
%% ============================================================================

seed_if_empty() ->
    case lyn_query:count(lyn_db:table(<<"departments">>)) > 0 of
        true ->
            ok;
        false ->
            DemoHash = lyn_auth:hash_password(<<"demo1234">>),
            Monday = monday_of(),
            Day = fun(Offset) -> add_days(Monday, Offset) end,
            Now = erlang:system_time(second),

            Depts = [
                #{<<"code">> => <<"ER">>, <<"name">> => <<"Emergency Care">>, <<"color">> => <<"#ef4444">>, <<"min_daily_staff">> => 3, <<"weekly_budget">> => 6200.0},
                #{<<"code">> => <<"ICU">>, <<"name">> => <<"Intensive Care">>, <<"color">> => <<"#6366f1">>, <<"min_daily_staff">> => 2, <<"weekly_budget">> => 5400.0},
                #{<<"code">> => <<"DESK">>, <<"name">> => <<"Front Desk & Intake">>, <<"color">> => <<"#0ea5e9">>, <<"min_daily_staff">> => 2, <<"weekly_budget">> => 3200.0},
                #{<<"code">> => <<"PHARM">>, <<"name">> => <<"Pharmacy">>, <<"color">> => <<"#10b981">>, <<"min_daily_staff">> => 2, <<"weekly_budget">> => 4400.0},
                #{<<"code">> => <<"OPS">>, <<"name">> => <<"Logistics & Dispatch">>, <<"color">> => <<"#f59e0b">>, <<"min_daily_staff">> => 1, <<"weekly_budget">> => 2800.0}
            ],
            DeptIds = lists:foldl(
                fun(D, Acc) ->
                    Id = lyn_query:insert_get_id(lyn_db:table(<<"departments">>), D),
                    Acc#{maps:get(<<"code">>, D) => Id}
                end,
                #{},
                Depts
            ),

            Staff = [
                {<<"ER">>, <<"Elena Vance">>, <<"elena@shiftgrid.io">>, <<"manager">>, <<"Operations Manager">>, 48.0, 40, <<"ACLS,Triage,Scheduling">>},
                {<<"ER">>, <<"Marcus Reyes">>, <<"marcus@shiftgrid.io">>, <<"lead">>, <<"Charge Nurse">>, 42.0, 40, <<"ACLS,Trauma,PALS">>},
                {<<"ER">>, <<"Priya Nair">>, <<"priya@shiftgrid.io">>, <<"staff">>, <<"ER RN">>, 36.0, 36, <<"ACLS,Triage">>},
                {<<"ER">>, <<"Devon Brooks">>, <<"devon@shiftgrid.io">>, <<"staff">>, <<"ER Paramedic">>, 31.0, 40, <<"BLS,Trauma">>},
                {<<"ICU">>, <<"Hannah Lind">>, <<"hannah@shiftgrid.io">>, <<"lead">>, <<"ICU Lead RN">>, 44.0, 40, <<"CCRN,Ventilator,ACLS">>},
                {<<"ICU">>, <<"Kenji Sato">>, <<"kenji@shiftgrid.io">>, <<"staff">>, <<"Critical Care RN">>, 39.0, 36, <<"CCRN,ACLS">>},
                {<<"ICU">>, <<"Sofia Morales">>, <<"sofia@shiftgrid.io">>, <<"staff">>, <<"Respiratory Therapist">>, 35.0, 40, <<"Ventilator,BLS">>},
                {<<"DESK">>, <<"Liam O’Connor"/utf8>>, <<"liam@shiftgrid.io">>, <<"staff">>, <<"Intake Coordinator">>, 24.0, 40, <<"Bilingual,EHR">>},
                {<<"DESK">>, <<"Amara Okafor">>, <<"amara@shiftgrid.io">>, <<"staff">>, <<"Patient Access Lead">>, 27.0, 40, <<"EHR,Insurance">>},
                {<<"PHARM">>, <<"Claire Chen">>, <<"claire@shiftgrid.io">>, <<"lead">>, <<"Clinical Pharmacist">>, 56.0, 40, <<"PharmD,Compounding">>},
                {<<"PHARM">>, <<"Mateo Silva">>, <<"mateo@shiftgrid.io">>, <<"staff">>, <<"Pharmacy Tech">>, 26.0, 40, <<"CPhT,Inventory">>},
                {<<"OPS">>, <<"Noah Keller">>, <<"noah@shiftgrid.io">>, <<"staff">>, <<"Supply Dispatcher">>, 25.0, 40, <<"ColdChain,Forklift">>}
            ],
            EmpIds = lists:foldl(
                fun({DeptCode, Name, Email, Role, Title, Rate, MaxH, Skills}, Acc) ->
                    Id = lyn_query:insert_get_id(lyn_db:table(<<"employees">>), #{
                        <<"department_id">> => maps:get(DeptCode, DeptIds),
                        <<"name">> => Name,
                        <<"email">> => Email,
                        <<"password_hash">> => DemoHash,
                        <<"role">> => Role,
                        <<"title">> => Title,
                        <<"hourly_rate">> => Rate,
                        <<"max_hours_week">> => MaxH,
                        <<"skills">> => Skills,
                        <<"active">> => 1
                    }),
                    Acc#{Email => Id}
                end,
                #{},
                Staff
            ),

            SeedShifts = [
                %% ER (1-15)
                {<<"elena@shiftgrid.io">>, <<"ER">>, 0, <<"07:00">>, <<"15:30">>, 30, <<"morning">>, <<"published">>, <<"Ops review">>},
                {<<"elena@shiftgrid.io">>, <<"ER">>, 1, <<"07:00">>, <<"15:30">>, 30, <<"morning">>, <<"published">>, <<>>},
                {<<"elena@shiftgrid.io">>, <<"ER">>, 2, <<"08:00">>, <<"16:30">>, 30, <<"morning">>, <<"published">>, <<>>},
                {<<"elena@shiftgrid.io">>, <<"ER">>, 3, <<"07:00">>, <<"15:30">>, 30, <<"morning">>, <<"draft">>, <<>>},
                {<<"marcus@shiftgrid.io">>, <<"ER">>, 0, <<"07:00">>, <<"19:30">>, 30, <<"morning">>, <<"published">>, <<"12h Trauma">>},
                {<<"marcus@shiftgrid.io">>, <<"ER">>, 1, <<"07:00">>, <<"19:30">>, 30, <<"morning">>, <<"published">>, <<"12h Trauma">>},
                {<<"marcus@shiftgrid.io">>, <<"ER">>, 2, <<"07:00">>, <<"19:30">>, 30, <<"morning">>, <<"published">>, <<>>},
                {<<"marcus@shiftgrid.io">>, <<"ER">>, 4, <<"07:00">>, <<"15:30">>, 30, <<"morning">>, <<"draft">>, <<"Overtime alert">>},
                {<<"priya@shiftgrid.io">>, <<"ER">>, 0, <<"15:00">>, <<"23:30">>, 30, <<"afternoon">>, <<"published">>, <<>>},
                {<<"priya@shiftgrid.io">>, <<"ER">>, 1, <<"15:00">>, <<"23:30">>, 30, <<"afternoon">>, <<"published">>, <<>>},
                {<<"priya@shiftgrid.io">>, <<"ER">>, 3, <<"15:00">>, <<"23:30">>, 30, <<"afternoon">>, <<"published">>, <<>>},
                {<<"priya@shiftgrid.io">>, <<"ER">>, 5, <<"07:00">>, <<"15:30">>, 30, <<"morning">>, <<"draft">>, <<>>},
                {<<"devon@shiftgrid.io">>, <<"ER">>, 0, <<"23:00">>, <<"07:30">>, 30, <<"night">>, <<"published">>, <<"Night ER">>},
                {<<"devon@shiftgrid.io">>, <<"ER">>, 2, <<"23:00">>, <<"07:30">>, 30, <<"night">>, <<"published">>, <<"Night ER">>},
                {<<"devon@shiftgrid.io">>, <<"ER">>, 4, <<"23:00">>, <<"07:30">>, 30, <<"night">>, <<"draft">>, <<"Night ER">>},
                %% ICU (16-24)
                {<<"hannah@shiftgrid.io">>, <<"ICU">>, 0, <<"07:00">>, <<"19:30">>, 30, <<"morning">>, <<"published">>, <<"ICU Lead">>},
                {<<"hannah@shiftgrid.io">>, <<"ICU">>, 2, <<"07:00">>, <<"19:30">>, 30, <<"morning">>, <<"published">>, <<>>},
                {<<"hannah@shiftgrid.io">>, <<"ICU">>, 4, <<"07:00">>, <<"19:30">>, 30, <<"morning">>, <<"draft">>, <<>>},
                {<<"kenji@shiftgrid.io">>, <<"ICU">>, 1, <<"19:00">>, <<"07:30">>, 30, <<"night">>, <<"published">>, <<"ICU Night">>},
                {<<"kenji@shiftgrid.io">>, <<"ICU">>, 3, <<"19:00">>, <<"07:30">>, 30, <<"night">>, <<"published">>, <<"ICU Night">>},
                {<<"kenji@shiftgrid.io">>, <<"ICU">>, 5, <<"19:00">>, <<"07:30">>, 30, <<"night">>, <<"draft">>, <<>>},
                {<<"sofia@shiftgrid.io">>, <<"ICU">>, 0, <<"08:00">>, <<"16:30">>, 30, <<"morning">>, <<"published">>, <<"Vent rounds">>},
                {<<"sofia@shiftgrid.io">>, <<"ICU">>, 2, <<"08:00">>, <<"16:30">>, 30, <<"morning">>, <<"published">>, <<>>},
                {<<"sofia@shiftgrid.io">>, <<"ICU">>, 3, <<"08:00">>, <<"16:30">>, 30, <<"morning">>, <<"draft">>, <<>>},
                %% Front Desk (25-30)
                {<<"liam@shiftgrid.io">>, <<"DESK">>, 0, <<"07:00">>, <<"15:30">>, 30, <<"morning">>, <<"published">>, <<>>},
                {<<"liam@shiftgrid.io">>, <<"DESK">>, 1, <<"07:00">>, <<"15:30">>, 30, <<"morning">>, <<"published">>, <<>>},
                {<<"liam@shiftgrid.io">>, <<"DESK">>, 2, <<"07:00">>, <<"15:30">>, 30, <<"morning">>, <<"published">>, <<>>},
                {<<"amara@shiftgrid.io">>, <<"DESK">>, 1, <<"13:00">>, <<"21:30">>, 30, <<"afternoon">>, <<"published">>, <<>>},
                {<<"amara@shiftgrid.io">>, <<"DESK">>, 3, <<"07:00">>, <<"15:30">>, 30, <<"morning">>, <<"draft">>, <<>>},
                {<<"amara@shiftgrid.io">>, <<"DESK">>, 4, <<"07:00">>, <<"15:30">>, 30, <<"morning">>, <<"draft">>, <<>>},
                %% Pharmacy (31-37)
                {<<"claire@shiftgrid.io">>, <<"PHARM">>, 0, <<"08:00">>, <<"16:30">>, 30, <<"morning">>, <<"published">>, <<>>},
                {<<"claire@shiftgrid.io">>, <<"PHARM">>, 1, <<"08:00">>, <<"16:30">>, 30, <<"morning">>, <<"published">>, <<>>},
                {<<"claire@shiftgrid.io">>, <<"PHARM">>, 2, <<"08:00">>, <<"16:30">>, 30, <<"morning">>, <<"published">>, <<>>},
                {<<"claire@shiftgrid.io">>, <<"PHARM">>, 3, <<"08:00">>, <<"16:30">>, 30, <<"morning">>, <<"draft">>, <<>>},
                {<<"mateo@shiftgrid.io">>, <<"PHARM">>, 0, <<"10:00">>, <<"18:30">>, 30, <<"afternoon">>, <<"published">>, <<>>},
                {<<"mateo@shiftgrid.io">>, <<"PHARM">>, 2, <<"10:00">>, <<"18:30">>, 30, <<"afternoon">>, <<"published">>, <<>>},
                {<<"mateo@shiftgrid.io">>, <<"PHARM">>, 4, <<"10:00">>, <<"18:30">>, 30, <<"afternoon">>, <<"draft">>, <<>>},
                %% Logistics (38-41)
                {<<"noah@shiftgrid.io">>, <<"OPS">>, 0, <<"06:00">>, <<"14:30">>, 30, <<"morning">>, <<"published">>, <<"Cold-chain delivery">>},
                {<<"noah@shiftgrid.io">>, <<"OPS">>, 1, <<"06:00">>, <<"14:30">>, 30, <<"morning">>, <<"published">>, <<>>},
                {<<"noah@shiftgrid.io">>, <<"OPS">>, 3, <<"06:00">>, <<"14:30">>, 30, <<"morning">>, <<"draft">>, <<>>},
                {<<"noah@shiftgrid.io">>, <<"OPS">>, 4, <<"06:00">>, <<"14:30">>, 30, <<"morning">>, <<"draft">>, <<>>},
                %% Open shifts (42-46)
                {undefined, <<"ER">>, 2, <<"15:00">>, <<"23:30">>, 30, <<"afternoon">>, <<"open">>, <<"Urgent triage coverage">>},
                {undefined, <<"ER">>, 5, <<"15:00">>, <<"23:30">>, 30, <<"afternoon">>, <<"open">>, <<"Weekend ER">>},
                {undefined, <<"ICU">>, 6, <<"07:00">>, <<"19:30">>, 30, <<"morning">>, <<"open">>, <<"Sunday ICU">>},
                {undefined, <<"DESK">>, 5, <<"08:00">>, <<"16:30">>, 30, <<"morning">>, <<"open">>, <<"Saturday intake">>},
                {undefined, <<"PHARM">>, 5, <<"09:00">>, <<"17:30">>, 30, <<"morning">>, <<"open">>, <<"Weekend pharmacy">>}
            ],
            ShiftIds = [
                lyn_query:insert_get_id(lyn_db:table(<<"shifts">>), #{
                    <<"employee_id">> => case Email of undefined -> undefined; E -> maps:get(E, EmpIds) end,
                    <<"department_id">> => maps:get(DeptCode, DeptIds),
                    <<"work_date">> => Day(DOff),
                    <<"start_time">> => Start,
                    <<"end_time">> => End,
                    <<"break_mins">> => Brk,
                    <<"shift_type">> => Type,
                    <<"status">> => Status,
                    <<"notes">> => Notes
                })
                || {Email, DeptCode, DOff, Start, End, Brk, Type, Status, Notes} <- SeedShifts
            ],

            %% Time-off requests
            lyn_query:insert(lyn_db:table(<<"time_off">>), #{
                <<"employee_id">> => maps:get(<<"liam@shiftgrid.io">>, EmpIds),
                <<"start_date">> => Day(4),
                <<"end_date">> => Day(5),
                <<"type">> => <<"pto">>,
                <<"reason">> => <<"Family wedding out of town">>,
                <<"status">> => <<"approved">>,
                <<"reviewed_by">> => <<"Elena Vance">>,
                <<"created_at">> => Now - 86400 * 3
            }),
            lyn_query:insert(lyn_db:table(<<"time_off">>), #{
                <<"employee_id">> => maps:get(<<"sofia@shiftgrid.io">>, EmpIds),
                <<"start_date">> => Day(5),
                <<"end_date">> => Day(6),
                <<"type">> => <<"pto">>,
                <<"reason">> => <<"Personal weekend travel">>,
                <<"status">> => <<"pending">>,
                <<"reviewed_by">> => undefined,
                <<"created_at">> => Now - 7200
            }),
            lyn_query:insert(lyn_db:table(<<"time_off">>), #{
                <<"employee_id">> => maps:get(<<"mateo@shiftgrid.io">>, EmpIds),
                <<"start_date">> => Day(8),
                <<"end_date">> => Day(9),
                <<"type">> => <<"sick">>,
                <<"reason">> => <<"Dental surgery follow-up">>,
                <<"status">> => <<"pending">>,
                <<"reviewed_by">> => undefined,
                <<"created_at">> => Now - 3600
            }),

            %% Pending shift swap requests (1-indexed: 11 = Priya Thu, 28 = Amara Tue)
            lyn_query:insert(lyn_db:table(<<"swap_requests">>), #{
                <<"shift_id">> => lists:nth(11, ShiftIds),
                <<"requester_id">> => maps:get(<<"priya@shiftgrid.io">>, EmpIds),
                <<"target_employee_id">> => maps:get(<<"devon@shiftgrid.io">>, EmpIds),
                <<"reason">> => <<"Childcare conflict Thursday evening">>,
                <<"status">> => <<"pending">>,
                <<"reviewed_by">> => undefined,
                <<"created_at">> => Now - 5400
            }),
            lyn_query:insert(lyn_db:table(<<"swap_requests">>), #{
                <<"shift_id">> => lists:nth(28, ShiftIds),
                <<"requester_id">> => maps:get(<<"amara@shiftgrid.io">>, EmpIds),
                <<"target_employee_id">> => maps:get(<<"liam@shiftgrid.io">>, EmpIds),
                <<"reason">> => <<"Evening certification class">>,
                <<"status">> => <<"pending">>,
                <<"reviewed_by">> => undefined,
                <<"created_at">> => Now - 1800
            }),

            audit(<<"Elena Vance">>, <<"seed">>, <<"Initialized ShiftGrid workspace with 5 departments, 12 staff, and weekly schedule.">>),
            ok
    end.

%% ============================================================================
%% Numeric / Binary Utilities
%% ============================================================================

round_n(Val, Decimals) ->
    F = to_float(Val),
    Pow = math:pow(10, Decimals),
    round(F * Pow) / Pow.

format_num(F) when is_float(F) ->
    case F == trunc(F) of
        true -> integer_to_binary(trunc(F));
        false -> float_to_binary(F, [{decimals, 1}, compact])
    end;
format_num(I) when is_integer(I) ->
    integer_to_binary(I);
format_num(Other) ->
    to_bin(Other).

to_int(I) when is_integer(I) -> I;
to_int(F) when is_float(F) -> trunc(F);
to_int(B) when is_binary(B) ->
    try binary_to_integer(string:trim(B)) catch _:_ ->
        try trunc(binary_to_float(string:trim(B))) catch _:_ -> 0 end
    end;
to_int(L) when is_list(L) ->
    to_int(unicode:characters_to_binary(L));
to_int(_) -> 0.

to_float(F) when is_float(F) -> F;
to_float(I) when is_integer(I) -> I * 1.0;
to_float(B) when is_binary(B) ->
    T = string:trim(B),
    try binary_to_float(T) catch _:_ ->
        try binary_to_integer(T) * 1.0 catch _:_ -> 0.0 end
    end;
to_float(L) when is_list(L) ->
    to_float(unicode:characters_to_binary(L));
to_float(_) -> 0.0.

to_bin(undefined) -> <<>>;
to_bin(nil) -> <<>>;
to_bin(null) -> <<>>;
to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(I) when is_integer(I) -> integer_to_binary(I);
to_bin(F) when is_float(F) -> float_to_binary(F, [short]);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
