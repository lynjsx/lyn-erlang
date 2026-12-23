-module(lyn_rbac_tests).
-include_lib("eunit/include/eunit.hrl").

%% Access Control's own module: the permission objects found in the code, roles and groups in the database
%% (made, changed, clashing, deleted), what a user gets and why, and a database that isn't there or isn't one.

-define(PAGE, <<"-page(\"/\").
index() ->
    <main>
        <button permission=\"Tasks.Delete\">Delete</button>
        <Panel permission='reports.view|reports.export'>x</Panel>
        <a href=\"/\" permission=\"\">none</a>
        {case can(<<\"billing.refund\">>) of true -> <p>refund</p>; false -> <<>> end}
        {case is_allowed(\"billing:void\") of true -> <p>void</p>; false -> <<>> end}
    </main>.

-rpc.
-permission(<<\"notes.secret\">>).
secret() ->
    lyn_permissions:require(<<\"notes.read, notes.list\">>),
    lyn_permissions:allowed(<<\"Notes.Write\">>).
">>).

-define(COMPONENT, <<"-component.
panel(#{children := C}) -> <div>{C}</div>.
">>).

-define(GUARDED, <<"-page(\"/guarded\").
-permission(<<\"panel.open\">>).
guarded() -> <div>x</div>.
">>).

with_project(Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    try lyn_db:close() catch _:_ -> ok end,
    Dir = lyn_test:tmp_dir("rbac"),
    Files = #{"lyn.json" => <<"{\"name\": \"Rbac\"}">>, "ui/pages/index.lyne" => ?PAGE, "ui/components/panel.lyne" => ?COMPONENT, "ui/pages/guarded.lyne" => ?GUARDED,
              "ui/pages/unreadable.lyne" => <<"-page(\"/u\").\nu() -> <p>can(\"hidden.key\")</p>.\n">>},
    maps:foreach(fun(F, Text) -> P = filename:join(Dir, F), ok = filelib:ensure_dir(P), ok = file:write_file(P, Text) end, Files),
    Project = lyn_project:load(Dir),
    try Fun(Project, Dir)
    after
        lyn_permissions:clear(),
        lyn_state:clear_global(perm_defined),
        try lyn_db:close() catch _:_ -> ok end,
        file:del_dir_r(Dir)
    end.

with_db(Fun) ->
    with_project(fun(Project, Dir) ->
        {ok, _} = lyn_db:connect(filename:join(Dir, "app.sqlite")),
        Fun(Project, Dir)
    end).

err(Fun) ->
    try Fun(), no_error
    catch error:{rbac, Msg} -> Msg
    end.

%% ---------------------------------------------------------------------------------------------

no_database_test() ->
    with_project(fun(Project, Dir) ->
        ?assertNot(lyn_db:is_connected()),
        ?assertNot(lyn_rbac:has_tables()),
        ?assertEqual([], lyn_rbac:list_roles()),
        ?assertEqual([], lyn_rbac:list_groups()),
        ?assertEqual(undefined, lyn_rbac:get_role(1)),
        ?assertEqual([], lyn_rbac:db_grants(#{<<"id">> => 1, <<"role">> => <<"admin">>})),
        ?assertEqual([], lyn_rbac:db_grants(undefined)),
        ?assertMatch(<<"No database connected.", _/binary>>, err(fun() -> lyn_rbac:save_role(undefined, <<"A">>, undefined, <<>>, []) end)),
        ?assertMatch(<<"No database connected.", _/binary>>, err(fun() -> lyn_rbac:delete_group(1) end)),
        %% Found in the code all the same
        ?assert(length(lyn_rbac:discover(Project)) > 0),
        %% A database file that isn't a database: no tables, not a crash
        Junk = filename:join(Dir, "junk.sqlite"),
        ok = file:write_file(Junk, binary:copy(<<"not sqlite ">>, 200)),
        {ok, _} = lyn_db:connect(Junk),
        ?assertNot(lyn_rbac:has_tables()),
        ?assertEqual([], lyn_rbac:list_groups())
    end).

discover_test() ->
    with_db(fun(Project, Dir) ->
        lyn_permissions:define(<<"Defined.Key">>, #{label => <<"Given label">>, category => <<"Given">>, description => <<"From code">>}),
        lyn_rbac:save_permission(<<"custom.thing">>, <<"Custom 🎉 </script>"/utf8>>, <<>>, <<"line\nbreak">>),
        lyn_rbac:save_permission(<<"tasks.delete">>, <<"Delete tasks">>, <<"Work">>, <<>>),
        %% A file that can't be read is skipped
        Unreadable = filename:join(Dir, "ui/pages/unreadable.lyne"),
        ok = file:change_mode(Unreadable, 8#000),
        Found = try lyn_rbac:discover(Project) after file:change_mode(Unreadable, 8#644) end,
        Keys = [K || #{<<"key">> := K} <- Found],
        [?assert(lists:member(K, Keys)) || K <- [<<"tasks.delete">>, <<"reports.view">>, <<"reports.export">>, <<"billing.refund">>, <<"billing:void">>,
                                                 <<"notes.secret">>, <<"notes.read">>, <<"notes.list">>, <<"notes.write">>, <<"panel.open">>,
                                                 <<"defined.key">>, <<"custom.thing">>]],
        ?assertNot(lists:member(<<"hidden.key">>, Keys)),
        ?assertNot(lists:member(<<>>, Keys)),
        By = maps:from_list([{K, P} || #{<<"key">> := K} = P <- Found]),
        #{<<"sources">> := DelSources} = Del = maps:get(<<"tasks.delete">>, By),
        ?assertMatch(#{<<"label">> := <<"Delete tasks">>, <<"category">> := <<"Work">>, <<"isCustom">> := true}, Del),
        ?assertMatch([#{<<"kind">> := <<"jsx_tag">>, <<"tag">> := <<"<button permission>">>, <<"file">> := <<"ui/pages/index.lyne">>, <<"line">> := 4},
                      #{<<"kind">> := <<"custom">>}], DelSources),
        ?assertMatch(#{<<"sources">> := [#{<<"kind">> := <<"jsx_component">>, <<"tag">> := <<"<Panel permission>">>, <<"line">> := 5}]}, maps:get(<<"reports.export">>, By)),
        ?assertMatch(#{<<"sources">> := [#{<<"kind">> := <<"jsx_flow">>, <<"tag">> := <<"can()">>, <<"line">> := 7}]}, maps:get(<<"billing.refund">>, By)),
        ?assertMatch(#{<<"category">> := <<"Billing">>, <<"label">> := <<"Billing — Void"/utf8>>}, maps:get(<<"billing:void">>, By)),
        ?assertMatch(#{<<"sources">> := [#{<<"kind">> := <<"component_body">>, <<"tag">> := <<"lyn_permissions:require()">>}]}, maps:get(<<"notes.read">>, By)),
        ?assertMatch(#{<<"sources">> := [#{<<"kind">> := <<"component_attr">>, <<"component">> := _}]}, maps:get(<<"panel.open">>, By)),
        ?assertMatch(#{<<"sources">> := [#{<<"kind">> := <<"component_attr">>, <<"component">> := <<"secret">>, <<"line">> := 13}]}, maps:get(<<"notes.secret">>, By)),
        ?assertMatch(#{<<"label">> := <<"Given label">>, <<"category">> := <<"Given">>, <<"description">> := <<"From code">>,
                       <<"sources">> := [#{<<"kind">> := <<"defined">>}]}, maps:get(<<"defined.key">>, By)),
        ?assertMatch(#{<<"label">> := <<"Custom 🎉 </script>"/utf8>>, <<"category">> := <<"Custom">>, <<"description">> := <<"line\nbreak">>,
                       <<"isCustom">> := true}, maps:get(<<"custom.thing">>, By)),
        %% Sorted by category, then key
        Cats = [string:lowercase(C) || #{<<"category">> := C} <- Found],
        ?assertEqual(lists:sort(Cats), Cats)
    end).

permissions_test() ->
    with_db(fun(_, _) ->
        ?assertMatch(#{<<"key">> := <<"reports.view">>, <<"label">> := <<"Reports — View"/utf8>>, <<"category">> := <<"Reports">>},
                     lyn_rbac:save_permission(<<" Reports.View ">>, <<>>, null, undefined)),
        %% Saved again: changed, not doubled
        ?assertMatch(#{<<"label">> := <<"See reports">>}, lyn_rbac:save_permission(<<"reports.view">>, "See reports", <<"Reports">>, <<>>)),
        ?assertEqual([1], [1 || #{<<"perm_key">> := <<"reports.view">>} <- lyn_db:query(<<"SELECT * FROM lyn_permission_objects">>, [])]),
        ?assertMatch(#{<<"label">> := <<"Full Access (All Permissions)">>, <<"category">> := <<"System">>}, lyn_rbac:save_permission(<<"*">>, <<>>, <<>>, <<>>)),
        ?assertMatch(#{<<"category">> := <<"General">>, <<"label">> := <<"Plain Key">>}, lyn_rbac:save_permission(<<"plain_key">>, <<>>, <<>>, <<>>)),
        [?assertMatch({K, <<"Invalid permission key", _/binary>>}, {K, err(fun() -> lyn_rbac:save_permission(K, <<>>, <<>>, <<>>) end)})
         || K <- [<<>>, <<"has space">>, <<".dot">>, <<"a", 0, "b">>, binary:copy(<<"a">>, 190), #{}, <<"ключ"/utf8>>]],
        ?assert(lyn_rbac:delete_permission(<<"Reports.View">>)),
        ?assertNot(lyn_rbac:delete_permission(<<"reports.view">>)),
        ?assertNot(lyn_rbac:delete_permission(<<"  ">>))
    end).

roles_test() ->
    with_db(fun(_, _) ->
        Odd = <<"Ed's \"crew\" 🎉 </script>"/utf8>>,
        #{<<"id">> := R1, <<"slug">> := <<"ed_s_crew_script">>, <<"permissions">> := [<<"a.b">>, <<"c.*">>]} =
            lyn_rbac:save_role(undefined, Odd, undefined, <<" desc ">>, [<<"C.*">>, <<"a.b">>, <<"a.b">>, 5, <<>>, "a.b"]),
        ?assertMatch(#{<<"name">> := Odd, <<"description">> := <<"desc">>, <<"isSystem">> := false, <<"groupIds">> := []}, lyn_rbac:get_role(R1)),
        ?assertEqual(<<"Role name is required.">>, err(fun() -> lyn_rbac:save_role(undefined, <<"  ">>, undefined, <<>>, []) end)),
        ?assertEqual(<<"Role slug 'ed_s_crew_script' already exists.">>, err(fun() -> lyn_rbac:save_role(undefined, <<"x">>, <<"Ed's crew script">>, <<>>, []) end)),
        %% A name with nothing a slug can keep
        #{<<"slug">> := <<"custom">>} = lyn_rbac:save_role(undefined, <<"🎉"/utf8>>, <<>>, <<>>, []),
        #{<<"id">> := R2} = lyn_rbac:save_role(undefined, <<"Second">>, <<"second">>, <<>>, []),
        %% Changing: without a slug it keeps its own; with one it takes it, unless another role has it
        ?assertMatch(#{<<"slug">> := <<"ed_s_crew_script">>, <<"name">> := <<"Renamed">>, <<"permissions">> := []},
                     lyn_rbac:save_role(R1, <<"Renamed">>, undefined, <<>>, [])),
        ?assertMatch(#{<<"slug">> := <<"crew">>}, lyn_rbac:save_role(R1, <<"Renamed">>, <<"Crew">>, <<>>, [])),
        ?assertEqual(<<"Role slug 'second' is already in use.">>, err(fun() -> lyn_rbac:save_role(R1, <<"Renamed">>, <<"second">>, <<>>, []) end)),
        ?assertMatch(#{<<"slug">> := <<"second">>}, lyn_rbac:save_role(R2, <<"Second again">>, <<"second">>, <<>>, [])),
        ?assertEqual(<<"Role #999 not found.">>, err(fun() -> lyn_rbac:save_role(999, <<"Ghost">>, undefined, <<>>, []) end)),
        %% A role that goes leaves nothing behind, in the groups that had it either
        _ = lyn_rbac:save_group(undefined, <<"Both">>, <<"both">>, <<>>, [R1, R2], []),
        ?assert(lyn_rbac:delete_role(R2)),
        ?assertEqual([#{<<"role_id">> => R1}], lyn_db:query(<<"SELECT role_id FROM lyn_group_roles">>)),
        ?assertNot(lyn_rbac:delete_role(R2)),
        ?assertEqual(undefined, lyn_rbac:get_role(R2))
    end).

groups_test() ->
    with_db(fun(_, _) ->
        #{<<"id">> := R1} = lyn_rbac:save_role(undefined, <<"Viewers">>, undefined, <<>>, [<<"reports.view">>]),
        #{<<"id">> := R2} = lyn_rbac:save_role(undefined, <<"Writers">>, undefined, <<>>, [<<"reports.write">>, <<"reports.view">>]),
        Big = 9007199254740993,
        #{<<"id">> := G1} = G = lyn_rbac:save_group(undefined, <<"Team">>, undefined, <<>>, [R1, R2, R2], [5, <<" 6 ">>, Big, <<>>, "u-7", 5]),
        ?assertMatch(#{<<"slug">> := <<"team">>, <<"roleIds">> := [R1, R2], <<"memberIds">> := [<<"5">>, <<"6">>, <<"9007199254740993">>, <<"u-7">>],
                       <<"memberCount">> := 4, <<"effectivePermissions">> := [<<"reports.view">>, <<"reports.write">>]}, G),
        ?assertMatch(#{<<"groupIds">> := [G1], <<"groupCount">> := 1}, lyn_rbac:get_role(R1)),
        %% A role that isn't there is refused: a role made later could get its id, and the group its permissions
        [?assertEqual({R, <<"Role #", (integer_to_binary(R))/binary, " not found.">>},
                      {R, err(fun() -> lyn_rbac:save_group(undefined, <<"Later">>, undefined, <<>>, [R1, R], []) end)}) || R <- [0, -1, R2 + 1]],
        ?assertEqual([], [N || #{<<"name">> := <<"Later">> = N} <- lyn_rbac:list_groups()]),
        ?assertEqual(<<"User group name is required.">>, err(fun() -> lyn_rbac:save_group(undefined, null, undefined, <<>>, [], []) end)),
        ?assertEqual(<<"User group slug 'team' already exists.">>, err(fun() -> lyn_rbac:save_group(undefined, <<"Team">>, <<>>, <<>>, [], []) end)),
        #{<<"id">> := G2} = lyn_rbac:save_group(undefined, <<"Other">>, <<"other">>, <<>>, [], []),
        %% Changing it
        ?assertMatch(#{<<"slug">> := <<"team">>, <<"name">> := <<"Team A">>, <<"roleIds">> := [R1], <<"memberIds">> := []},
                     lyn_rbac:save_group(G1, <<"Team A">>, undefined, <<"d">>, [R1], [])),
        ?assertMatch(#{<<"slug">> := <<"team_a">>}, lyn_rbac:save_group(G1, <<"Team A">>, <<"Team A">>, <<"d">>, [R1], [5])),
        ?assertEqual(<<"User group slug 'other' is already in use.">>, err(fun() -> lyn_rbac:save_group(G1, <<"Team A">>, <<"other">>, <<>>, [], []) end)),
        ?assertEqual(<<"User group #404 not found.">>, err(fun() -> lyn_rbac:save_group(404, <<"Ghost">>, undefined, <<>>, [], []) end)),
        %% A role that went away leaves the group's list of roles, not its ids
        ?assert(lyn_rbac:delete_role(R1)),
        ?assertMatch(#{<<"roles">> := [], <<"effectivePermissions">> := []}, lyn_rbac:get_group(G1)),
        ?assert(lyn_rbac:delete_group(G1)),
        ?assertNot(lyn_rbac:delete_group(G1)),
        ?assertEqual(undefined, lyn_rbac:get_group(G1)),
        ?assertMatch(#{<<"id">> := G2}, lyn_rbac:get_group(G2))
    end).

%% What a user gets: from groups, from roles given to them, from their `role`; and why
grants_and_inspect_test() ->
    with_db(fun(_, _) ->
        ok = lyn_db:exec_raw(<<"CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT, password_hash TEXT, totp_secret TEXT)">>),
        _ = lyn_db:execute(<<"INSERT INTO users VALUES (1, 'Al', 'al@example.com', ' Editors ', 'hash', 'secret')">>, []),
        #{<<"id">> := _} = lyn_rbac:save_role(undefined, <<"Editors">>, undefined, <<>>, [<<"posts.*">>]),
        #{<<"id">> := Rv} = lyn_rbac:save_role(undefined, <<"Reviewers">>, undefined, <<>>, [<<"reviews.approve">>]),
        #{<<"id">> := Ad} = lyn_rbac:save_role(undefined, <<"Auditors">>, undefined, <<>>, [<<"audit:read">>]),
        _ = lyn_rbac:save_group(undefined, <<"Desk">>, undefined, <<>>, [Rv], [1]),
        _ = lyn_db:execute(<<"INSERT INTO lyn_user_roles (user_id, role_id) VALUES ('1', ?), ('1', 9999)">>, [Ad]),
        ?assertEqual([<<"audit:read">>, <<"posts.*">>, <<"reviews.approve">>], lyn_rbac:db_grants(#{<<"id">> => 1, <<"role">> => <<"editors">>})),
        ?assertEqual([<<"posts.*">>], lyn_rbac:db_grants(#{id => null, role => <<"Editors">>})),
        ?assertEqual([<<"audit:read">>, <<"reviews.approve">>], lyn_rbac:db_grants(#{<<"sub">> => <<"1">>})),
        ?assertEqual([], lyn_rbac:db_grants(#{<<"id">> => 2, <<"role">> => 5})),
        ?assertEqual([], lyn_rbac:db_grants(#{})),
        I = lyn_rbac:inspect_user(<<"1">>),
        ?assertEqual(#{<<"id">> => 1, <<"name">> => <<"Al">>, <<"email">> => <<"al@example.com">>, <<"role">> => <<" Editors ">>}, maps:get(user, I)),
        ?assertMatch([#{<<"name">> := <<"Desk">>}], maps:get(groups, I)),
        Why = maps:from_list([{N, S} || #{<<"name">> := N, <<"sources">> := S} <- maps:get(roles, I)]),
        ?assertEqual(#{<<"Editors">> => [<<"user.role (editors)">>], <<"Reviewers">> => [<<"group: Desk">>], <<"Auditors">> => [<<"direct assignment">>]}, Why),
        %% Someone who isn't in the users table
        ?assertMatch(#{user := #{<<"id">> := 77}, groups := [], roles := []}, lyn_rbac:inspect_user(77)),
        %% No users table at all
        ok = lyn_db:exec_raw(<<"DROP TABLE users">>),
        ?assertMatch(#{user := #{<<"id">> := <<"1">>}, roles := [#{<<"name">> := <<"Reviewers">>}, #{<<"name">> := <<"Auditors">>}]}, lyn_rbac:inspect_user(<<"1">>)),
        %% Tables made by hand, some missing
        ok = lyn_db:exec_raw(<<"DROP TABLE lyn_user_roles">>),
        ok = lyn_db:exec_raw(<<"DROP TABLE lyn_group_roles">>),
        ?assertMatch([#{<<"groupIds">> := []} | _], lyn_rbac:list_roles()),
        ?assertMatch(#{roles := []}, (fun() -> ok = lyn_db:exec_raw(<<"DROP TABLE lyn_user_groups">>), lyn_rbac:inspect_user(<<"1">>) end)())
    end).

matching_test() ->
    T = fun(G, N) -> lyn_rbac:matches(G, N) end,
    ?assert(T(<<"*">>, <<"anything.at.all">>)),
    ?assert(T(<<"Tasks.*">>, <<"tasks.delete">>)),
    ?assert(T(<<"tasks.*">>, <<"tasks.sub.deep">>)),
    ?assert(T(<<"billing:*">>, <<"billing:refund">>)),
    ?assert(T(" tasks.view ", <<"TASKS.VIEW">>)),
    ?assertNot(T(<<"tasks.*">>, <<"tasksx.delete">>)),
    ?assertNot(T(<<"tasks.*">>, <<"tasks">>)),
    ?assertNot(T(<<".*">>, <<"x">>)),
    ?assertNot(T(<<>>, <<"x">>)),
    ?assertNot(T(<<"x">>, <<>>)),
    ?assertNot(T(undefined, null)),
    ?assertNot(T(<<"a.b">>, <<"a.c">>)),
    ?assertEqual([<<"a.b">>, <<"c">>, <<"d:e">>], lyn_rbac:split_keys(<<" A.b | c,, d:e ,c|">>)),
    ?assertEqual([], lyn_rbac:split_keys(<<" | , ">>)),
    ?assert(T(1.5, <<"1.5">>)),
    ?assert(T(ok, <<"ok">>)).
