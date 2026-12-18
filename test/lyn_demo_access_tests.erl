-module(lyn_demo_access_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% The demos are what people copy from: who may do what is decided on the server, from the database, on each request.

demo(Name, Env, Fun) ->
    {timeout, 60, fun() ->
        application:ensure_all_started(lyn),
        Dir = lyn_test:tmp_dir("demo"),
        ok = filelib:ensure_path(Dir),
        os:putenv(Env, Dir),
        %% (exports go to the temporary folder as well)
        Cfg = lyn_config:load_file(filename:join("examples", Name)),
        try Fun(lyn_test:new(lyn_project:load(Cfg#lyn_config{storage_dir = list_to_binary(filename:join(Dir, "storage"))})))
        after
            os:unsetenv(Env),
            lyn_db:close(),
            file:del_dir_r(Dir)
        end
    end}.

%% {Status, Result, Client}
call(Client, Fqn, Args) ->
    #{status := S, json := J, client := C} = lyn_test:rpc(Client, Fqn, Args),
    {S, case J of #{<<"result">> := R} -> R; _ -> undefined end, C}.

id_of(Table, Column, Value) ->
    #{<<"id">> := Id} = lyn_query:first(lyn_query:where(lyn_query:from(Table), Column, Value)),
    Id.

kanban_test_() ->
    demo("kanban", "KANBAN_DATA_DIR", fun(Visitor) ->
        %% The first visit is the demo's admin; who signed out is nobody
        {200, _, _} = call(Visitor, <<"kanban_actions:load_insights">>, [<<>>]),
        {200, _, Out} = call(Visitor, <<"kanban_actions:sign_out_user">>, []),
        [?assertMatch({401, _, _}, call(Out, <<"kanban_actions:", F/binary>>, A)) || {F, A} <- [
            {<<"load_insights">>, [<<>>]}, {<<"get_task_detail">>, [1]}, {<<"load_sprints_overview">>, [<<>>]}]],
        %% Marked -rpc, but no page calls it in the browser: not there for anybody
        {404, _, _} = call(Visitor, <<"kanban_actions:load_board">>, [<<>>]),

        %% A member can't do what leads do
        Tasks = lyn_query:count(lyn_query:from(<<"tasks">>)),
        {200, _, Member} = call(Visitor, <<"kanban_actions:switch_user">>, [id_of(<<"users">>, <<"role">>, <<"member">>)]),
        {200, _, _} = call(Member, <<"kanban_actions:load_insights">>, [<<>>]),
        {200, Refused, _} = call(Member, <<"kanban_actions:delete_task">>, [1]),
        ?assertMatch(#{<<"ok">> := false}, Refused),
        ?assertEqual(Tasks, lyn_query:count(lyn_query:from(<<"tasks">>))),

        %% A job is for who started it
        LeadId = id_of(<<"users">>, <<"role">>, <<"lead">>),
        {200, _, Lead} = call(Visitor, <<"kanban_actions:switch_user">>, [LeadId]),
        {200, #{<<"ok">> := true}, _} = call(Lead, <<"kanban_actions:dispatch_project_export">>, [1]),
        #{<<"job_id">> := Job} = lyn_query:first(lyn_query:order_by(lyn_query:where(lyn_query:from(<<"kanban_job_meta">>), <<"owner_id">>, LeadId), <<"job_id">>, <<"DESC">>)),
        {200, Mine, _} = call(Lead, <<"kanban_actions:load_job">>, [Job]),
        {200, Theirs, _} = call(Member, <<"kanban_actions:load_job">>, [Job]),
        ?assertNotEqual(Mine, Theirs),
        ?assert(lists:member(Theirs, [undefined, null])),

        %% A new role counts in the session that is open already
        _ = lyn_query:update(lyn_query:where(lyn_query:from(<<"users">>), <<"id">>, LeadId), #{<<"role">> => <<"viewer">>}),
        ?assertMatch({200, #{<<"ok">> := false}, _}, call(Lead, <<"kanban_actions:delete_task">>, [1])),
        ?assertEqual(Tasks, lyn_query:count(lyn_query:from(<<"tasks">>)))
    end).

roster_test_() ->
    demo("roster", "ROSTER_DATA_DIR", fun(Visitor) ->
        {200, _, Out} = call(Visitor, <<"roster_actions:sign_out_employee">>, []),
        ?assertMatch({401, _, _}, call(Out, <<"roster_actions:list_week_roster">>, [<<"2026-12-14">>])),

        %% Staff can't publish what only managers and leads do
        StaffId = id_of(<<"employees">>, <<"role">>, <<"staff">>),
        {200, #{<<"ok">> := true}, Staff} = call(Visitor, <<"roster_actions:switch_persona">>, [StaffId]),
        {200, _, _} = call(Staff, <<"roster_actions:list_week_roster">>, [<<"2026-12-14">>]),
        Drafts = fun() -> lyn_query:count(lyn_query:where(lyn_query:from(<<"shifts">>), <<"status">>, <<"draft">>)) end,
        Before = Drafts(),
        ?assertMatch({200, #{<<"ok">> := false}, _}, call(Staff, <<"roster_actions:publish_week">>, [<<"2026-12-14">>])),
        ?assertEqual(Before, Drafts()),

        %% Switched off while signed in: nobody from the next request on, and nobody can become them
        _ = lyn_query:update(lyn_query:where(lyn_query:from(<<"employees">>), <<"id">>, StaffId), #{<<"active">> => 0}),
        ?assertMatch({401, _, _}, call(Staff, <<"roster_actions:list_week_roster">>, [<<"2026-12-14">>])),
        ?assertMatch({200, #{<<"ok">> := false}, _}, call(Visitor, <<"roster_actions:switch_persona">>, [StaffId]))
    end).
