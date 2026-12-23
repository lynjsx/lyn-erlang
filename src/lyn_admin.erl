-module(lyn_admin).

%% The Admin Console (`/_lyn/admin`, or `prefix`): the same pages and API as in every Lyn port (docs/studio-api.md,
%% docs/admin.md). It lists the app's `-admin(...)` endpoints and functions (and, by convention, `/api/admin/*`
%% routes and `admin_*` functions), the funs registered with register/3, and the Access Control tab (lyn_rbac).
%%
%% Who gets in:
%%   - In production the console is off until LYN_ADMIN=1 (or "admin": true in lyn.json), and then never unguarded:
%%     without `ability`, `guard`, `authenticate` or LYN_ADMIN_PASSWORD(_HASH) it asks for the permission
%%     `admin.access`.
%%   - In development without any of those it is in "loopback dev mode": this computer only (lyn_devguard:local/1: a
%%     loopback peer, and no header of a tunnel or a proxy saying that it connects for someone elsewhere; Host
%%     localhost / *.localhost / an IP / LYN_ADMIN_HOSTS). The quick sign-in also needs a Host of this computer
%%     (localhost, *.localhost, a loopback address), and its sessions end once that no longer holds, a password,
%%     ability, guard or authenticator is set, or the account is deleted, demoted or gets another password.
%%   - Host is checked in development also when LYN_ADMIN_PASSWORD(_HASH) is set: a page that re-points its own name
%%     at this computer could sign in with it. In production, or with an ability, guard or authenticator, only the
%%     allowed names are checked, when there are some.
%%   - Signing in: the app's `authenticate` fun, LYN_ADMIN_EMAIL/USER + LYN_ADMIN_PASSWORD_HASH (or LYN_ADMIN_PASSWORD,
%%     12 characters or more), or the users table (an administrator's role unless an ability is configured). 10 tries
%%     a minute per address, 20 per 5 minutes per account from addresses that haven't signed in to it lately.
%%   - Every API call needs `X-Lyn-Admin: 1` and nothing saying another site sent it; every response is no-store and
%%     can't be framed.

-include("lyn.hrl").

-export([configure/1, group/2, register/3, unregister/1, prefix/0, handles/1, handle/2,
         discover/2]).

-define(DEFAULT_PREFIX, <<"/_lyn/admin">>).
-define(HEADER, <<"x-lyn-admin">>).
-define(HOSTS_ENV, "LYN_ADMIN_HOSTS").
-define(SESSION_KEY, <<"_lyn_admin_auth">>).
-define(MARK_KEY, <<"_lyn_admin_auth_mark">>).
%% What the mark of a session that the quick sign-in made starts with: no password backs it. The account's own follows.
-define(QUICK_MARK, "quick:").
%% The console's own tabs, which no group of items takes the place of
-define(OWN_TABS, [<<"overview">>, <<"rbac">>, <<"docs">>]).
-define(RBAC_ABILITY, <<"admin.rbac">>).
-define(ADMIN_ROLES, [<<"admin">>, <<"super">>, <<"superadmin">>, <<"super_admin">>, <<"owner">>]).
-define(MIN_PASSWORD, 12).
-define(ACCOUNT_ATTEMPTS, 20).
-define(ACCOUNT_WINDOW, 300).
-define(KNOWN_ADDRESS_SECONDS, 30 * 86400).
%% Values of such columns are never shown or exported
-define(SECRET_COLUMN, <<"pass(word|wd)?|secret|token|api_?key|_hash$|^hash$|salt">>).

%% ---------------------------------------------------------------------------------------------
%% Configuration (call these in app/bootstrap.erl)

%% Options: title, prefix, guard (fun(Req) -> true | _), ability, authenticate (fun(Identity, Password, Req) -> map | true
%% | false), built_in_login, require_login, auto_discover, include_all, allowed_hosts, studio_url
configure(Opts) when is_map(Opts) ->
    persistent_term:put({?MODULE, options}, Opts),
    ok.

options() -> persistent_term:get({?MODULE, options}, #{}).

%% A tab's icon, order and description: `lyn_admin:group(<<"Users">>, #{icon => <<"users">>, order => 2})`
group(Name, Meta) when is_map(Meta) ->
    N = text(Name),
    Groups = persistent_term:get({?MODULE, groups}, #{}),
    persistent_term:put({?MODULE, groups}, Groups#{string:lowercase(N) => Meta#{name => N}}),
    ok.

%% A fun of the app as an admin item `registered:<Id>`. Its arguments are the entries of `fields` (an ordered list
%% of {Name, Opts}), in that order.
register(Id, Fun, Meta) when is_function(Fun), is_map(Meta) ->
    Fields = field_list(maps:get(fields, Meta, [])),
    {arity, A} = erlang:fun_info(Fun, arity),
    A =:= length(Fields) orelse
        error({admin_register, iolist_to_binary(io_lib:format("~ts: the fun takes ~p argument(s) but fields names ~p", [text(Id), A, length(Fields)]))}),
    Reg = persistent_term:get({?MODULE, registered}, #{}),
    persistent_term:put({?MODULE, registered}, Reg#{text(Id) => #{handler => Fun, meta => Meta}}),
    ok.

unregister(Id) ->
    persistent_term:put({?MODULE, registered}, maps:remove(text(Id), persistent_term:get({?MODULE, registered}, #{}))),
    ok.

prefix() ->
    case maps:get(prefix, options(), undefined) of
        undefined -> ?DEFAULT_PREFIX;
        P ->
            Clean = <<"/", (string:trim(text(P), both, "/"))/binary>>,
            %% (a path of this site: the page and every call to it are at this address)
            case re:run(Clean, <<"^(?:/[A-Za-z0-9._~!$&'()*+,;=:@%-]+)+\\z">>, [{capture, none}]) of
                match -> Clean;
                nomatch -> ?DEFAULT_PREFIX
            end
    end.

handles(Path) ->
    Prefix = prefix(),
    Path =:= Prefix orelse string:prefix(Path, <<Prefix/binary, "/">>) =/= nomatch.

%% ---------------------------------------------------------------------------------------------
%% Who gets in

prod() ->
    case lyn_project:current() of
        #{config := Cfg} -> lyn_config:is_prod(Cfg);
        %% (no project loaded: the strict answer)
        _ -> true
    end.

env_str(Key) ->
    V = case lyn_config:env(Key) of
        B when is_binary(B) -> B;
        _ -> case os:getenv(binary_to_list(Key)) of false -> <<>>; S -> unicode:characters_to_binary(S) end
    end,
    case string:trim(V) of <<>> -> undefined; T -> T end.

%% LYN_ADMIN_PASSWORD counts from 12 characters on
env_password() ->
    case env_str(<<"LYN_ADMIN_PASSWORD">>) of
        P when is_binary(P), byte_size(P) >= ?MIN_PASSWORD -> P;
        _ -> undefined
    end.

has_env_credentials() ->
    env_str(<<"LYN_ADMIN_PASSWORD_HASH">>) =/= undefined orelse env_password() =/= undefined.

guard() -> maps:get(guard, options(), undefined).
authenticate_fun() -> maps:get(authenticate, options(), undefined).

%% In production without anything else, the console asks for `admin.access`
ability() ->
    case maps:get(ability, options(), undefined) of
        undefined ->
            case prod() andalso guard() =:= undefined andalso authenticate_fun() =:= undefined andalso not has_env_credentials() of
                true -> <<"admin.access">>;
                false -> undefined
            end;
        A -> text(A)
    end.

guarded() ->
    guard() =/= undefined orelse ability() =/= undefined orelse authenticate_fun() =/= undefined orelse has_env_credentials().

%% The app chose who gets in: a guard, an ability or an authenticator
own_access_rule() ->
    guard() =/= undefined orelse maps:get(ability, options(), undefined) =/= undefined orelse authenticate_fun() =/= undefined.

allow_loopback_dev() -> not prod().

loopback_dev_mode() -> allow_loopback_dev() andalso not guarded().

local_peer(Req) -> lyn_devguard:local(Req).

not_local(Req) ->
    fail(403, <<"Lyn Admin is restricted to localhost in dev mode unless an ability, authenticator, or guard is configured",
                (lyn_devguard:reason(Req))/binary>>).

handle(#lyn_req{path = Path} = Req, #{config := #lyn_config{admin = true}} = Project) ->
    Prefix = prefix(),
    %% Whether a session of the quick sign-in counts in this request (admin_session_user/0)
    put({?MODULE, quick_sign_in}, dev_login_allowed(Req)),
    Sub = binary:part(Path, byte_size(Prefix), byte_size(Path) - byte_size(Prefix)),
    secure(route(Sub, Req, Project));
handle(_Req, _Project) ->
    lyn_response:text(<<"Not Found">>, 404).

route(Sub, Req, Project) ->
    IsApi = string:prefix(Sub, <<"/api/">>) =/= nomatch,
    Allowed = lyn_devguard:allowed_hosts(?HOSTS_ENV, maps:get(allowed_hosts, options(), [])),
    case lyn_devguard:host_problem(Req, Allowed, allow_loopback_dev() andalso not own_access_rule()) of
        {refused, Name} ->
            fail(403, <<"Lyn Admin does not answer to Host '", Name/binary, "'. Add LYN_ADMIN_HOSTS=", Name/binary,
                        " or pass allowed_hosts to lyn_admin:configure/1.">>);
        ok ->
            case loopback_dev_mode() andalso not local_peer(Req) of
                true -> not_local(Req);
                false -> route2(Sub, IsApi, Req, Project)
            end
    end.

route2(<<"/login">>, _IsApi, #lyn_req{method = M} = Req, Project) ->
    case M of
        <<"GET">> -> html(login_html(Req, Project), 200);
        <<"HEAD">> -> html(<<>>, 200);
        _ -> lyn_response:with_header(fail(405, <<"Method Not Allowed">>), <<"allow">>, <<"GET, HEAD">>)
    end;
route2(<<"/api/", Action/binary>>, _, Req, Project) when Action =:= <<"login">>; Action =:= <<"logout">>; Action =:= <<"dev-login">> ->
    case admin_call_problem(Req) of
        {refused, Res} -> Res;
        ok ->
            try
                case Action of
                    <<"login">> -> api_login(Req, Project);
                    <<"logout">> -> api_logout(Req);
                    <<"dev-login">> -> api_dev_login(Req)
                end
            catch
                throw:{bad_request, Status, Msg} -> fail(Status, Msg);
                throw:{accounts_unreadable, Class, Reason} -> accounts_unreadable(false, Class, Reason)
            end
    end;
route2(Sub, IsApi, #lyn_req{method = M} = Req, Project) ->
    Access = try access_error(Req, IsApi, Project)
    catch throw:{accounts_unreadable, Class, Reason} -> accounts_unreadable(wants_page(IsApi, Req), Class, Reason)
    end,
    case Access of
        #lyn_res{} = Refused -> Refused;
        ok ->
            case Sub of
                S when S =:= <<>>; S =:= <<"/">> ->
                    case M of
                        <<"GET">> -> html(lyn_port_info:page("admin.html", page_vars()), 200);
                        <<"HEAD">> -> html(<<>>, 200);
                        _ -> lyn_response:with_header(fail(405, <<"Method Not Allowed">>), <<"allow">>, <<"GET, HEAD">>)
                    end;
                <<"/api/", Action/binary>> ->
                    case admin_call_problem(Req) of
                        {refused, Res} -> Res;
                        ok -> api(Action, Req, Project)
                    end;
                _ -> lyn_response:text(<<"Not Found">>, 404)
            end
    end.

%% X-Lyn-Admin: 1, and nothing saying another site sent it
admin_call_problem(Req) ->
    case lyn_request:header(Req, ?HEADER, <<>>) of
        <<"1">> ->
            case lyn_devguard:own_page(Req) of
                false -> {refused, fail(403, <<"Cross-site requests to Lyn Admin are not allowed">>)};
                true ->
                    case lyn_devguard:origin_problem(Req) of
                        true -> {refused, fail(403, <<"Cross-origin requests to Lyn Admin are not allowed">>)};
                        false -> ok
                    end
            end;
        _ -> {refused, fail(403, <<"Missing X-Lyn-Admin header">>)}
    end.

wants_page(IsApi, Req) -> not IsApi andalso not lyn_request:wants_json(Req).

%% "Does the app have accounts?" decides whether the console asks for a sign-in. When the database can't say, the answer
%% isn't "no": nobody gets in, the developer neither.
accounts_unreadable(IsPage, Class, Reason) ->
    logger:error("Lyn Admin: the accounts can't be read: ~ts", [lyn_mask:reason(Class, Reason)]),
    Why = <<"The database can't be reached, so Lyn can't check whether this console asks for a sign-in. The server's terminal or log has the details.">>,
    case IsPage of
        true -> forbidden_page(Why);
        false -> fail(503, Why)
    end.

%% What reads the accounts, for access: only a database without a table for them has none
accounts_from(Fun) ->
    try Fun() catch Class:Reason -> throw({accounts_unreadable, Class, Reason}) end.

%% ...and for what is only shown
unless_unreadable(Fun, Default) ->
    try Fun() catch throw:{accounts_unreadable, _, _} -> Default end.

access_error(Req, IsApi, Project) ->
    case guard() of
        G when is_function(G, 1) ->
            case (try G(Req) catch _:_ -> false end) of
                true -> ok;
                _ when IsApi -> fail(403, <<"Forbidden">>);
                _ -> forbidden_page(<<"Your request was rejected by the configured admin guard.">>)
            end;
        _ ->
            case ability() of
                undefined ->
                    case should_require_login() of
                        true -> case admin_session_user() of undefined -> login_needed(IsApi, Req, Project); _ -> ok end;
                        false ->
                            case allow_loopback_dev() of
                                true ->
                                    case local_peer(Req) of
                                        true -> ok;
                                        false -> not_local(Req)
                                    end;
                                false -> fail(403, <<"Forbidden">>)
                            end
                    end;
                Ability ->
                    case admin_session_user() =/= undefined orelse lyn_auth:user() =/= undefined of
                        false -> login_needed(IsApi, Req, Project);
                        true ->
                            case can(Ability) of
                                true -> ok;
                                false when IsApi -> fail(403, <<"Forbidden">>);
                                false -> forbidden_page(<<"Signed-in account lacks the required '", Ability/binary, "' permission.">>)
                            end
                    end
            end
    end.

login_needed(IsApi, Req, Project) ->
    case wants_page(IsApi, Req) of
        true ->
            case maps:get(built_in_login, options(), true) of
                true -> html(login_html(Req, Project), 200);
                false -> lyn_response:redirect(<<"/login">>, 302)
            end;
        false -> fail(401, <<"Unauthenticated">>)
    end.

forbidden_page(Reason) ->
    html(lyn_port_info:page("admin-forbidden.html", (page_vars())#{<<"__REASON__">> => lyn_html:escape(Reason)}), 403).

should_require_login() ->
    case maps:get(require_login, options(), undefined) of
        B when is_boolean(B) -> B;
        _ -> ability() =/= undefined orelse authenticate_fun() =/= undefined orelse has_env_credentials() orelse has_users_table()
    end.

%% Signing in with the users table alone, without an ability: any of the app's users would do, so ask for a role
needs_administrator() ->
    guard() =:= undefined andalso ability() =:= undefined andalso authenticate_fun() =:= undefined
        andalso not has_env_credentials() andalso has_users_table().

has_auth_backend() ->
    authenticate_fun() =/= undefined orelse has_env_credentials() orelse has_users_table().

has_users_table() ->
    accounts_from(fun() -> lyn_db:is_connected() andalso lists:any(fun(T) -> string:lowercase(T) =:= <<"users">> end, lyn_db:tables()) end).

%% The user whose permissions count: the app's signed-in user, else the console's own session
current_user() ->
    case lyn_auth:user() of
        undefined -> admin_session_user();
        U -> U
    end.

can(Ability) -> lyn_permissions:allowed(current_user(), Ability).

%% (a users table's row, or the app's signed-in user)
is_administrator(User) when is_map(User) ->
    has_admin_role(User) orelse lyn_permissions:allowed(User, <<"*">>) orelse lyn_permissions:allowed(User, <<"admin">>).

%% ---------------------------------------------------------------------------------------------
%% The console's session

admin_session_user() ->
    case lyn_auth:session_get(?SESSION_KEY) of
        #{} = User ->
            Valid = case lyn_auth:session_get(?MARK_KEY) of
                %% The quick sign-in's: while it may be used, by this request, and by this account
                <<?QUICK_MARK, _/binary>> = Mark -> get({?MODULE, quick_sign_in}) =:= true andalso quick_mark(User) =:= Mark;
                Mark when is_binary(Mark) -> current_mark(User, Mark) =:= Mark;
                %% Without a mark: an authenticator's, or a quick sign-in's from before those were marked
                _ -> authenticate_fun() =/= undefined
            end,
            case Valid of
                true -> User;
                false ->
                    %% The password (or the user name in LYN_ADMIN_*, or the account's role) changed since then, or a
                    %% quick sign-in's session is used where that isn't open
                    lyn_auth:session_delete(?SESSION_KEY),
                    lyn_auth:session_delete(?MARK_KEY),
                    undefined
            end;
        _ -> undefined
    end.

%% The mark of a quick sign-in's session, or `undefined` when the account isn't one of the picker's any more. A users
%% table's account has its own mark too, so that a new password ends the session.
quick_mark(User) ->
    case current_mark(User, undefined) of
        Mark when is_binary(Mark) -> <<?QUICK_MARK, Mark/binary>>;
        undefined ->
            Id = maps:get(<<"id">>, User, null),
            case [A || A <- admin_accounts(), lyn_dev_json:same_id(maps:get(<<"id">>, A, null), Id)] of
                [_ | _] -> <<?QUICK_MARK>>;
                [] -> undefined
            end
    end.

%% What a session that signed in with this user's password holds to tell that it still is their password
current_mark(#{<<"id">> := <<"env-admin">>}, Mark) ->
    Salt = case Mark of undefined -> binary:encode_hex(crypto:strong_rand_bytes(8), lowercase); _ -> hd(binary:split(Mark, <<":">>)) end,
    env_mark(Salt);
current_mark(User, _Mark) ->
    case has_users_table() of
        false -> undefined;
        true ->
            case accounts_from(fun() -> users_row(User) end) of
                #{} = Row ->
                    case needs_administrator() andalso not is_administrator(Row) of
                        true -> undefined;
                        false -> row_mark(Row)
                    end;
                _ -> undefined
            end
    end.

row_mark(Row) ->
    Pw = text(maps:get(<<"password_hash">>, Row, maps:get(<<"password">>, Row, <<>>))),
    binary:part(binary:encode_hex(crypto:hash(sha256, <<"lyn-admin|", Pw/binary>>), lowercase), 0, 32).

%% The users table's row for a signed-in user: by id, or by email or username in a table without an id column
users_row(User) ->
    Cols = [string:lowercase(maps:get(<<"name">>, C)) || C <- lyn_db:columns(<<"users">>)],
    case [K || K <- [<<"id">>, <<"email">>, <<"username">>], lists:member(K, Cols)] of
        [<<"id">> | _] -> lyn_db:query_one(<<"SELECT * FROM users WHERE CAST(id AS TEXT) = ?">>, [text(maps:get(<<"id">>, User, <<>>))]);
        [<<"email">> | _] -> lyn_db:query_one(<<"SELECT * FROM users WHERE email = ?">>, [text(maps:get(<<"email">>, User, <<>>))]);
        %% (a user with only a username has it as their name)
        [<<"username">>] -> lyn_db:query_one(<<"SELECT * FROM users WHERE username = ?">>, [text(maps:get(<<"name">>, User, <<>>))]);
        [] -> undefined
    end.

%% Tells one set of LYN_ADMIN_* credentials from another without keeping them in the session: salted and slow
env_mark(Salt) ->
    Password = case env_str(<<"LYN_ADMIN_PASSWORD_HASH">>) of undefined -> text(env_password()); H -> H end,
    User = env_user(),
    Key = crypto:pbkdf2_hmac(sha256, <<User/binary, "|", Password/binary>>, Salt, 20000, 32),
    <<Salt/binary, ":", (binary:encode_hex(Key, lowercase))/binary>>.

env_user() ->
    case env_str(<<"LYN_ADMIN_EMAIL">>) of
        undefined -> case env_str(<<"LYN_ADMIN_USER">>) of undefined -> <<"admin">>; U -> U end;
        E -> E
    end.

normalize_user(undefined) -> undefined;
normalize_user(User) when is_map(User) ->
    G = fun(K) -> case maps:get(K, User, maps:get(binary_to_atom(K), User, null)) of undefined -> null; V -> V end end,
    Name = case [V || K <- [<<"name">>, <<"fullName">>, <<"email">>, <<"username">>], V <- [G(K)], V =/= null] of [N | _] -> N; [] -> null end,
    #{<<"id">> => G(<<"id">>), <<"name">> => Name, <<"email">> => G(<<"email">>), <<"role">> => G(<<"role">>)}.

active_admin_user() ->
    case admin_session_user() of
        undefined -> normalize_user(lyn_auth:user());
        U -> U
    end.

client_address(#lyn_req{remote_ip = Ip}) -> lyn_rate_limit:visitor(Ip).

api_login(#lyn_req{method = <<"POST">>} = Req, _Project) ->
    Address = client_address(Req),
    case lyn_rate_limit:check(<<"lyn_admin_login:", Address/binary>>, 10, 60) of
        {denied, Retry} -> too_many(Retry);
        {ok, _} ->
            Body = lyn_dev_json:body(Req),
            Identity = lyn_dev_json:trimmed(case lyn_dev_json:has(<<"email">>, Body) of true -> <<"email">>; false -> <<"username">> end, Body),
            Password = lyn_dev_json:text(<<"password">>, Body),
            case Identity =:= <<>> orelse Password =:= <<>> of
                true -> fail(422, <<"Email/username and password are required.">>);
                false ->
                    %% Per account too: the address limit alone lets many addresses guess one password between them. An
                    %% address that has signed in to the account isn't held up by the others, so they can't lock its owner out
                    Account = binary:encode_hex(crypto:hash(sha256, string:lowercase(Identity)), lowercase),
                    AccountKey = <<"lyn_admin_login_account:", Account/binary>>,
                    Known = known_address(Account, Address),
                    case Known orelse lyn_rate_limit:check(AccountKey, ?ACCOUNT_ATTEMPTS, ?ACCOUNT_WINDOW) of
                        {denied, Retry} -> too_many(Retry);
                        _ -> login_with(Identity, Password, Req, Account, AccountKey, Address)
                    end
            end
    end;
api_login(_Req, _Project) ->
    lyn_response:with_header(fail(405, <<"Method Not Allowed">>), <<"allow">>, <<"POST">>).

too_many(Retry) ->
    R = integer_to_binary(Retry),
    lyn_response:with_header(fail(429, <<"Too many login attempts. Try again in ", R/binary, "s.">>), <<"retry-after">>, R).

known_address(Account, Address) ->
    case lyn_state:get_global(admin_login_known, {Account, Address}) of
        Until when is_integer(Until) -> Until > erlang:system_time(second);
        _ -> false
    end.

login_with(Identity, Password, Req, Account, AccountKey, Address) ->
    Result = case authenticate_fun() of
        Auth when is_function(Auth, 3) ->
            case (try Auth(Identity, Password, Req) catch _:_ -> false end) of
                true -> {ok, #{<<"id">> => Identity, <<"name">> => Identity, <<"email">> => Identity, <<"role">> => <<"admin">>}, undefined};
                #{} = U ->
                    case maps:is_key(<<"id">>, U) of true -> lyn_auth:login(U); false -> ok end,
                    {ok, normalize_user(U), U};
                _ -> denied
            end;
        _ ->
            case has_env_credentials() of
                true ->
                    UserOk = same(string:lowercase(env_user()), string:lowercase(Identity)),
                    PassOk = case env_str(<<"LYN_ADMIN_PASSWORD_HASH">>) of
                        undefined -> same(env_password(), Password);
                        Hash -> lyn_auth:verify_password(Password, Hash) =:= true
                    end,
                    case UserOk andalso PassOk of
                        true -> {ok, #{<<"id">> => <<"env-admin">>, <<"name">> => env_user(), <<"email">> => env_user(), <<"role">> => <<"admin">>}, undefined};
                        false -> denied
                    end;
                false ->
                    case has_users_table() of
                        true -> accounts_from(fun() -> users_table_login(Identity, Password) end);
                        false -> no_backend
                    end
            end
    end,
    case Result of
        no_backend ->
            fail(400, <<"No authentication backend configured. Connect a database with a users table, set LYN_ADMIN_PASSWORD_HASH, "
                        "or pass authenticate to lyn_admin:configure/1.">>);
        denied -> fail(401, <<"Invalid email/username or password.">>);
        {ok, User, Row} ->
            Refusal = case needs_administrator() andalso not is_administrator(Row) of
                true ->
                    {403, <<"This account isn't an administrator's (a `role` of ", (iolist_to_binary(lists:join(<<", ">>, ?ADMIN_ROLES)))/binary,
                            "). To let others in, pass ability to lyn_admin:configure/1.">>};
                false ->
                    case ability() of
                        undefined -> ok;
                        Ability ->
                            Who = case lyn_auth:user() of undefined -> User; AppUser -> AppUser end,
                            case lyn_permissions:allowed(Who, Ability) of
                                true -> ok;
                                false -> {403, <<"Account does not have the required '", Ability/binary, "' permission.">>}
                            end
                    end
            end,
            case Refusal of
                {Status, Msg} ->
                    lyn_auth:logout(),
                    fail(Status, Msg);
                ok ->
                    ok = lyn_auth:console_login(?SESSION_KEY, User),
                    %% (the row just read, or LYN_ADMIN_*: each later request checks that the password is still this one)
                    case {authenticate_fun(), Row} of
                        {undefined, #{}} -> lyn_auth:session_put(?MARK_KEY, row_mark(Row));
                        {undefined, _} -> lyn_auth:session_put(?MARK_KEY, current_mark(User, undefined));
                        _ -> lyn_auth:session_delete(?MARK_KEY)
                    end,
                    lyn_rate_limit:reset(AccountKey),
                    lyn_state:put_global(admin_login_known, {Account, Address}, erlang:system_time(second) + ?KNOWN_ADDRESS_SECONDS),
                    ok_json(#{<<"user">> => lyn_dev_json:row(User)})
            end
    end.

users_table_login(Identity, Password) ->
    Cols = [string:lowercase(maps:get(<<"name">>, C)) || C <- lyn_db:columns(<<"users">>)],
    Find = fun(Col, V) -> lyn_db:query_one(<<"SELECT * FROM users WHERE ", Col/binary, " = ? LIMIT 1">>, [V]) end,
    Row0 = case lists:member(<<"email">>, Cols) of
        true ->
            case Find(<<"email">>, string:lowercase(Identity)) of
                undefined ->
                    case Find(<<"email">>, Identity) of
                        undefined -> lyn_db:query_one(<<"SELECT * FROM users WHERE lower(email) = lower(?) LIMIT 1">>, [Identity]);
                        R -> R
                    end;
                R -> R
            end;
        false -> undefined
    end,
    Row = case {Row0, lists:member(<<"username">>, Cols)} of
        {undefined, true} -> Find(<<"username">>, Identity);
        _ -> Row0
    end,
    Hash = case Row of
        #{<<"password_hash">> := H} when is_binary(H) -> H;
        #{<<"password">> := H} when is_binary(H) -> H;
        _ -> undefined
    end,
    case Hash of
        undefined ->
            %% Still spend a password hash's time, so unknown accounts don't answer faster
            _ = lyn_auth:verify_password(Password, dummy_hash()),
            denied;
        _ ->
            case lyn_auth:verify_password(Password, Hash) of
                true ->
                    Public = maps:filter(fun(K, _) -> not secret_column(K) end, Row),
                    lyn_auth:login(Public),
                    {ok, normalize_user(Public), Row};
                _ -> denied
            end
    end.

dummy_hash() ->
    case persistent_term:get({?MODULE, dummy_hash}, undefined) of
        undefined ->
            H = lyn_auth:hash_password(binary:encode_hex(crypto:strong_rand_bytes(16))),
            persistent_term:put({?MODULE, dummy_hash}, H),
            H;
        H -> H
    end.

%% Equal length for the comparison, whatever was typed
same(A, B) -> crypto:hash_equals(crypto:hash(sha256, A), crypto:hash(sha256, B)).

api_logout(#lyn_req{method = <<"POST">>}) ->
    lyn_auth:session_delete(?SESSION_KEY),
    lyn_auth:session_delete(?MARK_KEY),
    lyn_auth:logout(),
    ok_json(#{});
api_logout(_) ->
    lyn_response:with_header(fail(405, <<"Method Not Allowed">>), <<"allow">>, <<"POST">>).

%% The quick sign-in asks for no password, so it is only for the developer at this computer: in development, when
%% nothing else decides who gets in, and for a request made here to a name of this computer. A name in LYN_ADMIN_HOSTS
%% doesn't count: it may be a tunnel's.
dev_login_allowed(Req) ->
    is_developer(Req) andalso lyn_devguard:asks_for_this_computer(Req).

is_developer(Req) -> loopback_dev_mode() andalso local_peer(Req).

dev_accounts(Req) ->
    case dev_login_allowed(Req) of
        false -> [];
        true -> unless_unreadable(fun admin_accounts/0, [])
    end.

%% The app's accounts with an administrator's role (lyn_auth:accounts/1 leaves out every secret)
admin_accounts() ->
    [A || A <- accounts_from(fun() -> lyn_auth:accounts_with_role(?ADMIN_ROLES, 50) end), has_admin_role(A)].

has_admin_role(User) ->
    lists:member(lyn_bytes:lowercase(lyn_bytes:trim(text(maps:get(<<"role">>, User, maps:get(role, User, <<>>))))), ?ADMIN_ROLES).

api_dev_login(#lyn_req{method = <<"POST">>} = Req) ->
    case dev_login_allowed(Req) of
        false -> fail(403, <<"Quick admin picker is only available on localhost in development">>);
        true ->
            case lyn_dev_json:id(lyn_dev_json:body(Req)) of
                null -> fail(422, <<"Specify an admin account id">>);
                Id ->
                    case [A || A <- admin_accounts(), lyn_dev_json:same_id(maps:get(<<"id">>, A, null), Id)] of
                        [] -> fail(403, <<"Admin account not found or does not have an admin role">>);
                        [Picked | _] ->
                            lyn_auth:login(Picked),
                            User = normalize_user(Picked),
                            ok = lyn_auth:console_login(?SESSION_KEY, User),
                            lyn_auth:session_put(?MARK_KEY, quick_mark(User)),
                            ok_json(#{<<"user">> => lyn_dev_json:row(User)})
                    end
            end
    end;
api_dev_login(_) ->
    lyn_response:with_header(fail(405, <<"Method Not Allowed">>), <<"allow">>, <<"POST">>).

%% ---------------------------------------------------------------------------------------------
%% The API

api(Action, #lyn_req{method = M} = Req, Project) ->
    IsRbac = Action =:= <<"rbac">> orelse string:prefix(Action, <<"rbac/">>) =/= nomatch,
    case IsRbac andalso not may_use_rbac() of
        true -> fail(403, <<"Access Control is for administrators and accounts with the '", ?RBAC_ABILITY/binary, "' permission.">>);
        false ->
            try
                case Action of
                    <<"schema">> -> api_schema(Req, Project);
                    <<"docs">> when M =:= <<"GET">> -> ok_json(lyn_port_info:admin_docs());
                    <<"docs">> -> lyn_response:with_header(fail(405, <<"Method Not Allowed">>), <<"allow">>, <<"GET">>);
                    <<"invoke">> -> api_invoke(Req, Project);
                    <<"rbac">> -> api_rbac(Req, Project);
                    <<"rbac/permissions">> -> api_rbac_permissions(Req);
                    <<"rbac/roles">> -> api_rbac_roles(Req);
                    <<"rbac/groups">> -> api_rbac_groups(Req);
                    <<"rbac/inspect">> -> api_rbac_inspect(Req);
                    _ -> fail(404, <<"Unknown admin API endpoint">>)
                end
            catch
                error:{rbac, Msg} -> fail(422, Msg);
                throw:{bad_request, Status, Msg} -> fail(Status, Msg);
                throw:{admin_error, Status, Msg} -> fail(Status, Msg);
                throw:{accounts_unreadable, Class, Reason} -> accounts_unreadable(false, Class, Reason);
                throw:{lyn_rpc_error, Status, Msg, _} -> fail(Status, Msg);
                Class:Reason:Stack ->
                    logger:error("Lyn Admin ~ts failed: ~ts~n~p", [Action, lyn_mask:reason(Class, Reason), lyn_mask:stack(Stack)]),
                    fail(500, internal_message(Class, Reason))
            end
    end.

internal_message(Class, Reason) ->
    case allow_loopback_dev() of
        true -> lyn_mask:reason(Class, Reason);
        false -> <<"Internal Server Error">>
    end.

title() ->
    case maps:get(title, options(), undefined) of
        undefined ->
            case lyn_project:current() of
                #{config := #lyn_config{name = N}} when is_binary(N), N =/= <<>> -> <<N/binary, " Admin">>;
                _ -> <<"Lyn Admin">>
            end;
        T -> text(T)
    end.

studio_url() ->
    case maps:get(studio_url, options(), undefined) of
        F when is_function(F, 0) -> lyn_dev_json:address(text(F()));
        undefined ->
            case lyn_project:current() of
                #{config := #lyn_config{studio = true} = Cfg} ->
                    case lyn_config:is_prod(Cfg) of true -> null; false -> <<"/_lyn/studio">> end;
                _ -> null
            end;
        U -> lyn_dev_json:address(text(U))
    end.

page_vars() ->
    #{<<"__BASE_JSON__">> => lyn_port_info:script_json(prefix()),
      <<"__ADMIN_TITLE__">> => lyn_html:escape(title()),
      <<"__ADMIN_PREFIX__">> => lyn_html:escape(prefix())}.

login_html(Req, _Project) ->
    Accounts = [#{<<"id">> => lyn_dev_json:cell(maps:get(<<"id">>, A, null)),
                  <<"name">> => null_or_text(maps:get(<<"name">>, A, null)),
                  <<"email">> => null_or_text(maps:get(<<"email">>, A, null)),
                  <<"role">> => null_or_text(maps:get(<<"role">>, A, null))} || A <- dev_accounts(Req)],
    lyn_port_info:page("admin-login.html", (page_vars())#{
        <<"__LOGIN_JSON__">> => lyn_port_info:script_json(open_at_localhost(Req, #{<<"studioUrl">> => studio_url(), <<"devAccounts">> => Accounts}))}).

%% The developer, at a name such as myapp.test: the quick sign-in works for them at localhost, and the page says so
open_at_localhost(Req, Login) ->
    case is_developer(Req) andalso not lyn_devguard:asks_for_this_computer(Req) andalso unless_unreadable(fun has_users_table/0, false) of
        true -> Login#{<<"openAtLocalhost">> => true};
        false -> Login
    end.

api_schema(_Req, Project) ->
    Filter = ability() =/= undefined orelse guard() =/= undefined,
    #{items := Items, groups := Groups} = discover(Project, Filter),
    Count = fun(K) -> length([I || #{<<"kind">> := Kind} = I <- Items, Kind =:= K]) end,
    ByType = lists:foldl(fun(#{<<"type">> := T}, A) -> maps:update_with(T, fun(N) -> N + 1 end, 1, A) end, #{}, Items),
    User = unless_unreadable(fun active_admin_user/0, undefined),
    %% (the overview is there without a database too)
    Shown = fun(Fun) -> try length(Fun()) catch _:_ -> 0 end end,
    Perms = Shown(fun() -> lyn_rbac:discover(Project) end),
    ok_json(#{
        <<"title">> => title(),
        <<"prefix">> => prefix(),
        <<"framework">> => lyn_port_info:framework(maps:get(config, Project)),
        <<"features">> => lyn_port_info:admin_features(),
        <<"text">> => lyn_port_info:admin_text(),
        <<"rpcPath">> => <<"/_lyn/rpc">>,
        <<"studioUrl">> => studio_url(),
        <<"mode">> => case guarded() of true -> <<"guarded">>; false -> <<"dev-loopback">> end,
        <<"loggedIn">> => User =/= undefined,
        <<"loginAvailable">> => unless_unreadable(fun has_auth_backend/0, false),
        <<"user">> => case User of undefined -> null; _ -> lyn_dev_json:row(User) end,
        <<"rbacSummary">> => #{<<"permissions">> => Perms, <<"roles">> => Shown(fun lyn_rbac:list_roles/0), <<"groups">> => Shown(fun lyn_rbac:list_groups/0)},
        <<"counts">> => #{<<"total">> => length(Items), <<"groups">> => length(Groups), <<"endpoints">> => Count(<<"endpoint">>),
                          <<"rpcs">> => Count(<<"rpc">>), <<"adminRpcs">> => length(Items) - Count(<<"endpoint">>) - Count(<<"rpc">>),
                          <<"byType">> => ByType},
        <<"groups">> => Groups,
        <<"items">> => [maps:without([<<"_handler">>], I) || I <- Items]
    }).

%% ---------------------------------------------------------------------------------------------
%% Discovery

discover(#{config := Cfg} = Project, Filter) ->
    Opts = options(),
    AutoDiscover = maps:get(auto_discover, Opts, true) =/= false,
    IncludeAll = maps:get(include_all, Opts, false) =:= true,
    Files = maps:from_list([{M, F} || #{module := M, file := F} <- maps:get(compiled, Project, [])]),
    %% The project's own functions (not, say, a module Studio compiled for a demo)
    Fns = lists:sort(fun(A, B) -> maps:get(fqn, A) =< maps:get(fqn, B) end,
                     [F || #{module := M} = F <- lyn_server_registry:all_fns(), maps:is_key(M, Files)]),
    Found = lists:filtermap(fun(F) ->
        Kind = case {maps:get(route, F, undefined), maps:get(rpc, F, false)} of
            {#{method := _}, _} -> <<"endpoint">>;
            {_, true} -> case lyn_server_registry:is_allowed_rpc(maps:get(fqn, F)) of true -> <<"rpc">>; false -> <<"admin_rpc">> end;
            _ -> <<"admin_rpc">>
        end,
        Plain = maps:get(route, F, undefined) =:= undefined andalso maps:get(rpc, F, false) =/= true,
        Source = source(Cfg, maps:get(maps:get(module, F), Files), maps:get(line, F, 0)),
        case admin_meta(maps:get(admin, F, undefined)) of
            #{hidden := true} -> false;
            #{} = Meta -> {true, build_item(Kind, F, Meta, Source, <<"attribute">>, Files, Cfg)};
            undefined when Plain -> false;
            undefined ->
                case AutoDiscover andalso convention(F) of
                    true -> {true, build_item(Kind, F, infer_meta(F), Source, <<"convention">>, Files, Cfg)};
                    false when IncludeAll -> {true, build_item(Kind, F, infer_meta(F), Source, <<"all">>, Files, Cfg)};
                    false -> false
                end
        end
    end, Fns),
    Registered = [build_registered(Id, R) || {Id, R} <- lists:sort(maps:to_list(persistent_term:get({?MODULE, registered}, #{})))],
    Visible = [I || I <- Found ++ Registered, not Filter orelse can_access_item(I)],
    Items = lists:sort(fun(A, B) ->
        {maps:get(<<"order">>, A), string:lowercase(maps:get(<<"title">>, A)), maps:get(<<"id">>, A)}
            =< {maps:get(<<"order">>, B), string:lowercase(maps:get(<<"title">>, B)), maps:get(<<"id">>, B)}
    end, Visible),
    Groups = groups(Items),
    Slugs = maps:from_list([{Key, Slug} || {Key, #{<<"slug">> := Slug}} <- Groups]),
    #{items => [I#{<<"groupSlug">> => maps:get(string:lowercase(G), Slugs)} || #{<<"group">> := G} = I <- Items],
      groups => [G || {_, G} <- Groups]}.

%% [{lowercase name, group}], in the order of the tabs
groups(Items) ->
    Registered = persistent_term:get({?MODULE, groups}, #{}),
    Map = lists:foldl(fun(I, Acc) ->
        Name = maps:get(<<"group">>, I),
        Key = string:lowercase(Name),
        Reg = maps:get(Key, Registered, undefined),
        G0 = case maps:find(Key, Acc) of
            {ok, G} ->
                case {Reg, maps:get(<<"groupOrder">>, I)} of
                    {undefined, GO} when is_integer(GO) -> G#{<<"order">> => min(GO, maps:get(<<"order">>, G))};
                    _ -> G
                end;
            error ->
                RegName = case Reg of undefined -> Name; #{name := N} -> N end,
                #{<<"name">> => RegName, <<"slug">> => slugify(RegName),
                  <<"icon">> => case Reg of #{icon := Ic} -> text(Ic); _ -> <<>> end,
                  <<"order">> => case Reg of
                      #{order := O} when is_integer(O) -> O;
                      _ -> case maps:get(<<"groupOrder">>, I) of GO when is_integer(GO) -> GO; _ -> maps:get(<<"order">>, I) end
                  end,
                  <<"description">> => case Reg of #{description := D} -> text(D); _ -> <<>> end,
                  <<"count">> => 0, <<"types">> => #{}}
        end,
        T = maps:get(<<"type">>, I),
        Acc#{Key => G0#{<<"count">> => maps:get(<<"count">>, G0) + 1,
                        <<"types">> => maps:update_with(T, fun(N) -> N + 1 end, 1, maps:get(<<"types">>, G0))}}
    end, #{}, Items),
    unique_slugs(lists:sort(fun({_, A}, {_, B}) ->
        {maps:get(<<"order">>, A), string:lowercase(maps:get(<<"name">>, A))} =< {maps:get(<<"order">>, B), string:lowercase(maps:get(<<"name">>, B))}
    end, maps:to_list(Map)), ?OWN_TABS).

%% Two groups never share a tab: "R&D" and "R D", or two names without a Latin letter, come to the same slug
unique_slugs([], _Taken) -> [];
unique_slugs([{Key, #{<<"slug">> := Base} = G} | Rest], Taken) ->
    Slug = free_slug(Base, Base, 2, Taken),
    [{Key, G#{<<"slug">> := Slug}} | unique_slugs(Rest, [Slug | Taken])].

free_slug(Slug, Base, N, Taken) ->
    case lists:member(Slug, Taken) of
        true -> free_slug(<<Base/binary, "-", (integer_to_binary(N))/binary>>, Base, N + 1, Taken);
        false -> Slug
    end.

can_access_item(Item) ->
    case maps:get(<<"ability">>, Item, null) of
        A when is_binary(A), A =/= <<>> ->
            case ability() =/= undefined orelse guard() =/= undefined orelse current_user() =/= undefined of
                true -> can(A);
                false -> allow_loopback_dev()
            end;
        _ -> true
    end.

convention(F) ->
    PathHit = case maps:get(route, F, undefined) of
        #{path := P0} ->
            P = string:lowercase(text(P0)),
            P =:= <<"/admin">> orelse prefix_of(<<"/admin/">>, P) orelse P =:= <<"/api/admin">> orelse prefix_of(<<"/api/admin/">>, P)
                orelse binary:match(P, <<"/admin/">>) =/= nomatch;
        _ -> false
    end,
    Name = string:lowercase(text(maps:get(fun_atom, F, maps:get(name, F, <<>>)))),
    Mod = lists:last(binary:split(string:lowercase(text(maps:get(module, F, <<>>))), <<"lyne_">>, [global])),
    ModHit = Mod =:= <<"admin">> orelse prefix_of(<<"admin_">>, Mod) orelse suffix(Mod, <<"_admin">>),
    AuthHit = case maps:get(auth, F, undefined) of
        %% (-auth is true or a map: lyn_check refuses anything else)
        #{role := R} -> binary:match(string:lowercase(text(R)), <<"admin">>) =/= nomatch;
        _ -> false
    end,
    PathHit orelse prefix_of(<<"admin_">>, Name) orelse ModHit orelse AuthHit.

%% The -admin(...) value (the compiler makes it a map: `-admin(true)` is #{}) or what lyn_admin:register/3 was given,
%% with atom keys; `undefined` when there is none
admin_meta(undefined) -> undefined;
admin_meta(M) when is_map(M) ->
    maps:fold(fun(K, V, A) -> A#{key_atom(K) => V} end, #{}, M).

key_atom(K) when is_atom(K) -> K;
key_atom(K) when is_binary(K) -> try binary_to_existing_atom(K) catch _:_ -> K end;
key_atom(K) when is_list(K) -> key_atom(unicode:characters_to_binary(K));
key_atom(K) -> K.

infer_meta(F) ->
    Name = text(maps:get(fun_atom, F, maps:get(name, F, <<>>))),
    Lower = string:lowercase(Name),
    Route = maps:get(route, F, undefined),
    Method = case Route of #{method := M} -> string:uppercase(text(M)); _ -> <<"POST">> end,
    Group = case Route of
        #{path := P} ->
            Segs = [S || S <- binary:split(text(P), <<"/">>, [global, trim_all]), not prefix_of(<<":">>, S), not prefix_of(<<"*">>, S)],
            case lists:dropwhile(fun(S) -> lists:member(string:lowercase(S), [<<"api">>, <<"admin">>]) end, Segs) of
                [First | _] -> humanize(First);
                [] -> <<"General">>
            end;
        _ -> <<"General">>
    end,
    HasParams = maps:get(arity, F, 0) > 0,
    Re = fun(Pat, Subject) -> re:run(Subject, Pat) =/= nomatch end,
    Type = case {Re(<<"^(import_|csv_import|bulk_import)">>, Lower), Re(<<"(stats|metrics|kpi|summary|overview|counts)">>, Lower),
                 Re(<<"(audit|log|logs|activity|activities|events|feed|history)">>, Lower), Re(<<"(chart|breakdown|series|trend|distribution)">>, Lower),
                 Re(<<"(health|status|info|config|detail|inspect|get_|show_)">>, Lower)} of
        {true, _, _, _, _} -> import;
        {_, true, _, _, _} -> stats;
        {_, _, true, _, _} -> log;
        {_, _, _, true, _} -> chart;
        {_, _, _, _, true} -> detail;
        _ ->
            case Method =:= <<"GET">> orelse Re(<<"^(list_|all_|search_|find_|browse_|fetch_)">>, Lower) of
                true -> table;
                false ->
                    case Method =:= <<"DELETE">> orelse Re(<<"^(delete_|remove_|purge_|prune_|clear_|reset_|flush_|run_|trigger_|dispatch_|revoke_|suspend_|ban_)">>, Lower) of
                        true -> action;
                        false ->
                            %% An endpoint's arguments are a request map, not fields
                            case HasParams andalso Route =:= undefined of true -> form; false -> action end
                    end
            end
    end,
    Danger = Method =:= <<"DELETE">> orelse Re(<<"(delete|remove|purge|prune|flush|revoke|reset|drop|destroy|ban|suspend)">>, Lower),
    #{group => Group, type => Type, title => humanize(Name), danger => Danger,
      confirm => case Danger of true -> <<"Are you sure you want to run ", (humanize(Name))/binary, "?">>; false -> null end}.

build_item(Kind, F, Meta, Source, Discovery, Files, Cfg) ->
    Fqn = maps:get(fqn, F),
    Name = text(maps:get(fun_atom, F, maps:get(name, F, <<>>))),
    Route = maps:get(route, F, undefined),
    {Method, Path, Placeholders} = case Route of
        #{method := M, path := P} -> {string:uppercase(text(M)), page_path(text(P)), placeholders(text(P))};
        _ -> {<<"POST">>, null, []}
    end,
    Fields = field_list(maps:get(fields, Meta, #{})),
    Params = case Kind of
        <<"endpoint">> -> endpoint_params(Method, Placeholders, Fields);
        _ -> fn_params(F, Fields)
    end,
    Description = case text(maps:get(description, Meta, <<>>)) of
        <<>> -> doc_comment(maps:get(maps:get(module, F), Files), maps:get(doc_line, F, maps:get(line, F, 0)));
        D -> D
    end,
    Ability = case maps:get(ability, Meta, undefined) of
        undefined -> case maps:get(permission, F, []) of [P1 | _] -> text(P1); _ -> null end;
        A -> text(A)
    end,
    _ = Cfg,
    Item = base_item(Meta, Name, Params),
    Item#{
        <<"id">> => case Kind of <<"endpoint">> -> <<"endpoint:", Method/binary, ":", (text(maps:get(path, Route)))/binary>>; _ -> <<Kind/binary, ":", Fqn/binary>> end,
        <<"kind">> => Kind,
        <<"description">> => Description,
        <<"ability">> => Ability,
        <<"method">> => Method,
        <<"path">> => Path,
        <<"fn">> => Fqn,
        <<"placeholders">> => Placeholders,
        <<"attributes">> => lyn_studio:describe(F),
        <<"source">> => Source,
        <<"discovery">> => Discovery
    }.

build_registered(Id, #{handler := Fun, meta := Meta0}) ->
    Meta = admin_meta(Meta0),
    Fields = field_list(maps:get(fields, Meta, [])),
    Params = [param(N, value_type(Opts, <<"mixed">>), Opts, <<"arg">>) || {N, Opts} <- Fields],
    {module, Mod} = erlang:fun_info(Fun, module),
    Item = base_item(Meta, Id, Params),
    Item#{
        <<"id">> => <<"registered:", Id/binary>>,
        <<"kind">> => <<"admin_rpc">>,
        <<"description">> => text(maps:get(description, Meta, <<>>)),
        <<"ability">> => case maps:get(ability, Meta, undefined) of undefined -> null; A -> text(A) end,
        <<"method">> => <<"POST">>,
        <<"path">> => null,
        <<"fn">> => Id,
        <<"placeholders">> => [],
        <<"attributes">> => [],
        <<"source">> => atom_to_binary(Mod),
        <<"discovery">> => <<"registered">>
    }.

base_item(Meta, Name, Params) ->
    Group = case text(maps:get(group, Meta, <<>>)) of <<>> -> <<"General">>; G -> G end,
    Type = case text(maps:get(type, Meta, <<>>)) of
        <<>> -> <<"action">>;
        T -> case lists:member(T, [<<"table">>, <<"stats">>, <<"chart">>, <<"log">>, <<"detail">>, <<"form">>, <<"import">>, <<"action">>, <<"custom">>]) of
                 true -> T; false -> <<"custom">> end
    end,
    HasRequired = lists:any(fun(#{<<"required">> := R, <<"default">> := D}) -> R andalso (D =:= null orelse D =:= <<>>) end, Params),
    %% (what changes something never runs by itself, whatever the app says)
    AutoLoad = lists:member(Type, [<<"table">>, <<"stats">>, <<"chart">>, <<"log">>, <<"detail">>])
        andalso case maps:get(auto_load, Meta, undefined) of
            B when is_boolean(B) -> B;
            _ -> not HasRequired
        end,
    DefaultSubmit = case Type of
        <<"table">> -> <<"Load">>; <<"log">> -> <<"Load">>;
        <<"stats">> -> <<"Fetch">>; <<"chart">> -> <<"Fetch">>; <<"detail">> -> <<"Fetch">>;
        <<"form">> -> <<"Submit">>; <<"action">> -> <<"Run Action">>; <<"import">> -> <<"Import CSV">>;
        _ -> <<"Execute">>
    end,
    #{
        <<"group">> => Group,
        <<"groupSlug">> => slugify(Group),
        <<"groupOrder">> => case maps:get(group_order, Meta, undefined) of N when is_integer(N) -> N; _ -> null end,
        <<"type">> => Type,
        <<"title">> => case string:trim(text(maps:get(title, Meta, <<>>))) of <<>> -> humanize(Name); Tt -> Tt end,
        <<"icon">> => text(maps:get(icon, Meta, <<>>)),
        <<"order">> => case maps:get(order, Meta, 100) of O when is_integer(O) -> O; _ -> 100 end,
        <<"hasUpload">> => lists:any(fun(#{<<"input">> := In}) -> In =:= <<"file">> end, Params),
        <<"params">> => Params,
        <<"columns">> => [text(C) || C <- case maps:get(columns, Meta, []) of L when is_list(L) -> L; _ -> [] end],
        <<"confirm">> => case maps:get(confirm, Meta, null) of null -> null; undefined -> null; C -> text(C) end,
        <<"danger">> => maps:get(danger, Meta, false) =:= true,
        <<"autoLoad">> => AutoLoad,
        <<"submitLabel">> => case string:trim(text(maps:get(submit_label, Meta, <<>>))) of <<>> -> DefaultSubmit; S -> S end
    }.

%% `fields` as a map or an ordered list of {Name, Opts}; names as binaries (atoms and strings work)
field_list(M) when is_map(M) -> lists:sort([{text(K), opts(V)} || {K, V} <- maps:to_list(M)]);
field_list(L) when is_list(L) -> [{text(K), opts(V)} || {K, V} <- L];
field_list(_) -> [].

opts(V) when is_map(V) -> maps:fold(fun(K, X, A) -> A#{key_atom(K) => X} end, #{}, V);
opts(_) -> #{}.

%% (the compiler gives every server function both, one type per parameter)
fn_params(#{params := Names, param_types := Types}, Fields) ->
    [begin
         Snake = lyn_server_registry:snake(N),
         Opts = proplists:get_value(Snake, Fields, proplists:get_value(N, Fields, #{})),
         param(Snake, value_type(Opts, T), Opts, <<"arg">>)
     end || {N, T} <- lists:zip(Names, Types)].

endpoint_params(Method, Placeholders, Fields) ->
    TakesBody = lists:member(Method, [<<"POST">>, <<"PUT">>, <<"PATCH">>]),
    FromPath = [param(P, value_type(proplists:get_value(P, Fields, #{}), <<"string">>), proplists:get_value(P, Fields, #{}), <<"path">>) || P <- Placeholders],
    Others = [begin
                  Source = case text(maps:get(type, Opts, <<>>)) of
                      <<"file">> -> <<"file">>;
                      _ when TakesBody -> <<"body">>;
                      _ -> <<"query">>
                  end,
                  param(N, value_type(Opts, default_type(Opts)), Opts, Source)
              end || {N, Opts} <- Fields, not lists:member(N, Placeholders)],
    FromPath ++ Others.

default_type(Opts) ->
    case text(maps:get(type, Opts, <<>>)) of
        <<"number">> -> <<"float">>;
        <<"checkbox">> -> <<"bool">>;
        <<"json">> -> <<"array">>;
        _ -> <<"string">>
    end.

value_type(Opts, Default) ->
    case text(maps:get(value_type, Opts, <<>>)) of
        V when V =:= <<"int">>; V =:= <<"float">>; V =:= <<"bool">>; V =:= <<"string">>; V =:= <<"array">>; V =:= <<"mixed">> -> V;
        _ -> Default
    end.

param(Name, ValueType, Opts, Source) ->
    Options = options_list(maps:get(options, Opts, undefined)),
    Input = case text(maps:get(type, Opts, <<>>)) of
        <<>> when Options =/= [] -> <<"select">>;
        <<>> -> infer_input(Name, ValueType);
        T -> string:lowercase(T)
    end,
    #{
        <<"name">> => Name,
        <<"label">> => case maps:get(label, Opts, undefined) of undefined -> humanize(Name); L -> text(L) end,
        <<"valueType">> => ValueType,
        <<"input">> => Input,
        <<"source">> => Source,
        <<"required">> => maps:get(required, Opts, true) =/= false,
        <<"nullable">> => false,
        <<"default">> => json_value(maps:get(default, Opts, null)),
        <<"placeholder">> => text(maps:get(placeholder, Opts, <<>>)),
        <<"help">> => text(maps:get(help, Opts, <<>>)),
        <<"options">> => Options,
        <<"min">> => json_value(maps:get(min, Opts, null)),
        <<"max">> => json_value(maps:get(max, Opts, null)),
        <<"step">> => case maps:get(step, Opts, undefined) of
            undefined -> case ValueType of <<"int">> -> <<"1">>; <<"float">> -> <<"any">>; _ -> null end;
            S -> json_value(S)
        end,
        <<"rows">> => case maps:get(rows, Opts, 3) of R when is_integer(R) -> R; _ -> 3 end
    }.

options_list(undefined) -> [];
options_list(M) when is_map(M) -> [#{<<"value">> => text(K), <<"label">> => text(V)} || {K, V} <- lists:sort(maps:to_list(M))];
options_list(L) when is_list(L) ->
    case io_lib:printable_unicode_list(L) andalso L =/= [] of
        true -> [#{<<"value">> => text(L), <<"label">> => text(L)}];
        false ->
            [case O of
                 {V, Lbl} -> #{<<"value">> => text(V), <<"label">> => text(Lbl)};
                 #{} -> #{<<"value">> => text(maps:get(value, O, maps:get(<<"value">>, O, <<>>))),
                          <<"label">> => text(maps:get(label, O, maps:get(<<"label">>, O, maps:get(value, O, maps:get(<<"value">>, O, <<>>)))))};
                 _ -> #{<<"value">> => text(O), <<"label">> => text(O)}
             end || O <- L]
    end;
options_list(_) -> [].

infer_input(Name, Type) ->
    Lower = string:lowercase(Name),
    Re = fun(P) -> re:run(Lower, P) =/= nomatch end,
    if
        Type =:= <<"bool">> -> <<"checkbox">>;
        Type =:= <<"int">>; Type =:= <<"float">> -> <<"number">>;
        Type =:= <<"array">> -> <<"json">>;
        true ->
            case {Re(<<"(password|passwd|secret|token)">>), Re(<<"email">>), Re(<<"(^date$|_date$|due_date|start_date|end_date)">>),
                  Re(<<"(^url$|_url$|website|endpoint|webhook)">>),
                  Re(<<"(body|content|description|notes|bio|message|reason|sql|json|payload|markdown|html)">>)} of
                {true, _, _, _, _} -> <<"password">>;
                {_, true, _, _, _} -> <<"email">>;
                {_, _, true, _, _} -> <<"date">>;
                {_, _, _, true, _} -> <<"url">>;
                {_, _, _, _, true} -> <<"textarea">>;
                _ -> <<"text">>
            end
    end.

%% `/api/admin/users/:user_id::int` is `/api/admin/users/{user_id}` for the page
page_path(Path) ->
    Segs = [case S of
                <<":", Rest/binary>> -> <<"{", (hd(binary:split(Rest, <<"::">>)))/binary, "}">>;
                <<"*", Rest/binary>> when Rest =/= <<>> -> <<"{", Rest/binary, "}">>;
                _ -> S
            end || S <- binary:split(Path, <<"/">>, [global])],
    iolist_to_binary(lists:join(<<"/">>, Segs)).

placeholders(Path) ->
    [N || S <- binary:split(Path, <<"/">>, [global, trim_all]),
          N <- case S of
                   <<":", Rest/binary>> -> [hd(binary:split(Rest, <<"::">>))];
                   <<"*", Rest/binary>> when Rest =/= <<>> -> [Rest];
                   _ -> []
               end].

source(#lyn_config{root = Root0}, File, Line) ->
    Root = unicode:characters_to_binary(filename:absname(unicode:characters_to_list(Root0))),
    Abs = unicode:characters_to_binary(filename:absname(text(File))),
    Rel = case string:prefix(Abs, <<Root/binary, "/">>) of nomatch -> Abs; R -> R end,
    case Line of L when is_integer(L), L > 0 -> <<Rel/binary, ":", (integer_to_binary(L))/binary>>; _ -> Rel end.

%% The %% comment line right above a function's attributes
doc_comment(File, Line) when is_integer(Line), Line > 1 ->
    case file:read_file(text(File)) of
        {ok, Src} ->
            Lines = binary:split(Src, [<<"\r\n">>, <<"\n">>], [global]),
            Above = lists:reverse(lists:sublist(Lines, Line - 1)),
            Comments = lists:takewhile(fun(L) -> prefix_of(<<"%">>, string:trim(L)) end, Above),
            case [C || C <- lists:reverse(Comments), C =/= <<>>] of
                [] -> <<>>;
                Block ->
                    Texts = [string:trim(string:trim(string:trim(L), leading, "%")) || L <- Block],
                    case [T || T <- Texts, T =/= <<>>] of [First | _] -> First; [] -> <<>> end
            end;
        _ -> <<>>
    end;
doc_comment(_, _) -> <<>>.

%% ---------------------------------------------------------------------------------------------
%% Invoke

api_invoke(#lyn_req{method = <<"POST">>} = Req, Project) ->
    Body = lyn_dev_json:body(Req),
    Id = case maps:get(<<"id">>, Body, null) of Id0 when is_binary(Id0) -> lyn_bytes:trim(Id0); _ -> <<>> end,
    case Id of
        <<_, _/binary>> ->
            Args = case maps:get(<<"args">>, Body, #{}) of A when is_map(A) -> A; _ -> #{} end,
            #{items := Items} = discover(Project, false),
            case [I || #{<<"id">> := I0} = I <- Items, I0 =:= Id] of
                [] -> fail(404, <<"Unknown admin action '", Id/binary, "'">>);
                [Item | _] ->
                    case can_access_item(Item) of
                        false -> fail(403, <<"Forbidden">>);
                        true -> invoke(Item, Args, Req)
                    end
            end;
        _ -> fail(400, <<"Specify an admin item id">>)
    end;
api_invoke(_, _) ->
    lyn_response:with_header(fail(405, <<"Method Not Allowed">>), <<"allow">>, <<"POST">>).

invoke(#{<<"kind">> := <<"admin_rpc">>, <<"discovery">> := <<"registered">>, <<"fn">> := RegId} = Item, Args, _Req) ->
    #{handler := Fun} = maps:get(RegId, persistent_term:get({?MODULE, registered}, #{})),
    Values = [arg_value(P, Args) || P <- maps:get(<<"params">>, Item)],
    timed(fun() ->
        try {ok, apply(Fun, Values)}
        catch
            throw:{lyn_rpc_error, S, M, E} -> {error, S, M, E};
            C:R:St -> {exception, C, R, St}
        end
    end);
invoke(#{<<"kind">> := <<"endpoint">>, <<"fn">> := Fqn} = Item, Args, Req) ->
    Entry = lyn_server_registry:get_fn(Fqn),
    %% The endpoint sees the request it would get at its own URL: path values, the query, a JSON body; not the
    %% console's own request
    Method = maps:get(<<"method">>, Item, <<"GET">>),
    Params = maps:get(<<"params">>, Item),
    Given = [{P, arg_value(P, Args)} || P <- Params],
    Source = fun(S) -> maps:from_list([{N, V} || {#{<<"name">> := N} = P, V} <- Given, V =/= undefined, maps:get(<<"source">>, P, <<"body">>) =:= S]) end,
    Declared = [N || #{<<"name">> := N} <- Params],
    Extra = maps:filter(fun(K, V) -> V =/= null andalso not lists:member(K, Declared) end, Args),
    HasBody = not lists:member(Method, [<<"GET">>, <<"HEAD">>, <<"DELETE">>]),
    PathText = Source(<<"path">>),
    case typed_path_values(Entry, PathText) of
        {error, Name, Type} -> fail(422, <<"'", Name/binary, "' must be ", (a_type(Type))/binary, ".">>);
        {ok, PathValues} -> invoke_endpoint(Entry, Item, Method, HasBody, PathText, PathValues, Source, Extra, Req)
    end;
invoke(#{<<"fn">> := Fqn} = Item, Args, Req) ->
    Entry = lyn_server_registry:get_fn(Fqn),
    Values = [arg_value(P, Args) || P <- maps:get(<<"params">>, Item)],
    with_middleware(Entry, Req, fun(R) -> lyn_server_registry:invoke(Entry, Values, R) end).

invoke_endpoint(Entry, Item, Method, HasBody, PathText, PathValues, Source, Extra, Req) ->
    Query = case HasBody of true -> Source(<<"query">>); false -> maps:merge(Extra, Source(<<"query">>)) end,
    Body = case HasBody of true -> maps:merge(Extra, Source(<<"body">>)); false -> #{} end,
    Target = Req#lyn_req{method = Method, path = endpoint_url(maps:get(<<"path">>, Item, <<"/">>), PathText),
                         params = PathValues, query = Query, form = #{},
                         json = case HasBody of true -> Body; false -> undefined end,
                         body = case HasBody of true -> lyn_json:encode(Body); false -> <<>> end},
    with_middleware(Entry, Target, fun(R) -> lyn_server_registry:dispatch_endpoint(Entry, PathValues, R) end).

%% Path values typed as the route says (`:id::int`), as the router would give them
typed_path_values(Entry, Values) ->
    Route = case maps:get(route, Entry, undefined) of #{path := P} -> text(P); _ -> <<>> end,
    Types = maps:from_list([case binary:split(Rest, <<"::">>) of [N, T] -> {N, T}; [N] -> {N, <<"str">>} end
                            || <<":", Rest/binary>> <- binary:split(Route, <<"/">>, [global, trim_all])]),
    maps:fold(fun(_, _, {error, _, _} = E) -> E;
                 (K, V, {ok, Acc}) ->
                     case lyn_router:coerce_param(text(V), maps:get(K, Types, <<"str">>)) of
                         {ok, Typed} -> {ok, Acc#{K => Typed}};
                         error -> {error, K, maps:get(K, Types)}
                     end
              end, {ok, #{}}, Values).

a_type(<<"int">>) -> <<"a whole number">>;
a_type(<<"integer">>) -> <<"a whole number">>;
a_type(<<"float">>) -> <<"a number">>;
a_type(<<"bool">>) -> <<"true or false">>.

%% /api/admin/notes/{id} with id 7: /api/admin/notes/7
endpoint_url(Path, Values) ->
    maps:fold(fun(K, V, P) -> binary:replace(P, <<"{", K/binary, "}">>, uri_string:quote(text(V)), [global]) end, Path, Values).

%% The function's own middleware runs first, as it would for any other way in
with_middleware(Entry, Req, Call) ->
    Key = {?MODULE, invoke_result},
    timed(fun() ->
        erase(Key),
        Res = lyn_pipeline:run(maps:get(middleware, Entry, []), Req, fun(R) ->
            put(Key, Call(R)),
            lyn_response:json(#{})
        end),
        case erase(Key) of
            undefined ->
                %% A middleware answered instead
                #lyn_res{status = S, body = B} = Res,
                Decoded = case lyn_json:decode_safe(iolist_to_binary(B)) of {ok, D} -> D; _ -> iolist_to_binary(B) end,
                case S < 400 of
                    true -> {ok, Decoded};
                    false -> {error, S, case Decoded of #{<<"error">> := E} -> E; _ -> lyn_response:reason_phrase(S) end, #{}}
                end;
            Result -> Result
        end
    end).

timed(Fun) ->
    T0 = erlang:monotonic_time(microsecond),
    Result = Fun(),
    Ms = round((erlang:monotonic_time(microsecond) - T0) / 10) / 100,
    case Result of
        {ok, #lyn_res{status = S, body = B}} ->
            Body = iolist_to_binary(B),
            Val = case lyn_json:decode_safe(Body) of {ok, D} -> D; _ -> Body end,
            lyn_response:json(#{<<"ok">> => S < 400, <<"status">> => S, <<"result">> => Val, <<"durationMs">> => Ms}, case S >= 400 of true -> S; false -> 200 end);
        {ok, Value} ->
            lyn_response:json(#{<<"ok">> => true, <<"status">> => 200, <<"result">> => json_value(Value), <<"durationMs">> => Ms});
        {error, 422, Msg, Errors} ->
            lyn_response:json(#{<<"ok">> => false, <<"status">> => 422, <<"error">> => masked(Msg), <<"errors">> => Errors, <<"durationMs">> => Ms}, 422);
        {error, Status, Msg, Data} ->
            Base = #{<<"ok">> => false, <<"status">> => Status, <<"error">> => masked(Msg), <<"durationMs">> => Ms},
            lyn_response:json(case Data of M when is_map(M), map_size(M) > 0 -> Base#{<<"data">> => M}; _ -> Base end, Status);
        {exception, Class, Reason, Stack} ->
            logger:error("Lyn Admin invoke failed: ~ts~n~p", [lyn_mask:reason(Class, Reason), lyn_mask:stack(Stack)]),
            lyn_response:json(#{<<"ok">> => false, <<"status">> => 500, <<"error">> => internal_message(Class, Reason), <<"durationMs">> => Ms}, 500)
    end.

%% (the message is a text, or what a middleware answered with)
masked(Msg) when is_binary(Msg) -> lyn_mask:message(Msg);
masked(Msg) -> Msg.

%% A named argument; an empty optional field gives its default
arg_value(#{<<"name">> := N, <<"default">> := Default, <<"required">> := Required}, Args) ->
    case maps:get(N, Args, undefined) of
        V when V =:= undefined; V =:= null; V =:= <<>> ->
            case {Default, Required} of
                {null, _} when V =:= <<>> -> V;
                {null, _} -> undefined;
                _ -> Default
            end;
        V -> V
    end.

%% Values for JSON: atoms other than true/false/null, tuples and the like become text
json_value(V) when is_binary(V); is_number(V); is_boolean(V); V =:= null -> V;
json_value(undefined) -> null;
json_value(A) when is_atom(A) -> atom_to_binary(A);
json_value(M) when is_map(M) -> maps:fold(fun(K, X, Acc) -> Acc#{json_key(K) => json_value(X)} end, #{}, M);
json_value(L) when is_list(L) ->
    case io_lib:printable_unicode_list(L) andalso L =/= [] of
        true -> unicode:characters_to_binary(L);
        false -> [json_value(X) || X <- L]
    end;
json_value(#lyn_res{body = B}) -> iolist_to_binary(B);
json_value(T) -> unicode:characters_to_binary(io_lib:format("~0tp", [T])).

json_key(K) when is_binary(K) -> K;
json_key(K) when is_atom(K) -> atom_to_binary(K);
json_key(K) when is_integer(K) -> integer_to_binary(K);
json_key(K) -> text(K).

%% ---------------------------------------------------------------------------------------------
%% Access Control (lyn_rbac)

may_use_rbac() -> is_unlimited() orelse can(?RBAC_ABILITY).

%% May change every role and group, rather than only hand out what they hold
is_unlimited() ->
    case maps:get(ability, options(), undefined) =:= undefined andalso ability() =:= undefined andalso guard() =:= undefined of
        true -> true;
        false ->
            case current_user() of
                undefined -> guard() =/= undefined;
                U -> is_administrator(U)
            end
    end.

require_grantable(Perms) ->
    case is_unlimited() of
        true -> ok;
        false ->
            Held = lyn_permissions:grants_for(current_user()),
            [throw({admin_error, 403, <<"This needs the '", P/binary, "' permission, which your account doesn't have.">>})
             || P <- Perms, not lists:any(fun(G) -> lyn_rbac:matches(G, P) end, Held)],
            ok
    end.

%% The check and the change in one transaction: a role mustn't get more in between than what was checked
checked(Check, Change) ->
    lyn_rbac:ensure_tables(),
    lyn_db:transaction(fun() -> Check(), Change() end).

method_not_allowed(Allow) ->
    lyn_response:with_header(fail(405, <<"Method Not Allowed">>), <<"allow">>, Allow).

api_rbac(#lyn_req{method = <<"GET">>}, Project) ->
    %% (its tables may be missing: the first change makes them, reading doesn't. A database that can't be read is an
    %% error, or it would look as if nobody had a role.)
    Connected = readable_db(),
    ok_json(#{<<"dbAvailable">> => Connected, <<"permissions">> => lyn_rbac:discover(Project),
              <<"roles">> => lyn_rbac:list_roles(), <<"groups">> => lyn_rbac:list_groups(), <<"users">> => rbac_users()});
api_rbac(_, _) -> method_not_allowed(<<"GET">>).

readable_db() ->
    lyn_db:is_connected() andalso is_list(lyn_db:tables()).

rbac_users() ->
    %% (without an id column: nobody a group could have as its member)
    case has_users_table() andalso lists:any(fun(#{<<"name">> := N}) -> N =:= <<"id">> end, lyn_db:columns(<<"users">>)) of
        false -> [];
        true ->
            [#{<<"id">> => text(maps:get(<<"id">>, R, <<>>)),
               <<"name">> => hd([T || V <- [maps:get(<<"name">>, R, null), maps:get(<<"email">>, R, null), <<"#", (text(maps:get(<<"id">>, R, <<>>)))/binary>>],
                                      T <- [text(V)], T =/= <<>>]),
               <<"email">> => text(maps:get(<<"email">>, R, <<>>)),
               <<"role">> => text(maps:get(<<"role">>, R, <<>>))}
             || R <- lyn_db:query(<<"SELECT * FROM users ORDER BY id LIMIT 200">>, [])]
    end.

api_rbac_permissions(#lyn_req{method = <<"POST">>} = Req) ->
    B = lyn_dev_json:body(Req, required),
    Key = lyn_dev_json:text(<<"key">>, B),
    require_grantable([Key]),
    ok_json(#{<<"permission">> => lyn_rbac:save_permission(Key, lyn_dev_json:text(<<"label">>, B), lyn_dev_json:text(<<"category">>, B),
                                                            lyn_dev_json:text(<<"description">>, B))});
api_rbac_permissions(#lyn_req{method = <<"DELETE">>} = Req) ->
    case lyn_dev_json:trimmed(<<"key">>, deleted(Req, <<"key">>)) of
        <<>> -> fail(400, <<"Permission key is required">>);
        Key ->
            %% (it is taken away from every role that has it)
            require_grantable([Key]),
            ok_json(#{<<"deleted">> => lyn_rbac:delete_permission(Key)})
    end;
api_rbac_permissions(_) -> method_not_allowed(<<"POST, DELETE">>).

%% What to delete: the body's field or, without a body, the query's
deleted(#lyn_req{body = Raw, query = Query} = Req, Key) ->
    case lyn_bytes:trim(Raw) of
        <<>> -> maps:with([Key], Query);
        _ -> lyn_dev_json:body(Req)
    end.

%% A role's or a group's own short name, when the body has one
slug_field(B) ->
    case lyn_dev_json:trimmed(<<"slug">>, B) of <<>> -> undefined; Slug -> Slug end.

role_permissions(null) -> [];
role_permissions(Id) -> case lyn_rbac:get_role(Id) of #{<<"permissions">> := P} -> P; _ -> [] end.

group_permissions(null) -> [];
group_permissions(Id) -> case lyn_rbac:get_group(Id) of #{<<"effectivePermissions">> := P} -> P; _ -> [] end.

api_rbac_roles(#lyn_req{method = <<"POST">>} = Req) ->
    B = lyn_dev_json:body(Req, required),
    Id = lyn_dev_json:row_id(B),
    Perms = lyn_dev_json:texts(<<"permissions">>, B),
    Slug = slug_field(B),
    ok_json(#{<<"role">> => checked(fun() -> require_grantable(Perms ++ role_permissions(Id)) end, fun() -> lyn_rbac:save_role(null_to_undefined(Id), lyn_dev_json:text(<<"name">>, B), Slug, lyn_dev_json:text(<<"description">>, B), Perms) end)});
api_rbac_roles(#lyn_req{method = <<"DELETE">>} = Req) ->
    case lyn_dev_json:row_id(deleted(Req, <<"id">>)) of
        null -> fail(400, <<"Role id is required">>);
        Id ->
            ok_json(#{<<"deleted">> => checked(fun() -> require_grantable(role_permissions(Id)) end, fun() -> lyn_rbac:delete_role(Id) end)})
    end;
api_rbac_roles(_) -> method_not_allowed(<<"POST, DELETE">>).

api_rbac_groups(#lyn_req{method = <<"POST">>} = Req) ->
    B = lyn_dev_json:body(Req, required),
    Id = lyn_dev_json:row_id(B),
    RoleIds = lyn_dev_json:row_ids(<<"roleIds">>, B),
    Members = lyn_dev_json:texts(<<"memberIds">>, B),
    Slug = slug_field(B),
    ok_json(#{<<"group">> => checked(fun() -> require_grantable(lists:append([role_permissions(R) || R <- RoleIds]) ++ group_permissions(Id)) end,
                                     fun() -> lyn_rbac:save_group(null_to_undefined(Id), lyn_dev_json:text(<<"name">>, B), Slug, lyn_dev_json:text(<<"description">>, B),
                                                                      RoleIds, Members) end)});
api_rbac_groups(#lyn_req{method = <<"DELETE">>} = Req) ->
    case lyn_dev_json:row_id(deleted(Req, <<"id">>)) of
        null -> fail(400, <<"User group id is required">>);
        Id ->
            ok_json(#{<<"deleted">> => checked(fun() -> require_grantable(group_permissions(Id)) end, fun() -> lyn_rbac:delete_group(Id) end)})
    end;
api_rbac_groups(_) -> method_not_allowed(<<"POST, DELETE">>).

api_rbac_inspect(#lyn_req{method = <<"GET">>, query = Q}) ->
    case lyn_bytes:trim(text(maps:get(<<"userId">>, Q, <<>>))) of
        <<>> -> fail(400, <<"Specify userId">>);
        Asked ->
            %% ("007" is somebody else than 7)
            Uid = case (try binary_to_integer(Asked) catch _:_ -> undefined end) of
                N when is_integer(N) -> case integer_to_binary(N) of Asked -> N; _ -> Asked end;
                undefined -> Asked
            end,
            _ = readable_db(),
            Known = lyn_auth:find_account(Uid, <<>>) =/= undefined,
            #{user := User, groups := Groups, roles := Roles, permissions := Perms} = lyn_rbac:inspect_user(Uid),
            case Known orelse (not has_users_table() andalso (Groups =/= [] orelse Roles =/= [])) of
                false -> fail(404, <<"No user has the id ", Asked/binary>>);
                true ->
                    Check = case lyn_bytes:trim(text(maps:get(<<"check">>, Q, <<>>))) of
                        <<>> -> #{};
                        Key -> #{<<"check">> => #{<<"key">> => Key, <<"allowed">> => lyn_permissions:allowed(User, Key)}}
                    end,
                    %% (only what the users list shows of them)
                    ok_json(Check#{<<"user">> => lyn_dev_json:row(maps:with([<<"id">>, <<"name">>, <<"email">>, <<"role">>], User)),
                                   <<"groups">> => Groups, <<"roles">> => Roles, <<"permissions">> => Perms})
            end
    end;
api_rbac_inspect(_) -> method_not_allowed(<<"GET">>).

%% ---------------------------------------------------------------------------------------------

%% A column whose values are never shown: password, secret, token, hash ...
secret_column(C) -> re:run(text(C), ?SECRET_COLUMN, [caseless]) =/= nomatch.

%% Every response of the console: never cached, never framed, not for other sites
secure(#lyn_res{headers = H} = Res) ->
    Res#lyn_res{headers = H#{
        <<"cache-control">> => <<"no-store">>,
        <<"x-content-type-options">> => <<"nosniff">>,
        <<"x-frame-options">> => <<"DENY">>,
        <<"content-security-policy">> => <<"frame-ancestors 'none'">>,
        <<"cross-origin-resource-policy">> => <<"same-origin">>,
        <<"referrer-policy">> => <<"no-referrer">>
    }}.

html(Body, Status) ->
    lyn_response:new(Body, Status, #{<<"content-type">> => <<"text/html; charset=utf-8">>}).

ok_json(Map) -> lyn_response:json(Map#{<<"ok">> => true}, 200).

%% (a refusal can repeat what was sent, or an address with its password)
fail(Status, Msg) -> lyn_response:json(#{<<"ok">> => false, <<"error">> => lyn_mask:message(Msg)}, Status).

humanize(Text) ->
    S1 = re:replace(text(Text), <<"([a-z])([A-Z])">>, <<"\\1 \\2">>, [global, {return, binary}]),
    S2 = re:replace(S1, <<"[_\\-.]+">>, <<" ">>, [global, {return, binary}]),
    Words = [W || W <- binary:split(string:lowercase(string:trim(S2)), <<" ">>, [global]), W =/= <<>>],
    iolist_to_binary(lists:join(<<" ">>, [string:titlecase(W) || W <- Words])).

slugify(Text) ->
    case string:trim(string:lowercase(re:replace(text(Text), <<"[^a-zA-Z0-9]+">>, <<"-">>, [global, {return, binary}])), both, "-") of
        <<>> -> <<"general">>;
        S -> S
    end.

prefix_of(P, B) -> string:prefix(B, P) =/= nomatch.

suffix(Bin, S) ->
    byte_size(Bin) >= byte_size(S) andalso binary:part(Bin, byte_size(Bin) - byte_size(S), byte_size(S)) =:= S.

null_to_undefined(null) -> undefined;
null_to_undefined(V) -> V.

null_or_text(null) -> null;
null_or_text(undefined) -> null;
null_or_text(V) -> text(V).

text(B) when is_binary(B) -> B;
text(I) when is_integer(I) -> integer_to_binary(I);
text(F) when is_float(F) -> float_to_binary(F, [short]);
text(null) -> <<>>;
text(undefined) -> <<>>;
text(A) when is_atom(A) -> atom_to_binary(A, utf8);
text(L) when is_list(L) -> try unicode:characters_to_binary(L) catch _:_ -> <<>> end;
text(_) -> <<>>.
