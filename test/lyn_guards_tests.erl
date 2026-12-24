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

%% ---------------------------------------------------------------------------------------------
%% Passwords, tokens, sessions, keys

passwords_test() ->
    Hash = lyn_auth:hash_password("p\x{e4}ss"),
    ?assertEqual([true, false, false], [lyn_auth:verify_password(P, Hash) || P <- [<<"päss"/utf8>>, <<"pass">>, <<>>]]),
    %% What isn't a hash of ours lets nobody in (and takes as long to say so)
    [?assertEqual({H, false, true}, {H, lyn_auth:verify_password(<<"p">>, H), lyn_auth:needs_rehash(H)})
     || H <- [undefined, <<>>, <<"p">>, <<"pbkdf2_sha256$x$c2FsdHNhbHQ$aGFzaGhhc2hoYXNoaGFzaA">>, <<"pbkdf2_sha256$1$c2FsdHNhbHQ$aGFzaGhhc2hoYXNoaGFzaA">>, <<"pbkdf2_sha256$600000$$">>,
              <<"pbkdf2_sha256$99999999999$c2FsdHNhbHQ$aGFzaGhhc2hoYXNoaGFzaA">>, <<"pbkdf2_sha256$600000$c2FsdHNhbHQ$aGFzaGhhc2hoYXNoaGFzaA$x">>]],
    ?assertEqual({false, true}, {lyn_auth:needs_rehash(Hash), lyn_auth:needs_rehash(re:replace(Hash, <<"\\$[0-9]+\\$">>, <<"$1000$">>, [{return, binary}]))}).

tokens_test() ->
    Key = <<"k3y">>,
    Sign = fun(Claims, Opts) -> lyn_auth:sign_token(Claims, Key, Opts) end,
    Check = fun(T, Opts) -> case lyn_auth:verify_token(T, Key, Opts) of {ok, _} -> ok; {error, Why} -> Why end end,
    T = Sign(#{<<"sub">> => 1}, #{ttl => 60, iss => "me", aud => you, typ => <<"access">>}),
    ?assertEqual([ok, ok, invalid_issuer, invalid_audience, invalid_type], [Check(T, O) || O <- [#{}, #{iss => <<"me">>, aud => "you", typ => access}, #{iss => <<"other">>}, #{aud => <<"other">>}, #{typ => <<"live">>}]]),
    Now = erlang:system_time(second),
    ?assertEqual([expired, not_yet_valid, expired, not_yet_valid], [Check(Sign(C, #{}), #{leeway => 0}) || C <- [#{<<"exp">> => Now - 1}, #{<<"nbf">> => Now + 100}, #{<<"exp">> => <<"never">>}, #{<<"nbf">> => null}]]),
    %% Signed with the right key, but not what a token is
    Raw = fun(Header, Payload) ->
        Enc = fun(B) -> base64:encode(B, #{mode => urlsafe, padding => false}) end,
        In = <<(Enc(Header))/binary, ".", (Enc(Payload))/binary>>,
        <<In/binary, ".", (Enc(crypto:mac(hmac, sha256, Key, In)))/binary>>
    end,
    ?assertEqual([invalid_algorithm, invalid_algorithm, invalid_payload, invalid_payload, missing_expiry],
                 [Check(Raw(H, P), #{}) || {H, P} <- [{<<"{\"alg\":\"none\"}">>, <<"{}">>}, {<<"junk">>, <<"{}">>}, {<<"{\"alg\":\"HS256\"}">>, <<"[1]">>}, {<<"{\"alg\":\"HS256\"}">>, <<"junk">>}, {<<"{\"alg\":\"HS256\"}">>, <<"{\"sub\":1}">>}]]),
    ?assertEqual([malformed_token, malformed_token, invalid_signature, malformed_token, malformed_token], [Check(X, #{}) || X <- [<<>>, <<"a.b">>, <<T/binary, "x">>, <<T/binary, ".x">>, {no, token}]]).

sessions_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    Dir = lyn_test:tmp_dir("sessions é"),
    ok = filelib:ensure_path(filename:join([Dir, "ui", "pages"])),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{}">>),
    Cfg = lyn_config:load(Dir),
    Name = Cfg#lyn_config.session_cookie,
    %% One request: `Fun` runs in it; gives the cookie the browser holds afterwards
    Visit = fun(Cookie, Conf, Fun) ->
        lyn_state:clear_req(),
        {Req, Sid} = lyn_auth:hydrate_request(lyn_request:new(#{path => <<"/">>, cookies => case Cookie of none -> #{}; _ -> #{Name => Cookie} end}), Conf),
        R = Fun(),
        #lyn_res{cookies = Set} = lyn_auth:persist_request_session(Req, lyn_response:text(<<>>), Sid, Conf),
        lyn_state:clear_req(),
        {R, case Set of [] -> Cookie; [C | _] -> [NV | _] = binary:split(C, <<";">>), [_, V] = binary:split(NV, <<"=">>), V end, Set}
    end,
    User = fun(Cookie) -> element(1, Visit(Cookie, Cfg, fun lyn_auth:user/0)) end,
    Login = fun(U) -> element(2, Visit(none, Cfg, fun() -> lyn_auth:login(U) end)) end,
    Files = fun() -> filelib:wildcard(filename:join([Dir, ".lyn-cache", "sessions", "*.json"])) end,
    try
        lyn_auth:set_user_loader(undefined),
        A = Login(#{<<"id">> => 1, <<"password_hash">> => <<"x">>, password => <<"y">>}),
        ?assertEqual(#{<<"id">> => 1}, User(A)),
        %% Changed, cut, another's, not one at all
        [?assertEqual({C, undefined}, {C, User(C)}) || C <- [<<A/binary, "0">>, binary:part(A, 0, byte_size(A) - 1), <<"../../lyn.json">>, <<>>, <<".">>, hd(binary:split(A, <<".">>))]],
        %% Its file is damaged, or has run out
        [File] = Files(),
        {ok, Good} = file:read_file(File),
        [begin ok = file:write_file(File, Junk), ?assertEqual({Junk, undefined}, {Junk, User(A)}) end
         || Junk <- [<<"{">>, <<"{\"exp\": \"x\", \"data\": {}}">>, <<"{\"exp\": 9999999999, \"data\": []}">>]],
        ok = file:write_file(File, Good),
        ?assertEqual(#{<<"id">> => 1}, User(A)),
        ok = file:write_file(File, <<"{\"exp\": 1, \"data\": {\"_user\": {\"id\": 1}}}">>),
        ?assertEqual({undefined, []}, {User(A), Files()}),
        %% Signed out: the old cookie is worth nothing, and the browser is told to drop it
        B = Login(#{<<"id">> => 2}),
        {_, _, [Gone]} = Visit(B, Cfg, fun lyn_auth:logout/0),
        ?assertMatch({_, _}, binary:match(Gone, <<"Max-Age=0">>)),
        ?assertEqual({undefined, []}, {User(B), Files()}),
        %% ...also when it is another request that signs out while this one writes
        C1 = Login(#{<<"id">> => 3}),
        {_, _, []} = Visit(C1, Cfg, fun() -> [file:delete(F) || F <- Files()], lyn_auth:session_put(<<"a">>, 1) end),
        ?assertEqual([], Files()),
        %% A sign-in never keeps the number that somebody could have planted
        {_, D, _} = Visit(none, Cfg, fun() -> lyn_auth:session_put(<<"cart">>, 1) end),
        {_, E, _} = Visit(D, Cfg, fun() -> lyn_auth:login(#{<<"id">> => 4}) end),
        ?assertNotEqual(D, E),
        ?assertEqual({undefined, 1}, {User(D), length(Files())}),
        %% Seen as somebody else, and back; the person who does it may be gone by then
        {Seen, F, _} = Visit(E, Cfg, fun() -> lyn_auth:impersonate(#{<<"id">> => 5, <<"password">> => <<"p">>}), lyn_auth:impersonate(#{<<"id">> => 6}), {lyn_auth:user(), lyn_auth:impersonator_id()} end),
        ?assertEqual({#{<<"id">> => 6}, 4}, Seen),
        {Back, G, _} = Visit(F, Cfg, fun() -> lyn_auth:stop_impersonating(), {lyn_auth:user(), lyn_auth:impersonator_id()} end),
        ?assertEqual({{#{<<"id">> => 4}, null}, #{<<"id">> => 4}}, {Back, User(G)}),
        {_, H, _} = Visit(G, Cfg, fun() -> lyn_auth:impersonate(#{<<"id">> => 5}) end),
        lyn_auth:set_user_loader(fun(#{<<"id">> := 4}) -> undefined; (U) -> U end),
        ?assertEqual(undefined, element(1, Visit(H, Cfg, fun() -> lyn_auth:stop_impersonating(), lyn_auth:user() end))),
        ?assertEqual({ok, undefined}, element(1, Visit(none, Cfg, fun() -> {lyn_auth:stop_impersonating(), lyn_auth:user()} end))),
        %% A user loader that fails lets nobody in
        lyn_auth:set_user_loader(fun(_) -> error(database_gone) end),
        ?assertEqual(undefined, User(Login(#{<<"id">> => 7}))),
        %% `Secure`: with HTTPS, and always in production, unless the app says that it isn't behind HTTPS
        Secure = fun(Conf) -> [Set] = element(3, Visit(none, Conf, fun() -> lyn_auth:session_put(<<"a">>, 1) end)), binary:match(Set, <<"Secure">>) =/= nomatch end,
        Prod = Cfg#lyn_config{env = <<"prod">>, secret = <<"0123456789abcdef0123456789abcdef">>},
        ?assertEqual([false, true, false], [Secure(Conf) || Conf <- [Cfg, Prod, Prod#lyn_config{extra = #{<<"sessionSecure">> => false}}]])
    after
        lyn_auth:set_user_loader(undefined),
        lyn_state:clear_req(),
        file:del_dir_r(Dir)
    end.

%% The keys: production has its own, or doesn't start
keys_test() ->
    Long = <<"0123456789abcdef0123456789abcdef">>,
    Dev = #lyn_config{env = <<"dev">>, secret = Long, service_secret = <<>>},
    Prod = Dev#lyn_config{env = <<"prod">>},
    ?assertEqual(Long, lyn_config:secret_for(Prod)),
    [?assertError({lyn_config_error, _}, lyn_config:secret_for(Prod#lyn_config{secret = S})) || S <- [<<>>, <<"short">>, binary:part(Long, 0, 31)]],
    ?assertEqual([ok, ok, ok], [lyn_config:check_production(C) || C <- [Dev#lyn_config{secret = <<>>}, Prod, Prod#lyn_config{service_secret = Long}]]),
    ?assertMatch([{error, <<"Production needs LYN_SECRET", _/binary>>}, {error, <<"LYN_SECRET is shorter", _/binary>>}, {error, <<"LYN_SERVICE_SECRET is shorter", _/binary>>}],
                 [lyn_config:check_production(C) || C <- [Prod#lyn_config{secret = <<>>}, Prod#lyn_config{secret = <<"short">>}, Prod#lyn_config{service_secret = <<"short">>}]]),
    ?assertEqual([undefined, undefined, Long, <<"s">>], [lyn_config:service_key(C) || C <- [Prod, Prod#lyn_config{service_secret = <<"short">>}, Prod#lyn_config{service_secret = Long}, Dev#lyn_config{service_secret = <<"s">>}]]),
    ?assertEqual(lyn_config:key_for(Dev, <<"service">>), lyn_config:service_key(Dev)),
    ?assertEqual(3, length(lists:usort([lyn_config:key_for(Dev, U) || U <- [<<"session">>, <<"live">>, <<"service">>]]))).

%% The ids and switches that Studio and the Admin Console take
fields_test() ->
    Refused = fun(F) -> try F() of V -> V catch throw:{bad_request, S, _} -> S end end,
    ?assertEqual([5, 1, 7, 422, 422, 422], [Refused(fun() -> lyn_dev_json:number(<<"n">>, #{<<"n">> => V}, 5, 1, 9) end) || V <- [null, -3, <<" 7 ">>, 1.5, <<"7x">>, [7]]]),
    ?assertEqual([[1, 2], 422, 422, 422, 422], [Refused(fun() -> lyn_dev_json:row_ids(<<"ids">>, #{<<"ids">> => V}) end) || V <- [[1, <<"2">>], [<<>>], [<<"1 OR 1=1">>], [1.5], <<"1">>]]),
    ?assertEqual([true, true, false, false], [lyn_dev_json:same_id(A, B) || {A, B} <- [{7, <<"7">>}, {<<"a">>, <<"a">>}, {7, <<"7x">>}, {null, null}]]),
    ?assertEqual([<<"9007199254740993">>, #{<<"a">> => [<<"binary, 2 bytes: 0xff00">>, 1]}, undefined], [lyn_dev_json:cell(V) || V <- [9007199254740993, #{<<"a">> => [<<255, 0>>, 1]}, undefined]]).

%% A page's title and data with bytes that aren't UTF-8 (a database can hold them): still a page, and still JSON
invalid_text_in_pages_test() ->
    Bad = <<"a", 255, "</script>é"/utf8>>,
    ?assertMatch(<<"<html>", _/binary>>, lyn_port_info:fill(<<"<html>__A__">>, #{<<"__A__">> => <<"x">>})),
    [begin
         Json = Make(#{<<"t">> => Bad}),
         ?assertEqual(Json, unicode:characters_to_binary(Json)),
         ?assertEqual(nomatch, binary:match(Json, <<"</">>)),
         {ok, #{<<"t">> := T}} = lyn_json:decode_safe(Json),
         ?assertEqual({<<"a">>, <<"</script>é"/utf8>>}, {binary:part(T, 0, 1), binary:part(T, byte_size(T) - 11, 11)})
     end || Make <- [fun lyn_port_info:script_json/1, fun lyn_json:encode_safe_script/1]],
    Escaped = lyn_html:escape(Bad),
    ?assertEqual(nomatch, binary:match(Escaped, <<"<">>)).
