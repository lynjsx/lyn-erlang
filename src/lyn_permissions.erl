-module(lyn_permissions).

%% Granular RBAC & Policy Permission System:
%%   - Role definitions with wildcard grants (`tasks.*`, `*`)
%%   - Custom predicate / ownership policies (`define_policy/2`)
%%   - SSR & browser parity (`meta[name="lyn-permissions"]` + BDD server branch pruning)

-export([
    define_role/2,
    define_policy/2,
    define/2, defined/0,
    clear/0,
    grants_for/1,
    allowed/1, allowed/2, allowed/3,
    require/1, require/2
]).

-define(NS_ROLE, perm_roles).
-define(NS_POLICY, perm_policies).

define_role(Role, Grants) when is_list(Grants) ->
    lyn_state:put_global(?NS_ROLE, string:lowercase(to_bin(Role)), [string:lowercase(to_bin(G)) || G <- Grants]),
    ok.

%% A permission object's label, category and description for the Admin Console's Access Control tab:
%% `lyn_permissions:define(<<"analytics.view">>, #{label => <<"View analytics">>, category => <<"Analytics">>})`
define(Key, Info) when is_map(Info) ->
    Text = fun(K) -> case maps:get(K, Info, <<>>) of V when is_list(V) -> unicode:characters_to_binary(V); V when is_binary(V) -> V; _ -> <<>> end end,
    lyn_state:put_global(perm_defined, string:lowercase(to_bin(Key)),
                         #{label => Text(label), category => Text(category), description => Text(description)}),
    ok.

defined() ->
    lists:sort(lyn_state:list_global(perm_defined)).

define_policy(Perm, Fun) when is_function(Fun, 2) ->
    lyn_state:put_global(?NS_POLICY, string:lowercase(to_bin(Perm)), Fun),
    ok.

clear() ->
    lyn_state:clear_global(?NS_ROLE),
    lyn_state:clear_global(?NS_POLICY),
    ok.

grants_for(undefined) -> [];
grants_for(User) when is_map(User) ->
    Direct = case maps:get(<<"permissions">>, User, maps:get(permissions, User, [])) of
        L when is_list(L) -> [lyn_bytes:lowercase(to_bin(P)) || P <- L];
        _ -> []
    end,
    Roles0 = case maps:get(<<"roles">>, User, maps:get(roles, User, undefined)) of
        RL when is_list(RL) -> RL;
        _ ->
            case maps:get(<<"role">>, User, maps:get(role, User, undefined)) of
                undefined -> [];
                R -> [R]
            end
    end,
    RoleGrants = lists:flatmap(
        fun(Role) ->
            RB = lyn_bytes:lowercase(to_bin(Role)),
            Default = case RB of
                <<"admin">> -> [<<"*">>];
                <<"superadmin">> -> [<<"*">>];
                _ -> []
            end,
            lyn_state:get_global(?NS_ROLE, RB, Default)
        end,
        Roles0
    ),
    lists:usort(Direct ++ RoleGrants ++ db_grants(User));
grants_for(_) ->
    [].

allowed(Perm) ->
    allowed(lyn_auth:user(), Perm, undefined).

allowed(User, Perm) ->
    allowed(User, Perm, undefined).

allowed(undefined, _Perm, _Resource) ->
    false;
allowed(User, Perm0, Resource) ->
    PermStr = to_bin(Perm0),
    Parts = [T || P <- re:split(PermStr, <<"[|,]+">>), T <- [lyn_bytes:trim(P)], T =/= <<>>],
    Grants = grants_for(User),
    lists:any(
        fun(Needed0) ->
            Needed = lyn_bytes:lowercase(Needed0),
            case lyn_state:get_global(?NS_POLICY, Needed) of
                Fun when is_function(Fun, 2) ->
                    Fun(User, Resource) =:= true;
                _ ->
                    matches_grants(Grants, Needed)
            end
        end,
        Parts
    ).

require(Perm) ->
    require(lyn_auth:user(), Perm).

require(User, Perm) ->
    case allowed(User, Perm) of
        true -> ok;
        false -> lyn_rpc_error:forbidden(<<"Missing permission: ", (to_bin(Perm))/binary>>)
    end.

%% What the roles made in the Admin Console grant (lyn_rbac), asked once per request and user
db_grants(User) ->
    Key = {rbac_grants, maps:get(<<"id">>, User, maps:get(id, User, undefined)), maps:get(<<"role">>, User, maps:get(role, User, undefined))},
    case lyn_state:get_req(Key, undefined) of
        undefined ->
            G = try lyn_rbac:db_grants(User) catch Class:Reason -> unread(Class, Reason), [] end,
            lyn_state:put_req(Key, G),
            G;
        G -> G
    end.

%% The page is served without what the console's roles grant: a page that asks for nothing needs no database. Said once a
%% minute, not at every request.
unread(Class, Reason) ->
    Now = erlang:monotonic_time(second),
    case lyn_state:get_global(perm_unread, at) of
        At when is_integer(At), Now - At < 60 -> ok;
        _ ->
            lyn_state:put_global(perm_unread, at, Now),
            logger:warning("lyn_permissions: the roles in the database can't be read, so they grant nothing: ~ts", [lyn_mask:reason(Class, Reason)])
    end.

matches_grants(Grants, Needed) ->
    lists:any(
        fun(G) ->
            G =:= <<"*">> orelse
            G =:= Needed orelse
            wildcard_match(G, Needed, <<".*">>) orelse
            wildcard_match(G, Needed, <<":*">>)
        end,
        Grants
    ).

wildcard_match(Grant, Needed, Suffix) ->
    GSz = byte_size(Grant),
    SSz = byte_size(Suffix),
    case GSz > SSz andalso binary:part(Grant, GSz - SSz, SSz) =:= Suffix of
        true ->
            Prefix = binary:part(Grant, 0, GSz - 1),
            string:prefix(Needed, Prefix) =/= nomatch;
        false ->
            false
    end.

%% (a role or a permission may come from a table's row: a number, NULL, bytes that aren't UTF-8)
to_bin(undefined) -> <<>>;
to_bin(null) -> <<>>;
to_bin(B) when is_binary(B) -> B;
to_bin(N) when is_integer(N) -> integer_to_binary(N);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) ->
    case unicode:characters_to_binary(L) of B when is_binary(B) -> B; _ -> <<>> end;
to_bin(_) -> <<>>.
