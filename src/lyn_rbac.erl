-module(lyn_rbac).

%% Roles and user groups that administrators make in the Admin Console's Access Control tab, kept in the app's
%% database (the same tables as every Lyn port):
%%   lyn_permission_objects  permission objects made in the console (key, label, category, description)
%%   lyn_roles, lyn_role_permissions          a role and the permission keys it grants (`tasks.*` and `*` work)
%%   lyn_user_groups, lyn_user_group_members, lyn_group_roles   groups of users, and the roles a group has
%%   lyn_user_roles                           roles given to one user
%% A user gets the roles of their groups, their own roles, and the role whose slug is their `role`.
%% lyn_permissions:grants_for/1 adds what these roles grant to what the code gives.
%%
%% The permission objects the console lists come from the code too: `permission="key"` on a tag,
%% `-permission(<<"key">>)`, `can(<<"key">>)`, `is_allowed(<<"key">>)` and `lyn_permissions:allowed(<<"key">>)` in
%% .lyne files, and lyn_permissions:define/2.

-include("lyn.hrl").

-export([ensure_tables/0, has_tables/0, db_grants/1,
         discover/1, list_roles/0, list_groups/0, get_role/1, get_group/1,
         save_permission/4, delete_permission/1,
         save_role/5, delete_role/1, save_group/6, delete_group/1,
         inspect_user/1, matches/2, split_keys/1]).

-define(ROLES, <<"lyn_roles">>).

has_tables() ->
    try lyn_db:is_connected() andalso lists:member(?ROLES, lyn_db:tables()) andalso lists:member(<<"lyn_role_permissions">>, lyn_db:tables())
    catch _:_ -> false
    end.

ensure_tables() ->
    lyn_db:is_connected() orelse error({rbac, <<"No database connected. Connect one with lyn_db:connect/1 (or \"database\" in lyn.json) to manage roles and user groups.">>}),
    lists:foreach(fun lyn_db:exec_raw/1, [
        <<"CREATE TABLE IF NOT EXISTS lyn_permission_objects (id INTEGER PRIMARY KEY AUTOINCREMENT, perm_key TEXT NOT NULL UNIQUE, "
          "label TEXT NOT NULL DEFAULT '', category TEXT NOT NULL DEFAULT 'General', description TEXT, is_custom INTEGER NOT NULL DEFAULT 1, "
          "created_at TEXT, updated_at TEXT)">>,
        <<"CREATE TABLE IF NOT EXISTS lyn_roles (id INTEGER PRIMARY KEY AUTOINCREMENT, slug TEXT NOT NULL UNIQUE, name TEXT NOT NULL, "
          "description TEXT, is_system INTEGER NOT NULL DEFAULT 0, created_at TEXT, updated_at TEXT)">>,
        <<"CREATE TABLE IF NOT EXISTS lyn_role_permissions (id INTEGER PRIMARY KEY AUTOINCREMENT, role_id INTEGER NOT NULL, "
          "permission_key TEXT NOT NULL, UNIQUE (role_id, permission_key))">>,
        <<"CREATE TABLE IF NOT EXISTS lyn_user_groups (id INTEGER PRIMARY KEY AUTOINCREMENT, slug TEXT NOT NULL UNIQUE, name TEXT NOT NULL, "
          "description TEXT, created_at TEXT, updated_at TEXT)">>,
        <<"CREATE TABLE IF NOT EXISTS lyn_user_group_members (id INTEGER PRIMARY KEY AUTOINCREMENT, group_id INTEGER NOT NULL, "
          "user_id TEXT NOT NULL, UNIQUE (group_id, user_id))">>,
        <<"CREATE TABLE IF NOT EXISTS lyn_group_roles (id INTEGER PRIMARY KEY AUTOINCREMENT, group_id INTEGER NOT NULL, "
          "role_id INTEGER NOT NULL, UNIQUE (group_id, role_id))">>,
        <<"CREATE TABLE IF NOT EXISTS lyn_user_roles (id INTEGER PRIMARY KEY AUTOINCREMENT, user_id TEXT NOT NULL, "
          "role_id INTEGER NOT NULL, UNIQUE (user_id, role_id))">>
    ]),
    ok.

%% What the database's roles grant this user (lowercase keys)
db_grants(User) when is_map(User) ->
    case has_tables() of
        false -> [];
        true ->
            case role_ids(User) of
                [] -> [];
                Ids ->
                    In = iolist_to_binary(lists:join(<<",">>, [integer_to_binary(I) || I <- Ids])),
                    norm_list([K || #{<<"permission_key">> := K} <- lyn_db:query(
                        <<"SELECT permission_key FROM lyn_role_permissions WHERE role_id IN (", In/binary, ")">>, [])])
            end
    end;
db_grants(_) -> [].

role_ids(User) ->
    Uid = case maps:get(<<"id">>, User, maps:get(id, User, maps:get(<<"sub">>, User, undefined))) of
        undefined -> undefined;
        null -> undefined;
        V -> text(V)
    end,
    FromUser = case Uid of
        undefined -> [];
        _ ->
            [R || #{<<"role_id">> := R} <- lyn_db:query(
                <<"SELECT gr.role_id FROM lyn_user_group_members m JOIN lyn_group_roles gr ON gr.group_id = m.group_id WHERE m.user_id = ?">>, [Uid])]
            ++ [R || #{<<"role_id">> := R} <- lyn_db:query(<<"SELECT role_id FROM lyn_user_roles WHERE user_id = ?">>, [Uid])]
    end,
    FromRole = case maps:get(<<"role">>, User, maps:get(role, User, undefined)) of
        Role when is_binary(Role), Role =/= <<>> ->
            [I || #{<<"id">> := I} <- lyn_db:query(<<"SELECT id FROM lyn_roles WHERE slug = ?">>, [string:lowercase(string:trim(Role))])];
        _ -> []
    end,
    lists:usort([I || I <- FromUser ++ FromRole, is_integer(I)]).

%% ---------------------------------------------------------------------------------------------
%% The permission objects of the project

discover(#{config := Cfg} = Project) ->
    Root = filename:absname(binary_to_list(Cfg#lyn_config.root)),
    Rel = fun(F) ->
        P = unicode:characters_to_binary(filename:absname(F)),
        case string:prefix(P, <<(unicode:characters_to_binary(Root))/binary, "/">>) of nomatch -> P; R -> R end
    end,
    Files = case maps:get(files, Project, undefined) of undefined -> lyn_project:find_lyne_files(Cfg); Fs -> Fs end,
    FromFiles = lists:flatmap(fun(F) ->
        case file:read_file(F) of
            {ok, Code} -> scan(Code, Rel(F));
            _ -> []
        end
    end, Files),
    FromMeta = lists:flatmap(fun(#{file := File, meta := Meta}) ->
        [{P, #{<<"kind">> => <<"component_attr">>, <<"tag">> => <<"-permission(...)">>, <<"component">> => maps:get(name, C, <<>>),
               <<"file">> => Rel(File), <<"line">> => maps:get(line, C, 0)}, #{}}
         || C <- maps:get(components, Meta, []), P <- maps:get(permission, C, [])]
        ++ [{P, #{<<"kind">> => <<"function_attr">>, <<"tag">> => <<"-permission(...)">>, <<"component">> => maps:get(name, F, <<>>),
                  <<"file">> => Rel(File), <<"line">> => maps:get(line, F, 0)}, #{}}
            || F <- maps:get(server_functions, Meta, []), P <- maps:get(permission, F, [])]
    end, maps:get(compiled, Project, [])),
    Defined = [{K, #{<<"kind">> => <<"defined">>, <<"tag">> => <<"lyn_permissions:define/2">>}, Info}
               || {K, Info} <- lyn_permissions:defined()],
    Custom = case lyn_db:is_connected() andalso lists:member(<<"lyn_permission_objects">>, safe_tables()) of
        true ->
            [{K, #{<<"kind">> => <<"custom">>, <<"tag">> => <<"Admin Custom">>},
              #{label => text(maps:get(<<"label">>, R, <<>>)), category => text(maps:get(<<"category">>, R, <<>>)),
                description => text(maps:get(<<"description">>, R, <<>>)), custom => true}}
             || #{<<"perm_key">> := K} = R <- lyn_db:query(<<"SELECT * FROM lyn_permission_objects ORDER BY perm_key">>, [])];
        false -> []
    end,
    Catalog = lists:foldl(fun({Raw, Source, Info}, Acc) ->
        lists:foldl(fun(Key, A) -> add(Key, Source, Info, A) end, Acc, split_keys(text(Raw)))
    end, #{}, FromFiles ++ FromMeta ++ Defined ++ Custom),
    List = [E#{<<"sources">> => lists:reverse(maps:get(<<"sources">>, E))} || E <- maps:values(Catalog)],
    lists:sort(fun(A, B) ->
        {string:lowercase(maps:get(<<"category">>, A)), maps:get(<<"key">>, A)} =< {string:lowercase(maps:get(<<"category">>, B)), maps:get(<<"key">>, B)}
    end, List).

add(Key, Source, Info, Acc) ->
    Label = maps:get(label, Info, <<>>),
    Category = maps:get(category, Info, <<>>),
    Description = maps:get(description, Info, <<>>),
    Custom = maps:get(custom, Info, false),
    E0 = maps:get(Key, Acc, #{<<"key">> => Key, <<"label">> => humanize_key(Key), <<"category">> => category_of(Key),
                              <<"description">> => <<>>, <<"isCustom">> => false, <<"custom">> => false, <<"sources">> => []}),
    E1 = case Label =/= <<>> andalso maps:get(<<"label">>, E0) =:= humanize_key(Key) of true -> E0#{<<"label">> => Label}; false -> E0 end,
    E2 = case Category =/= <<>> andalso maps:get(<<"category">>, E1) =:= category_of(Key) of true -> E1#{<<"category">> => Category}; false -> E1 end,
    E3 = case Description =/= <<>> andalso maps:get(<<"description">>, E2) =:= <<>> of true -> E2#{<<"description">> => Description}; false -> E2 end,
    E4 = case Custom of true -> E3#{<<"isCustom">> => true, <<"custom">> => true}; false -> E3 end,
    Sources = maps:get(<<"sources">>, E4),
    Acc#{Key => E4#{<<"sources">> => case lists:member(Source, Sources) of true -> Sources; false -> [Source | Sources] end}}.

%% permission="key" on tags, and the calls that check a key
scan(Code, File) ->
    Tags = case re:run(Code, <<"<([A-Za-z][A-Za-z0-9_.:-]*)\\b[^>]*?\\bpermission\\s*=\\s*(?:\"([^\"]+)\"|'([^']+)')">>,
                       [global, dotall, {capture, all, index}]) of
        {match, Ms} ->
            [begin
                 Tag = binary:part(Code, TS, TL),
                 Val = case VL > 0 of true -> binary:part(Code, VS, VL); false -> part(Code, Alt) end,
                 Comp = case Tag of <<C, _/binary>> when C >= $A, C =< $Z -> true; _ -> false end,
                 {Val, #{<<"kind">> => case Comp of true -> <<"jsx_component">>; false -> <<"jsx_tag">> end,
                         <<"tag">> => <<"<", Tag/binary, " permission>">>, <<"file">> => File, <<"line">> => line_at(Code, S)}, #{}}
             end || [{S, _}, {TS, TL}, {VS, VL} | Alt] <- Ms];
        nomatch -> []
    end,
    Calls = case re:run(Code, <<"\\b(can|is_allowed|lyn_permissions:allowed|lyn_permissions:require)\\s*\\(\\s*(?:<<\\s*)?\"([^\"]+)\"">>,
                        [global, {capture, all, index}]) of
        {match, Ms2} ->
            [begin
                 Fn = binary:part(Code, FS, FL),
                 Kind = case Fn of <<"lyn_permissions:", _/binary>> -> <<"component_body">>; _ -> <<"jsx_flow">> end,
                 {binary:part(Code, VS, VL), #{<<"kind">> => Kind, <<"tag">> => <<Fn/binary, "()">>, <<"file">> => File, <<"line">> => line_at(Code, S)}, #{}}
             end || [{S, _}, {FS, FL}, {VS, VL}] <- Ms2];
        nomatch -> []
    end,
    Tags ++ Calls.

part(Code, [{S, L} | _]) when L > 0 -> binary:part(Code, S, L);
part(_, _) -> <<>>.

line_at(Code, Offset) -> length(binary:matches(binary:part(Code, 0, Offset), <<"\n">>)) + 1.

%% ---------------------------------------------------------------------------------------------
%% Roles, groups, custom permission objects

list_roles() ->
    case has_tables() of
        false -> [];
        true ->
            Perms = lists:foldl(fun(#{<<"role_id">> := R, <<"permission_key">> := K}, A) -> maps:update_with(R, fun(L) -> [K | L] end, [K], A) end,
                                #{}, lyn_db:query(<<"SELECT role_id, permission_key FROM lyn_role_permissions">>, [])),
            Groups = case lists:member(<<"lyn_group_roles">>, safe_tables()) of
                true -> lists:foldl(fun(#{<<"role_id">> := R, <<"group_id">> := G}, A) -> maps:update_with(R, fun(L) -> [G | L] end, [G], A) end,
                                    #{}, lyn_db:query(<<"SELECT role_id, group_id FROM lyn_group_roles">>, []));
                false -> #{}
            end,
            [begin
                 P = norm_list(maps:get(Id, Perms, [])),
                 G = lists:usort(maps:get(Id, Groups, [])),
                 #{<<"id">> => Id, <<"slug">> => maps:get(<<"slug">>, R), <<"name">> => maps:get(<<"name">>, R),
                   <<"description">> => text(maps:get(<<"description">>, R, <<>>)), <<"isSystem">> => maps:get(<<"is_system">>, R, 0) =:= 1,
                   <<"permissions">> => P, <<"permissionCount">> => length(P), <<"groupIds">> => G, <<"groupCount">> => length(G)}
             end || #{<<"id">> := Id} = R <- lyn_db:query(<<"SELECT * FROM lyn_roles ORDER BY name">>, [])]
    end.

get_role(Id) ->
    case [R || #{<<"id">> := I} = R <- list_roles(), I =:= Id] of [R | _] -> R; [] -> undefined end.

list_groups() ->
    case lyn_db:is_connected() andalso lists:member(<<"lyn_user_groups">>, safe_tables()) of
        false -> [];
        true ->
            Roles = maps:from_list([{maps:get(<<"id">>, R), R} || R <- list_roles()]),
            RoleIds = lists:foldl(fun(#{<<"group_id">> := G, <<"role_id">> := R}, A) -> maps:update_with(G, fun(L) -> [R | L] end, [R], A) end,
                                  #{}, lyn_db:query(<<"SELECT group_id, role_id FROM lyn_group_roles">>, [])),
            Members = lists:foldl(fun(#{<<"group_id">> := G, <<"user_id">> := U}, A) -> maps:update_with(G, fun(L) -> [text(U) | L] end, [text(U)], A) end,
                                  #{}, lyn_db:query(<<"SELECT group_id, user_id FROM lyn_user_group_members">>, [])),
            [begin
                 Rids = lists:usort(maps:get(Gid, RoleIds, [])),
                 Mids = lists:usort(maps:get(Gid, Members, [])),
                 RoleObjs = [maps:with([<<"id">>, <<"slug">>, <<"name">>, <<"permissionCount">>], maps:get(R, Roles)) || R <- Rids, maps:is_key(R, Roles)],
                 Eff = norm_list(lists:append([maps:get(<<"permissions">>, maps:get(R, Roles)) || R <- Rids, maps:is_key(R, Roles)])),
                 #{<<"id">> => Gid, <<"slug">> => maps:get(<<"slug">>, G), <<"name">> => maps:get(<<"name">>, G),
                   <<"description">> => text(maps:get(<<"description">>, G, <<>>)), <<"roleIds">> => Rids, <<"roles">> => RoleObjs,
                   <<"memberIds">> => Mids, <<"memberCount">> => length(Mids), <<"effectivePermissions">> => Eff}
             end || #{<<"id">> := Gid} = G <- lyn_db:query(<<"SELECT * FROM lyn_user_groups ORDER BY name">>, [])]
    end.

get_group(Id) ->
    case [G || #{<<"id">> := I} = G <- list_groups(), I =:= Id] of [G | _] -> G; [] -> undefined end.

save_permission(Key0, Label0, Category0, Description0) ->
    ensure_tables(),
    Key = norm(Key0),
    (Key =/= <<>> andalso re:run(Key, <<"^[a-z0-9*][a-z0-9._:*-]{0,188}$">>) =/= nomatch)
        orelse error({rbac, <<"Invalid permission key '", (text(Key0))/binary, "'. Use lowercase letters, numbers, dots, colons, underscores, or hyphens (e.g. 'tasks.delete').">>}),
    Label = case string:trim(text(Label0)) of <<>> -> humanize_key(Key); L -> L end,
    Category = case string:trim(text(Category0)) of <<>> -> category_of(Key); C -> C end,
    Description = string:trim(text(Description0)),
    Now = now_text(),
    case lyn_db:query_one(<<"SELECT id FROM lyn_permission_objects WHERE perm_key = ?">>, [Key]) of
        #{<<"id">> := Id} ->
            lyn_db:execute(<<"UPDATE lyn_permission_objects SET label = ?, category = ?, description = ?, updated_at = ? WHERE id = ?">>,
                           [Label, Category, Description, Now, Id]);
        _ ->
            lyn_db:execute(<<"INSERT INTO lyn_permission_objects (perm_key, label, category, description, is_custom, created_at) VALUES (?, ?, ?, ?, 1, ?)">>,
                           [Key, Label, Category, Description, Now])
    end,
    #{<<"key">> => Key, <<"label">> => Label, <<"category">> => Category, <<"description">> => Description, <<"isCustom">> => true}.

delete_permission(Key0) ->
    ensure_tables(),
    case norm(Key0) of
        <<>> -> false;
        Key ->
            #{changes := N} = lyn_db:execute(<<"DELETE FROM lyn_permission_objects WHERE perm_key = ?">>, [Key]),
            lyn_db:execute(<<"DELETE FROM lyn_role_permissions WHERE permission_key = ?">>, [Key]),
            N > 0
    end.

%% A new role (Id undefined) or a change to one
save_role(Id, Name0, Slug0, Description, Permissions) ->
    ensure_tables(),
    Name = string:trim(text(Name0)),
    Name =:= <<>> andalso error({rbac, <<"Role name is required.">>}),
    Slug = slug(case Slug0 of undefined -> Name; <<>> -> Name; S -> S end),
    Clash = lyn_db:query_one(<<"SELECT id FROM lyn_roles WHERE slug = ?">>, [Slug]),
    RoleId = case Id of
        undefined ->
            Clash =:= undefined orelse error({rbac, <<"Role slug '", Slug/binary, "' already exists.">>}),
            lyn_db:insert_get_id(<<"INSERT INTO lyn_roles (slug, name, description, is_system, created_at) VALUES (?, ?, ?, 0, ?)">>,
                                 [Slug, Name, string:trim(text(Description)), now_text()]);
        _ ->
            get_role(Id) =/= undefined orelse error({rbac, iolist_to_binary(io_lib:format("Role #~p not found.", [Id]))}),
            case Clash of
                #{<<"id">> := Other} when Other =/= Id, Slug0 =/= undefined -> error({rbac, <<"Role slug '", Slug/binary, "' is already in use.">>});
                _ -> ok
            end,
            case Slug0 of
                undefined -> lyn_db:execute(<<"UPDATE lyn_roles SET name = ?, description = ?, updated_at = ? WHERE id = ?">>,
                                            [Name, string:trim(text(Description)), now_text(), Id]);
                _ -> lyn_db:execute(<<"UPDATE lyn_roles SET name = ?, slug = ?, description = ?, updated_at = ? WHERE id = ?">>,
                                    [Name, Slug, string:trim(text(Description)), now_text(), Id])
            end,
            Id
    end,
    lyn_db:transaction(fun() ->
        lyn_db:execute(<<"DELETE FROM lyn_role_permissions WHERE role_id = ?">>, [RoleId]),
        [lyn_db:execute(<<"INSERT INTO lyn_role_permissions (role_id, permission_key) VALUES (?, ?)">>, [RoleId, K]) || K <- norm_list(Permissions)]
    end),
    get_role(RoleId).

delete_role(Id) ->
    ensure_tables(),
    lyn_db:execute(<<"DELETE FROM lyn_role_permissions WHERE role_id = ?">>, [Id]),
    lyn_db:execute(<<"DELETE FROM lyn_group_roles WHERE role_id = ?">>, [Id]),
    lyn_db:execute(<<"DELETE FROM lyn_user_roles WHERE role_id = ?">>, [Id]),
    #{changes := N} = lyn_db:execute(<<"DELETE FROM lyn_roles WHERE id = ?">>, [Id]),
    N > 0.

save_group(Id, Name0, Slug0, Description, RoleIds, MemberIds) ->
    ensure_tables(),
    Name = string:trim(text(Name0)),
    Name =:= <<>> andalso error({rbac, <<"User group name is required.">>}),
    Slug = slug(case Slug0 of undefined -> Name; <<>> -> Name; S -> S end),
    Clash = lyn_db:query_one(<<"SELECT id FROM lyn_user_groups WHERE slug = ?">>, [Slug]),
    GroupId = case Id of
        undefined ->
            Clash =:= undefined orelse error({rbac, <<"User group slug '", Slug/binary, "' already exists.">>}),
            lyn_db:insert_get_id(<<"INSERT INTO lyn_user_groups (slug, name, description, created_at) VALUES (?, ?, ?, ?)">>,
                                 [Slug, Name, string:trim(text(Description)), now_text()]);
        _ ->
            get_group(Id) =/= undefined orelse error({rbac, iolist_to_binary(io_lib:format("User group #~p not found.", [Id]))}),
            case Clash of
                #{<<"id">> := Other} when Other =/= Id, Slug0 =/= undefined -> error({rbac, <<"User group slug '", Slug/binary, "' is already in use.">>});
                _ -> ok
            end,
            case Slug0 of
                undefined -> lyn_db:execute(<<"UPDATE lyn_user_groups SET name = ?, description = ?, updated_at = ? WHERE id = ?">>,
                                            [Name, string:trim(text(Description)), now_text(), Id]);
                _ -> lyn_db:execute(<<"UPDATE lyn_user_groups SET name = ?, slug = ?, description = ?, updated_at = ? WHERE id = ?">>,
                                    [Name, Slug, string:trim(text(Description)), now_text(), Id])
            end,
            Id
    end,
    lyn_db:transaction(fun() ->
        lyn_db:execute(<<"DELETE FROM lyn_group_roles WHERE group_id = ?">>, [GroupId]),
        [lyn_db:execute(<<"INSERT INTO lyn_group_roles (group_id, role_id) VALUES (?, ?)">>, [GroupId, R]) || R <- lists:usort([R || R <- RoleIds, is_integer(R), R > 0])],
        lyn_db:execute(<<"DELETE FROM lyn_user_group_members WHERE group_id = ?">>, [GroupId]),
        [lyn_db:execute(<<"INSERT INTO lyn_user_group_members (group_id, user_id) VALUES (?, ?)">>, [GroupId, U])
         || U <- lists:usort([string:trim(text(M)) || M <- MemberIds]), U =/= <<>>]
    end),
    get_group(GroupId).

delete_group(Id) ->
    ensure_tables(),
    lyn_db:execute(<<"DELETE FROM lyn_group_roles WHERE group_id = ?">>, [Id]),
    lyn_db:execute(<<"DELETE FROM lyn_user_group_members WHERE group_id = ?">>, [Id]),
    #{changes := N} = lyn_db:execute(<<"DELETE FROM lyn_user_groups WHERE id = ?">>, [Id]),
    N > 0.

%% A user's groups, roles (and why they have them) and the permissions they get, from the users table when there is one
inspect_user(UserId) ->
    Uid = text(UserId),
    Row = case lists:member(<<"users">>, safe_tables()) of
        true -> lyn_db:query_one(<<"SELECT * FROM users WHERE CAST(id AS TEXT) = ?">>, [Uid]);
        false -> undefined
    end,
    User = case Row of
        #{} = R -> maps:with([<<"id">>, <<"name">>, <<"email">>, <<"role">>, <<"permissions">>], R);
        _ -> #{<<"id">> => UserId}
    end,
    AllRoles = maps:from_list([{maps:get(<<"id">>, R), R} || R <- list_roles()]),
    MyGroups = [G || G <- list_groups(), lists:member(Uid, maps:get(<<"memberIds">>, G))],
    Sources0 = lists:foldl(fun(G, A) ->
        lists:foldl(fun(R, A2) -> maps:update_with(R, fun(L) -> L ++ [<<"group: ", (maps:get(<<"name">>, G))/binary>>] end,
                                                   [<<"group: ", (maps:get(<<"name">>, G))/binary>>], A2) end, A, maps:get(<<"roleIds">>, G))
    end, #{}, MyGroups),
    Sources1 = case lists:member(<<"lyn_user_roles">>, safe_tables()) of
        true -> lists:foldl(fun(#{<<"role_id">> := R}, A) -> maps:update_with(R, fun(L) -> L ++ [<<"direct assignment">>] end, [<<"direct assignment">>], A) end,
                            Sources0, lyn_db:query(<<"SELECT role_id FROM lyn_user_roles WHERE user_id = ?">>, [Uid]));
        false -> Sources0
    end,
    Sources = case string:lowercase(string:trim(text(maps:get(<<"role">>, User, <<>>)))) of
        <<>> -> Sources1;
        Slug -> lists:foldl(fun(#{<<"id">> := Rid, <<"slug">> := S}, A) when S =:= Slug ->
                                    maps:update_with(Rid, fun(L) -> L ++ [<<"user.role (", Slug/binary, ")">>] end, [<<"user.role (", Slug/binary, ")">>], A);
                               (_, A) -> A
                            end, Sources1, maps:values(AllRoles))
    end,
    Roles = [#{<<"id">> => Rid, <<"slug">> => maps:get(<<"slug">>, R), <<"name">> => maps:get(<<"name">>, R),
               <<"sources">> => lists:usort(Src), <<"permissions">> => maps:get(<<"permissions">>, R)}
             || {Rid, Src} <- lists:sort(maps:to_list(Sources)), R <- [maps:get(Rid, AllRoles, undefined)], R =/= undefined],
    #{user => User,
      groups => [maps:with([<<"id">>, <<"slug">>, <<"name">>], G) || G <- MyGroups],
      roles => Roles,
      permissions => lyn_permissions:grants_for(User)}.

%% ---------------------------------------------------------------------------------------------

matches(Granted, Needed) ->
    G = norm(Granted),
    N = norm(Needed),
    G =/= <<>> andalso N =/= <<>> andalso
        (G =:= <<"*">> orelse G =:= N orelse wildcard(G, N, <<".*">>) orelse wildcard(G, N, <<":*">>)).

wildcard(G, N, Suffix) ->
    S = byte_size(Suffix),
    byte_size(G) > S andalso binary:part(G, byte_size(G) - S, S) =:= Suffix
        andalso string:prefix(N, binary:part(G, 0, byte_size(G) - 1)) =/= nomatch.

split_keys(Raw) ->
    lists:usort([K || P <- re:split(Raw, <<"[|,]+">>), K <- [norm(P)], K =/= <<>>]).

norm(K) -> string:lowercase(string:trim(text(K))).

norm_list(L) -> lists:usort([K || X <- L, is_binary(X) orelse is_list(X), K <- [norm(X)], K =/= <<>>]).

category_of(<<"*">>) -> <<"System">>;
category_of(Key) ->
    case re:run(Key, <<"^([^.:]+)[.:]">>, [{capture, [1], binary}]) of
        {match, [P]} -> humanize_word(P);
        nomatch -> <<"General">>
    end.

humanize_key(<<"*">>) -> <<"Full Access (All Permissions)">>;
humanize_key(Key) ->
    iolist_to_binary(lists:join(<<" — "/utf8>>, [humanize_word(P) || P <- re:split(Key, <<"[.:]+">>), P =/= <<>>])).

humanize_word(W) ->
    Spaced = re:replace(re:replace(W, <<"([a-z])([A-Z])">>, <<"\\1 \\2">>, [global, {return, binary}]), <<"[_-]">>, <<" ">>, [global, {return, binary}]),
    Words = [X || X <- binary:split(string:lowercase(string:trim(Spaced)), <<" ">>, [global]), X =/= <<>>],
    iolist_to_binary(lists:join(<<" ">>, [<<(string:uppercase(binary:part(X, 0, 1)))/binary, (binary:part(X, 1, byte_size(X) - 1))/binary>> || X <- Words])).

slug(Text) ->
    case string:trim(string:lowercase(re:replace(text(Text), <<"[^a-zA-Z0-9]+">>, <<"_">>, [global, {return, binary}])), both, "_") of
        <<>> -> <<"custom">>;
        S -> S
    end.

now_text() ->
    list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}])).

safe_tables() ->
    try lyn_db:tables() catch _:_ -> [] end.

text(B) when is_binary(B) -> B;
text(I) when is_integer(I) -> integer_to_binary(I);
text(null) -> <<>>;
text(undefined) -> <<>>;
text(A) when is_atom(A) -> atom_to_binary(A, utf8);
text(L) when is_list(L) -> try unicode:characters_to_binary(L) catch _:_ -> <<>> end;
text(F) when is_float(F) -> float_to_binary(F, [short]);
text(_) -> <<>>.
