-module(lyn_permissions).

%% Granular RBAC & Policy Permission System:
%%   - Role definitions with wildcard grants (`tasks.*`, `*`)
%%   - Custom predicate / ownership policies (`define_policy/2`)
%%   - SSR & browser parity (`meta[name="lyn-permissions"]` + BDD server branch pruning)

-export([
    define_role/2,
    define_policy/2,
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
        L when is_list(L) -> [string:lowercase(to_bin(P)) || P <- L];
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
            RB = string:lowercase(to_bin(Role)),
            Default = case RB of
                <<"admin">> -> [<<"*">>];
                <<"superadmin">> -> [<<"*">>];
                _ -> []
            end,
            lyn_state:get_global(?NS_ROLE, RB, Default)
        end,
        Roles0
    ),
    lists:usort(Direct ++ RoleGrants);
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
    Parts = [string:trim(P) || P <- re:split(PermStr, <<"[|,]+">>), string:trim(P) =/= <<>>],
    Grants = grants_for(User),
    lists:any(
        fun(Needed0) ->
            Needed = string:lowercase(Needed0),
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

to_bin(undefined) -> <<>>;
to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
