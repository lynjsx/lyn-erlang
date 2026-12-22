-module(lyn_guards_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

-export([call/2, tag/2]).

%% -auth, -permission, -rate_limit, -middleware and the errors a server function raises: each lets in whom it should,
%% and what isn't understood refuses.

%% A middleware, by module and by function
call(Req, Next) -> lyn_response:with_header(Next(Req), <<"x-called">>, <<"yes">>).
tag(Req, Next) -> lyn_response:with_header(Next(Req), <<"x-tag">>, <<"yes">>).

req() -> req(undefined).
req(User) -> (lyn_request:new(#{path => <<"/">>, remote_ip => <<"203.0.113.7">>}))#lyn_req{user = User}.
user(Role) -> #{<<"id">> => 5, <<"role">> => Role}.

started(Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    lyn_permissions:clear(),
    lyn_rate_limit:reset(),
    try Fun() after lyn_permissions:clear(), lyn_rate_limit:reset(), lyn_state:clear_req() end.

auth_test() ->
    started(fun() ->
        Check = fun(Spec, User) -> case lyn_guard:check(#{auth => Spec}, req(User)) of ok -> ok; {error, S, _, _} -> S end end,
        %% Nobody signed in
        ?assertEqual([ok, ok, 401, 401], [Check(S, undefined) || S <- [undefined, false, true, #{role => <<"admin">>}]]),
        ?assertEqual([ok, ok], [Check(S, user(<<"member">>)) || S <- [true, #{redirect => "/login"}]]),
        %% One role as a binary, an atom or a string; a list of them; the user's as any of these, or under an atom
        [?assertEqual({S, 403, ok}, {S, Check(#{role => S}, user(<<"member">>)), Check(#{role => S}, user(<<"admin">>))})
         || S <- [<<"admin">>, admin, "admin", [<<"owner">>, admin], ["owner", "admin"]]],
        ?assertEqual([ok, ok, ok, 403], [Check(#{role => [<<"7">>, admin]}, U) || U <- [user(admin), #{role => "admin"}, user(7), #{}]]),
        ?assertEqual(403, Check(#{role => <<"admin">>}, user({odd, term}))),
        %% A mistake in the attribute lets nobody in, not everybody
        [?assertEqual({S, 403}, {S, Check(S, user(<<"admin">>))}) || S <- [#{rol => <<"admin">>}, admin, <<"admin">>, 1]]
    end).

permission_test() ->
    started(fun() ->
        ok = lyn_permissions:define_role(<<"Editor">>, [<<"posts.*">>, <<"media:*">>]),
        Check = fun(P, User) -> case lyn_guard:check(#{permission => P}, req(User)) of ok -> ok; {error, S, _, _} -> S end end,
        ?assertEqual([ok, 401, 403, ok, ok], [Check(P, U) || {P, U} <- [{[], undefined}, {<<"posts.edit">>, undefined}, {<<"users.edit">>, user(<<"editor">>)},
                                                                       {<<"posts.edit">>, user(<<"editor">>)}, {[<<"posts.edit">>, <<"MEDIA:add">>], user(<<"EDITOR">>)}]]),
        %% Two of them: both are needed
        ?assertEqual(403, Check([<<"posts.edit">>, <<"users.edit">>], user(<<"editor">>)))
    end).

rate_limit_test() ->
    started(fun() ->
        Entry = #{fqn => <<"shop:buy">>, rate_limit => #{max => 2, window => 60}},
        Check = fun(E, R) -> case lyn_guard:check(E, R) of ok -> ok; {error, S, _, More} -> {S, More} end end,
        ?assertMatch([ok, ok, {429, #{<<"retry_after">> := _}}], [Check(Entry, req()) || _ <- [1, 2, 3]]),
        %% Another address has its own count, and so has another function
        ?assertEqual(ok, Check(Entry, (req())#lyn_req{remote_ip = <<"203.0.113.8">>})),
        ?assertEqual(ok, Check(Entry#{fqn => <<"shop:sell">>}, req())),
        %% By user: the same user from two addresses is one, two users at one address are two
        ByUser = #{fqn => <<"shop:pay">>, rate_limit => #{max => 1, by => user}},
        ?assertEqual(ok, Check(ByUser, req(user(<<"a">>)))),
        ?assertMatch({429, _}, Check(ByUser, (req(user(<<"a">>)))#lyn_req{remote_ip = <<"203.0.113.8">>})),
        ?assertEqual(ok, Check(ByUser, req(#{id => 6}))),
        ?assertEqual(ok, Check(ByUser, req())),
        ?assertMatch({429, _}, Check(ByUser, req())),
        %% A mistake in it: no limit would be the worst answer
        ?assertMatch({500, _}, Check(#{rate_limit => #{maximum => 5}}, req())),
        ?assertMatch({500, _}, Check(#{rate_limit => 5}, req()))
    end).

%% The limiter itself: the window slides, and it doesn't grow without end
rate_window_test() ->
    started(fun() ->
        ?assertEqual({ok, 2}, lyn_rate_limit:check(<<"k">>, 3, 1000000)),
        %% What the last window counted, for the part of it that is still in this one
        Now = erlang:system_time(millisecond),
        Win = Now * 9 div 10000, %% (so a ninth of this window has gone by)
        true = ets:insert(lyn_rate_limit_tab, {{<<"slides">>, Now div (Win * 1000) - 1}, 50, Now + Win}),
        ?assertEqual({ok, 0}, lyn_rate_limit:check(<<"slides">>, 10, Win)),
        ?assertMatch({denied, _}, lyn_rate_limit:check(<<"slides">>, 10, Win)),
        ?assertMatch({ok, _}, lyn_rate_limit:check(<<"slides">>, 100, Win)),
        ok = lyn_rate_limit:reset(<<"slides">>),
        ?assertEqual({ok, 0}, lyn_rate_limit:check(<<"slides">>, 1, Win)),
        %% Over 100 000 keys: first those that are over go, then as many as it takes
        true = ets:insert(lyn_rate_limit_tab, [{{I, 1}, 1, 1} || I <- lists:seq(1, 60000)]),
        true = ets:insert(lyn_rate_limit_tab, [{{I, 2}, 1, Now * 2} || I <- lists:seq(1, 99999)]),
        _ = lyn_rate_limit:check(<<"one more">>, 1, 60),
        ?assertMatch(N when N =< 90001, ets:info(lyn_rate_limit_tab, size)),
        ?assertEqual([], ets:lookup(lyn_rate_limit_tab, {7, 1})),
        %% The minute's cleaning
        true = ets:insert(lyn_rate_limit_tab, {{old, 1}, 1, 1}),
        lyn_rate_limit ! cleanup,
        lyn_rate_limit ! nothing_it_knows,
        ok = gen_server:call(lyn_rate_limit, wait),
        ?assertEqual([], ets:lookup(lyn_rate_limit_tab, {old, 1}))
    end).

middleware_test() ->
    Final = fun(#lyn_req{path = P}) -> lyn_response:text(P) end,
    Run = fun(Mw) -> (lyn_pipeline:run(Mw, req(), Final))#lyn_res.headers end,
    [?assertEqual({Mw, 1}, {Mw, maps:size(Run(Mw))}) || Mw <- [undefined, []]],
    ?assertMatch(#{<<"x-called">> := <<"yes">>}, Run(?MODULE)),
    ?assertMatch(#{<<"x-called">> := <<"yes">>, <<"x-tag">> := <<"yes">>, <<"x-fun">> := <<"yes">>},
                 Run([?MODULE, {?MODULE, tag}, fun(R, Next) -> lyn_response:with_header(Next(R), <<"x-fun">>, <<"yes">>) end])),
    %% One may answer itself, or change the request
    ?assertMatch(#lyn_res{status = 403}, lyn_pipeline:run([fun(_, _) -> lyn_response:text(<<"no">>, 403) end, ?MODULE], req(), fun(_) -> error(reached) end)),
    ?assertEqual(<<"/other">>, (lyn_pipeline:run(fun(R, Next) -> Next(R#lyn_req{path = <<"/other">>}) end, req(), Final))#lyn_res.body),
    %% One that isn't there stops the request
    [?assertError({unknown_middleware, Mw}, Run([Mw])) || Mw <- [no_such_module, {?MODULE, no_such_function}, <<"text">>, fun(_) -> ok end]].

permissions_test() ->
    started(fun() ->
        ok = lyn_permissions:define_role(<<"support">>, [<<"tickets.*">>]),
        A = fun lyn_permissions:allowed/2,
        ?assertEqual([false, true, true, false, false], [A(U, <<"tickets.close">>) || U <- [undefined, user(<<"support">>), user(<<"admin">>), user(null), <<"no map">>]]),
        ?assert(A(user(<<"superadmin">>), <<"anything">>)),
        %% Roles in a list, and permissions of the user's own, in any shape a row or an app gives them
        ?assertEqual([true, true, false, true, true, false],
                     [A(U, <<"tickets.close">>) || U <- [#{<<"roles">> => [<<"x">>, "Support"]}, #{roles => [support]}, #{<<"roles">> => []},
                                                         #{<<"permissions">> => [<<"Tickets.Close">>]}, #{permissions => ["tickets.*"]}, #{<<"permissions">> => <<"tickets.close">>}]]),
        ?assertNot(A(#{<<"permissions">> => [null, 7, {odd}, [-1]]}, <<"tickets.close">>)),
        %% Either of several; a wildcard isn't a prefix of another word
        ?assertEqual([true, true, false, false], [A(user(<<"support">>), P) || P <- [<<"users.edit|tickets.close">>, "users.edit, tickets.close", <<"ticketsall">>, <<>>]]),
        %% A policy decides instead of the roles, about the thing itself
        ok = lyn_permissions:define_policy(<<"Post.edit">>, fun(U, Post) -> maps:get(<<"id">>, U) =:= Post end),
        ?assertEqual([true, false, false], [lyn_permissions:allowed(user(<<"admin">>), <<"post.edit">>, P) || P <- [5, 6, undefined]]),
        %% require: the error that a page and an RPC call answer 403 with
        ?assertEqual(ok, lyn_permissions:require(user(<<"support">>), <<"tickets.close">>)),
        ?assertThrow({lyn_rpc_error, 403, <<"Missing permission: users.edit">>, _}, lyn_permissions:require(user(<<"support">>), 'users.edit')),
        ?assertThrow({lyn_rpc_error, 403, _, _}, lyn_permissions:require(<<"tickets.close">>)),
        ?assertNot(lyn_permissions:allowed(<<"tickets.close">>))
    end).

errors_test() ->
    Raised = fun(F) -> try F() catch throw:{lyn_rpc_error, S, M, E} -> {S, M, E} end end,
    ?assertEqual({400, <<"no">>, #{}}, Raised(fun() -> lyn_rpc_error:raise("no") end)),
    ?assertEqual({409, <<"taken">>, #{}}, Raised(fun() -> lyn_rpc_error:raise(taken, 409) end)),
    ?assertEqual({400, <<"{a,1}">>, #{}}, Raised(fun() -> lyn_rpc_error:raise({a, 1}) end)),
    ?assertEqual({422, <<"Validation failed">>, #{<<"a">> => [<<"b">>]}}, Raised(fun() -> lyn_rpc_error:validation(#{<<"a">> => [<<"b">>]}) end)),
    ?assertEqual([{401, <<"Authentication required">>, #{}}, {403, <<"Forbidden">>, #{}}, {404, <<"Not found">>, #{}}],
                 [Raised(F) || F <- [fun lyn_rpc_error:unauthorized/0, fun lyn_rpc_error:forbidden/0, fun lyn_rpc_error:not_found/0]]),
    ?assertEqual({404, <<"No post">>, #{}}, Raised(fun() -> lyn_rpc_error:not_found(<<"No post">>) end)).
