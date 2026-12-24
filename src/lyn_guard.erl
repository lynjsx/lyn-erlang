-module(lyn_guard).

%% One check of `-auth`, `-permission` and `-rate_limit` for pages, layouts, endpoints and RPC functions.
%% Anything that isn't understood refuses: a guard with a spelling mistake must not leave a door open.

-include("lyn.hrl").

-export([check/2, valid_auth/1, valid_middleware/1]).

-type refusal() :: {error, 401 | 403 | 429 | 500, binary(), map()}.

-spec check(map(), #lyn_req{}) -> ok | refusal().
check(Entry, Req) ->
    first_refusal([
        fun() -> check_auth(maps:get(auth, Entry, undefined), Req) end,
        fun() -> check_permissions(maps:get(permission, Entry, []), Req) end,
        fun() -> check_rate_limit(maps:get(rate_limit, Entry, undefined), maps:get(fqn, Entry, <<"?">>), Req) end
    ]).

first_refusal([]) -> ok;
first_refusal([Check | Rest]) ->
    case Check() of
        ok -> first_refusal(Rest);
        Refusal -> Refusal
    end.

check_auth(undefined, _Req) -> ok;
check_auth(false, _Req) -> ok;
check_auth(Spec, #lyn_req{user = User}) ->
    case valid_auth(Spec) of
        false ->
            logger:error("Lyn: unknown -auth(~p); the request is refused", [Spec]),
            {error, 403, <<"Forbidden">>, #{}};
        true when not is_map(User) ->
            {error, 401, <<"Authentication required">>, #{}};
        true ->
            case Spec of
                #{role := Wanted} ->
                    case lists:member(to_bin(user_role(User)), [to_bin(R) || R <- role_list(Wanted)]) of
                        true -> ok;
                        false -> {error, 403, <<"Insufficient role">>, #{}}
                    end;
                _ ->
                    ok
            end
    end.

%% `-auth(true)`, or a map with `role` (one, or a list) and `redirect` (where a page sends visitors)
valid_auth(Bool) when is_boolean(Bool) -> true;
valid_auth(M) when is_map(M) -> maps:size(maps:without([role, redirect], M)) =:= 0;
valid_auth(_) -> false.

valid_middleware(Fun) when is_function(Fun, 2) -> true;
valid_middleware({M, F}) when is_atom(M), is_atom(F) -> exported(M, F);
valid_middleware(M) when is_atom(M) -> exported(M, call);
valid_middleware(_) -> false.

exported(M, F) ->
    _ = code:ensure_loaded(M),
    erlang:function_exported(M, F, 2).

user_role(User) -> maps:get(<<"role">>, User, maps:get(role, User, <<>>)).

role_list([C | _] = L) when is_integer(C) -> [L];
role_list(L) when is_list(L) -> L;
role_list(R) -> [R].

check_permissions([], _Req) -> ok;
check_permissions(Perms, #lyn_req{user = User}) when is_list(Perms) ->
    case lists:all(fun(P) -> lyn_permissions:allowed(User, P) end, Perms) of
        true -> ok;
        false when not is_map(User) -> {error, 401, <<"Authentication required">>, #{}};
        false -> {error, 403, <<"Permission denied">>, #{}}
    end;
check_permissions(Perm, Req) ->
    check_permissions([Perm], Req).

check_rate_limit(undefined, _Fqn, _Req) -> ok;
check_rate_limit(#{max := Max} = RL, Fqn, #lyn_req{remote_ip = Ip, user = User}) when is_integer(Max) ->
    Win = maps:get(window, RL, 60),
    Who = case maps:get(by, RL, ip) of
        user when is_map(User) -> <<"u:", (to_bin(maps:get(<<"id">>, User, maps:get(id, User, Ip))))/binary>>;
        _ -> <<"ip:", (lyn_rate_limit:visitor(Ip))/binary>>
    end,
    case lyn_rate_limit:check(<<"fn:", Fqn/binary, ":", Who/binary>>, Max, Win) of
        {ok, _} -> ok;
        {denied, RetryAfter} -> {error, 429, <<"Too many requests">>, #{<<"retry_after">> => RetryAfter}}
    end;
check_rate_limit(Spec, Fqn, _Req) ->
    logger:error("Lyn: unknown -rate_limit(~p) on ~s; the request is refused", [Spec, Fqn]),
    {error, 500, <<"Internal server error">>, #{}}.

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(I) when is_integer(I) -> integer_to_binary(I);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(Other) -> iolist_to_binary(io_lib:format("~p", [Other])).
