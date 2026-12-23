-module(lyn_auth).

%% Complete Authentication, Persistent Signed Sessions, Password Hashing,
%% CSRF Protection, Signed Tokens (JWT-compatible HMAC-SHA256 with iss/aud/typ/exp/nbf/leeway),
%% and User Impersonation.

-include("lyn.hrl").

-export([
    hash_password/1,
    verify_password/2,
    needs_rehash/1,
    hydrate_request/2,
    persist_request_session/4,
    login/1, login/2,
    logout/0,
    user/0,
    check/0,
    impersonate/1,
    stop_impersonating/0,
    is_impersonating/0,
    session_get/1, session_get/2,
    session_put/2,
    session_delete/1,
    csrf_token/0,
    verify_csrf/2,
    issue_token/1, issue_token/2,
    sweep_sessions/1,
    current_config/0,
    find_user/1,
    console_login/2,
    sign_token/2, sign_token/3,
    verify_token/2, verify_token/3,
    set_user_loader/1,
    set_accounts_resolver/1,
    accounts/1, accounts_with_role/2, with_id/1,
    find_account/2,
    impersonator_id/0,
    constant_time_eq/2
]).

-define(PBKDF2_ITERS, 600000).
-define(PBKDF2_MAX_ITERS, 5000000).
-define(PBKDF2_LEN, 32).
-define(SWEEP_EVERY, 600).

%% Password hashing: PBKDF2-HMAC-SHA256 with 16-byte random salt
hash_password(Plain0) ->
    Plain = to_bin(Plain0),
    Salt = crypto:strong_rand_bytes(16),
    Dk = crypto:pbkdf2_hmac(sha256, Plain, Salt, ?PBKDF2_ITERS, ?PBKDF2_LEN),
    <<"pbkdf2_sha256$", (integer_to_binary(?PBKDF2_ITERS))/binary, "$",
      (b64u_encode(Salt))/binary, "$", (b64u_encode(Dk))/binary>>.

%% For an unknown user, pass `undefined` as the hash: the check takes as long as a real one, so the answer
%% time doesn't tell which addresses have an account.
verify_password(Plain0, Stored0) ->
    Plain = to_bin(Plain0),
    case parse_hash(to_bin(Stored0)) of
        {ok, Iters, Salt, Expected} ->
            constant_time_eq(crypto:pbkdf2_hmac(sha256, Plain, Salt, Iters, byte_size(Expected)), Expected);
        error ->
            _ = crypto:pbkdf2_hmac(sha256, Plain, <<"lyn-no-such-user">>, ?PBKDF2_ITERS, ?PBKDF2_LEN),
            false
    end.

%% True for a hash made with fewer rounds than today's: hash the password again after a successful sign-in.
needs_rehash(Stored) ->
    case parse_hash(to_bin(Stored)) of
        {ok, Iters, _, _} -> Iters < ?PBKDF2_ITERS;
        error -> true
    end.

parse_hash(Stored) ->
    case binary:split(Stored, <<"$">>, [global]) of
        [<<"pbkdf2_sha256">>, IterBin, SaltB64, HashB64] ->
            try {binary_to_integer(IterBin), b64u_decode(SaltB64), b64u_decode(HashB64)} of
                {I, Salt, Hash} when I >= 1000, I =< ?PBKDF2_MAX_ITERS, byte_size(Salt) >= 8,
                                     byte_size(Hash) >= 16, byte_size(Hash) =< 64 -> {ok, I, Salt, Hash};
                _ -> error
            catch
                _:_ -> error
            end;
        _ ->
            error
    end.

constant_time_eq(A, B) when is_binary(A), is_binary(B), byte_size(A) =:= byte_size(B) ->
    crypto:hash_equals(A, B);
constant_time_eq(_, _) ->
    false.

%% Persistent file-backed signed sessions (survive server restarts).
%% A visit without a session gets none: no file and no cookie until something is stored in it.
hydrate_request(#lyn_req{cookies = Cookies} = Req, #lyn_config{session_cookie = CookieName, session_ttl = Ttl} = Cfg) ->
    RawCookie = maps:get(CookieName, Cookies, undefined),
    {Sid, Session, Renew} = case parse_signed_sid(RawCookie, Cfg) of
        {ok, ValidSid} ->
            case load_session_file(ValidSid, Cfg) of
                %% Sessions in use are extended once half their time is gone
                {ok, Data, Exp} -> {ValidSid, Data, Exp - erlang:system_time(second) < Ttl div 2};
                miss -> {undefined, #{}, false}
            end;
        error ->
            {undefined, #{}, false}
    end,
    Csrf = maps:get(<<"_csrf">>, Session, <<>>),
    lyn_state:put_req(config, Cfg),
    lyn_state:put_req(session_id, Sid),
    lyn_state:put_req(session_data, Session),
    lyn_state:put_req(session_dirty, Renew),
    lyn_state:put_req(csrf_token, Csrf),
    User = resolve_user(Session, Req, Cfg),
    lyn_state:put_req(current_user, User),
    Req1 = Req#lyn_req{
        session = Session,
        session_id = Sid,
        csrf_token = Csrf,
        user = User
    },
    {Req1, Sid}.

persist_request_session(Req, Res, OrigSid, #lyn_config{session_ttl = Ttl} = Cfg) ->
    Data = lyn_state:get_req(session_data, #{}),
    case lyn_state:get_req(session_dirty, false) of
        false ->
            Res;
        true when map_size(Data) =:= 0 ->
            case OrigSid of
                undefined -> Res;
                _ ->
                    delete_session_file(OrigSid, Cfg),
                    session_cookie(Req, Res, <<>>, 0, Cfg)
            end;
        true ->
            Sid = case lyn_state:get_req(session_id, undefined) of
                undefined -> generate_sid();
                S -> S
            end,
            case Sid =:= OrigSid andalso not filelib:is_regular(session_file_path(OrigSid, Cfg)) of
                true ->
                    %% Signed out by another request while this one ran: don't bring the session back
                    Res;
                false ->
                    save_session_file(Sid, Data, Ttl, Cfg),
                    _ = OrigSid =/= undefined andalso Sid =/= OrigSid andalso delete_session_file(OrigSid, Cfg),
                    maybe_sweep(Cfg),
                    session_cookie(Req, Res, sign_sid(Sid, Cfg), Ttl, Cfg)
            end
    end.

session_cookie(#lyn_req{scheme = Scheme}, Res, Val, MaxAge, #lyn_config{session_cookie = Name, extra = Extra} = Cfg) ->
    Secure = case lyn_config:env(<<"LYN_SESSION_SECURE">>, maps:get(<<"sessionSecure">>, Extra, undefined)) of
        Off when Off =:= false; Off =:= <<"0">>; Off =:= <<"false">> -> Scheme =:= <<"https">>;
        _ -> lyn_config:is_prod(Cfg) orelse Scheme =:= <<"https">>
    end,
    lyn_response:with_cookie(Res, Name, Val, #{
        http_only => true,
        same_site => <<"Lax">>,
        secure => Secure,
        max_age => MaxAge,
        path => <<"/">>
    }).

login(User) ->
    login(User, #{}).

%% The session keeps the user as given here; with `set_user_loader/1`, every request loads that user again, so
%% a removed or demoted user loses access at once.
login(User0, _Opts) ->
    User = public_user(User0),
    Data0 = maps:without([<<"_impersonator">>], lyn_state:get_req(session_data, #{})),
    rotate_session(Data0#{<<"_user">> => User}),
    lyn_state:put_req(current_user, User),
    ok.

logout() ->
    lyn_state:put_req(session_id, undefined),
    lyn_state:put_req(session_data, #{}),
    lyn_state:put_req(session_dirty, true),
    lyn_state:put_req(current_user, undefined),
    lyn_state:put_req(csrf_token, <<>>),
    ok.

%% A new session id and CSRF token whenever the signed-in user changes (H-03)
rotate_session(Data) ->
    Csrf = new_csrf(),
    lyn_state:put_req(session_id, generate_sid()),
    lyn_state:put_req(session_data, Data#{<<"_csrf">> => Csrf}),
    lyn_state:put_req(session_dirty, true),
    lyn_state:put_req(csrf_token, Csrf),
    ok.

public_user(User) when is_map(User) ->
    maps:without([<<"password">>, <<"password_hash">>, password, password_hash], User);
public_user(User) -> User.

user() ->
    lyn_state:get_req(current_user, undefined).

check() ->
    user() =/= undefined.

impersonate(TargetUser0) ->
    TargetUser = public_user(TargetUser0),
    Data0 = lyn_state:get_req(session_data, #{}),
    Data1 = case maps:is_key(<<"_impersonator">>, Data0) of
        true -> Data0;
        false -> Data0#{<<"_impersonator">> => maps:get(<<"_user">>, Data0, null)}
    end,
    rotate_session(Data1#{<<"_user">> => TargetUser}),
    lyn_state:put_req(current_user, TargetUser),
    ok.

stop_impersonating() ->
    Data0 = lyn_state:get_req(session_data, #{}),
    case maps:find(<<"_impersonator">>, Data0) of
        {ok, Orig} ->
            Data1 = maps:without([<<"_impersonator">>, <<"_user">>], Data0),
            case is_map(Orig) andalso load_user(Orig) of
                User when is_map(User) ->
                    rotate_session(Data1#{<<"_user">> => Orig}),
                    lyn_state:put_req(current_user, User);
                _ ->
                    rotate_session(Data1),
                    lyn_state:put_req(current_user, undefined)
            end,
            ok;
        error ->
            ok
    end.

is_impersonating() ->
    Data = lyn_state:get_req(session_data, #{}),
    maps:is_key(<<"_impersonator">>, Data).

session_get(Key) -> session_get(Key, undefined).
session_get(Key, Default) ->
    Data = lyn_state:get_req(session_data, #{}),
    maps:get(to_bin(Key), Data, Default).

session_put(Key, Val) ->
    Data = lyn_state:get_req(session_data, #{}),
    lyn_state:put_req(session_data, Data#{to_bin(Key) => Val}),
    lyn_state:put_req(session_dirty, true),
    ok.

session_delete(Key) ->
    Data = lyn_state:get_req(session_data, #{}),
    lyn_state:put_req(session_data, maps:remove(to_bin(Key), Data)),
    lyn_state:put_req(session_dirty, true),
    ok.

%% The token for this visitor's forms. Asking for it starts a session if there is none.
csrf_token() ->
    case lyn_state:get_req(csrf_token, <<>>) of
        Tok when is_binary(Tok), byte_size(Tok) >= 16 -> Tok;
        _ ->
            Tok = new_csrf(),
            session_put(<<"_csrf">>, Tok),
            lyn_state:put_req(csrf_token, Tok),
            Tok
    end.

new_csrf() -> hex(crypto:strong_rand_bytes(24)).

verify_csrf(#lyn_req{csrf_token = Expected}, Provided) when is_binary(Expected), byte_size(Expected) >= 16 ->
    constant_time_eq(Expected, to_bin(Provided));
verify_csrf(_, _) ->
    false.

%% `Fun(Who)` gets a map with the user's `<<"id">>` (from the session, or the `sub` of an access token) and
%% answers the user as it is now, or `undefined` if there is no such user any more. It runs on every request.
set_user_loader(undefined) ->
    lyn_state:delete_global(auth, user_loader),
    ok;
set_user_loader(Fun) when is_function(Fun, 1) ->
    lyn_state:put_global(auth, user_loader, Fun),
    ok.

%% The accounts that Studio offers to sign in as, and the Admin Console's quick sign-in on this computer:
%% `fun(Limit) -> [#{<<"id">> => ..., <<"name">> => ..., <<"email">> => ..., <<"role">> => ...}] end`.
%% Without one, the rows of a `users` table (never a password column).
set_accounts_resolver(undefined) ->
    lyn_state:delete_global(auth, accounts_resolver),
    ok;
set_accounts_resolver(Fun) when is_function(Fun, 1) ->
    lyn_state:put_global(auth, accounts_resolver, Fun),
    ok.

accounts(Limit) ->
    Rows = case lyn_state:get_global(auth, accounts_resolver) of
        Fun when is_function(Fun, 1) -> Fun(Limit);
        _ ->
            case has_users() of
                true ->
                    {Column, Quoted} = id_column(),
                    [with_id(R, Column) || Column =/= none, R <- lyn_db:query(<<"SELECT * FROM users ORDER BY ", Quoted/binary, " LIMIT ?">>, [Limit])];
                false -> []
            end
    end,
    %% (nobody can be told from another without an id)
    [without_secrets(A) || R <- lists:sublist(Rows, Limit), is_map(R), A <- [with_id(R)], maps:get(<<"id">>, A, null) =/= null].

%% Those with one of these roles (lower case; an account may have it in any case), however many others there are
accounts_with_role(Roles, Limit) ->
    Resolver = lyn_state:get_global(auth, accounts_resolver),
    Rows = case is_function(Resolver, 1) of
        true -> accounts(1000000);
        false ->
            HasRole = has_users() andalso lists:any(fun(#{<<"name">> := N}) -> N =:= <<"role">> end, lyn_db:columns(<<"users">>)),
            {Column, _} = case HasRole of true -> id_column(); false -> {none, none} end,
            Marks = lists:join(<<", ">>, [<<"?">> || _ <- Roles]),
            [without_secrets(A) || Column =/= none,
                R <- lyn_db:query(iolist_to_binary([<<"SELECT * FROM users WHERE LOWER(TRIM(role)) IN (">>, Marks, <<") LIMIT ?">>]), Roles ++ [Limit]),
                A <- [with_id(R, Column)], maps:get(<<"id">>, A, null) =/= null]
    end,
    Has = fun(A) -> case maps:get(<<"role">>, A, maps:get(role, A, null)) of R when is_binary(R) -> lists:member(lyn_bytes:lowercase(lyn_bytes:trim(R)), Roles); _ -> false end end,
    lists:sublist([A || A <- Rows, Has(A)], Limit).

%% (asking a database that isn't there would make one. One that can't be read is an error, not "nobody".)
has_users() -> lyn_db:is_connected() andalso lists:any(fun(T) -> string:lowercase(T) =:= <<"users">> end, lyn_db:tables()).

%% The column that says who a row of the users table is: `id`, or its primary key by another name; and as SQL has it
id_column() ->
    Columns = lyn_db:columns(<<"users">>),
    Name = case [N || #{<<"name">> := N} <- Columns, string:lowercase(N) =:= <<"id">>] of
        [Id | _] -> Id;
        [] -> case [N || #{<<"name">> := N, <<"pk">> := P} <- Columns, P > 0] of [Key] -> Key; _ -> none end
    end,
    %% (a name in quotes that is no column would be a text)
    {Name, case Name of none -> <<"NULL">>; _ -> <<"\"", (binary:replace(Name, <<"\"">>, <<"\"\"">>, [global]))/binary, "\"">> end}.

with_id(Row, none) -> Row;
with_id(Row, Column) -> maps:merge(#{<<"id">> => maps:get(Column, Row, null)}, Row).

%% A user as Studio and the Admin Console know them, by `id`: an app may have it as an atom, or as a token's `sub`
-spec with_id(map()) -> map().
with_id(#{<<"id">> := _} = User) -> User;
with_id(#{id := Id} = User) -> (maps:remove(id, User))#{<<"id">> => Id};
with_id(#{<<"sub">> := Id} = User) -> User#{<<"id">> => Id};
with_id(User) -> User.

without_secrets(Row) -> maps:filter(fun(K, _) -> not secret_key(K) end, Row).

%% The account with this id (or, when it is `null`, this email address), wherever accounts/1 gets them, or the one the
%% user loader knows. `undefined` when there is none: nobody is made up from what was asked for.
find_account(Id, Email) ->
    Known = case lyn_state:get_global(auth, accounts_resolver) of
        Fun when is_function(Fun, 1) -> [A || A <- accounts(1000000), is_account(A, Id, Email)];
        _ -> [without_secrets(R) || R <- account_rows(Id, Email)]
    end,
    case Known of
        [Account | _] -> Account;
        [] when Id =:= null -> undefined;
        [] -> find_user(Id)
    end.

is_account(Account, null, Email) ->
    case maps:get(<<"email">>, Account, null) of
        E when is_binary(E) -> string:lowercase(E) =:= string:lowercase(Email);
        _ -> false
    end;
is_account(Account, Id, _) -> lyn_dev_json:same_id(maps:get(<<"id">>, Account, null), Id).

%% (as text on both sides: SQLite would take '7x' for the number 7)
account_rows(Id, Email) ->
    case has_users() of
        false -> [];
        true ->
            {Column, Quoted} = id_column(),
            Emails = [N || #{<<"name">> := N} <- lyn_db:columns(<<"users">>), string:lowercase(N) =:= <<"email">>],
            Found = case Id of
                null when Emails =:= [] -> [];
                null -> lyn_db:query(<<"SELECT * FROM users WHERE LOWER(email) = LOWER(?) LIMIT 1">>, [Email]);
                _ ->
                    Value = case Id of N when is_integer(N) -> integer_to_binary(N); _ -> Id end,
                    lyn_db:query(<<"SELECT * FROM users WHERE CAST(", Quoted/binary, " AS TEXT) = ? LIMIT 1">>, [Value])
            end,
            [with_id(R, Column) || R <- Found]
    end.

secret_key(K) ->
    re:run(to_bin(K), <<"pass(word|wd)?|secret|token|api_?key|_hash$|^hash$|salt|two_factor|otp">>, [caseless]) =/= nomatch.

%% While impersonating: the id of who started it
impersonator_id() ->
    case maps:get(<<"_impersonator">>, lyn_state:get_req(session_data, #{}), undefined) of
        #{<<"id">> := Id} -> Id;
        _ -> null
    end.

%% The user with this id as the app knows them now; needs set_user_loader/1
find_user(Id) ->
    case lyn_state:get_global(auth, user_loader) of
        undefined -> undefined;
        _ -> load_user(#{<<"id">> => Id})
    end.

%% For the admin console: marks the session, with a new id, without signing anybody in to the app
console_login(Flag, Value) ->
    Data = lyn_state:get_req(session_data, #{}),
    rotate_session(Data#{Flag => Value}).

load_user(Who) ->
    case lyn_state:get_global(auth, user_loader) of
        Fun when is_function(Fun, 1) ->
            try Fun(Who) of
                User when is_map(User) -> public_user(User);
                _ -> undefined
            catch
                Class:Reason ->
                    logger:error("lyn_auth: the user loader failed, so the request has no user: ~ts", [lyn_mask:reason(Class, Reason)]),
                    undefined
            end;
        _ -> Who
    end.

%% An access token for `Authorization: Bearer ...`, signed with the key for that use only.
issue_token(User) -> issue_token(User, #{}).
issue_token(User, Opts) when is_map(User) ->
    Id = maps:get(<<"id">>, User, maps:get(id, User, maps:get(<<"sub">>, User, undefined))),
    Claims = maps:merge(maps:get(claims, Opts, #{}), #{<<"sub">> => Id, <<"typ">> => <<"access">>}),
    sign_token(maps:remove(<<"exp">>, Claims), lyn_config:key_for(current_config(), <<"access-token">>), maps:without([claims, typ], Opts)).

current_config() ->
    case lyn_state:get_req(config) of
        #lyn_config{} = C -> C;
        _ ->
            case lyn_project:current() of
                #{config := C} -> C;
                _ -> error({lyn_config_error, <<"No Lyn project is loaded">>})
            end
    end.

%% Signed JWT-compatible HS256 Tokens with iss/aud/typ/exp/nbf & clock leeway
sign_token(Claims, Secret) ->
    sign_token(Claims, Secret, #{}).

sign_token(Claims0, Secret0, Opts) when is_map(Claims0) ->
    Secret = to_bin(Secret0),
    Now = erlang:system_time(second),
    Ttl = maps:get(ttl, Opts, 3600),
    Typ = to_bin(maps:get(typ, Opts, <<"access">>)),
    Header = b64u_encode(lyn_json:encode(#{<<"alg">> => <<"HS256">>, <<"typ">> => <<"JWT">>})),
    Claims1 = Claims0#{
        <<"iat">> => maps:get(<<"iat">>, Claims0, Now),
        <<"exp">> => maps:get(<<"exp">>, Claims0, Now + Ttl),
        <<"typ">> => maps:get(<<"typ">>, Claims0, Typ)
    },
    Claims2 = case maps:get(iss, Opts, undefined) of
        undefined -> Claims1;
        Iss -> Claims1#{<<"iss">> => to_bin(Iss)}
    end,
    Claims3 = case maps:get(aud, Opts, undefined) of
        undefined -> Claims2;
        Aud -> Claims2#{<<"aud">> => to_bin(Aud)}
    end,
    Payload = b64u_encode(lyn_json:encode(Claims3)),
    SigningInput = <<Header/binary, ".", Payload/binary>>,
    Sig = b64u_encode(crypto:mac(hmac, sha256, Secret, SigningInput)),
    <<SigningInput/binary, ".", Sig/binary>>.

verify_token(Token, Secret) ->
    verify_token(Token, Secret, #{}).

verify_token(Token, Secret, Opts) ->
    try check_token(Token, Secret, Opts)
    catch _:_ -> {error, malformed_token}
    end.

check_token(Token0, Secret0, Opts) ->
    Token = to_bin(Token0),
    Secret = to_bin(Secret0),
    Leeway = maps:get(leeway, Opts, 30),
    case binary:split(Token, <<".">>, [global]) of
        [HdrB64, PayB64, SigB64] ->
            SigningInput = <<HdrB64/binary, ".", PayB64/binary>>,
            ExpectedSig = b64u_encode(crypto:mac(hmac, sha256, Secret, SigningInput)),
            case constant_time_eq(ExpectedSig, SigB64) of
                false ->
                    {error, invalid_signature};
                true ->
                    case lyn_json:decode_safe(b64u_decode(HdrB64)) of
                        {ok, #{<<"alg">> := <<"HS256">>}} ->
                            case lyn_json:decode_safe(b64u_decode(PayB64)) of
                                {ok, Claims} when is_map(Claims) ->
                                    verify_claims(Claims, Opts, Leeway);
                                _ ->
                                    {error, invalid_payload}
                            end;
                        _ ->
                            {error, invalid_algorithm}
                    end
            end;
        _ ->
            {error, malformed_token}
    end.

verify_claims(Claims, Opts, Leeway) ->
    Now = erlang:system_time(second),
    ExpOk = case maps:find(<<"exp">>, Claims) of
        {ok, Exp} when is_integer(Exp) -> Now =< Exp + Leeway;
        error -> missing;
        _ -> false
    end,
    NbfOk = case maps:find(<<"nbf">>, Claims) of
        {ok, Nbf} when is_integer(Nbf) -> Now + Leeway >= Nbf;
        error -> true;
        _ -> false
    end,
    IssOk = case maps:get(iss, Opts, undefined) of
        undefined -> true;
        WantIss -> maps:get(<<"iss">>, Claims, undefined) =:= to_bin(WantIss)
    end,
    AudOk = case maps:get(aud, Opts, undefined) of
        undefined -> true;
        WantAud -> maps:get(<<"aud">>, Claims, undefined) =:= to_bin(WantAud)
    end,
    TypOk = case maps:get(typ, Opts, undefined) of
        undefined -> true;
        WantTyp -> maps:get(<<"typ">>, Claims, undefined) =:= to_bin(WantTyp)
    end,
    if
        ExpOk =:= missing -> {error, missing_expiry};
        not ExpOk -> {error, expired};
        not NbfOk -> {error, not_yet_valid};
        not IssOk -> {error, invalid_issuer};
        not AudOk -> {error, invalid_audience};
        not TypOk -> {error, invalid_type};
        true -> {ok, Claims}
    end.

resolve_user(Session, Req, Cfg) ->
    case maps:get(<<"_user">>, Session, undefined) of
        User when is_map(User) -> load_user(User);
        _ ->
            case lyn_request:header(Req, <<"authorization">>, <<>>) of
                <<"Bearer ", Tok/binary>> ->
                    Key = lyn_config:key_for(Cfg, <<"access-token">>),
                    case verify_token(lyn_bytes:trim(Tok), Key, #{typ => <<"access">>}) of
                        {ok, #{<<"sub">> := Sub} = Claims} when Sub =/= null -> load_user(Claims#{<<"id">> => Sub});
                        _ -> undefined
                    end;
                _ -> undefined
            end
    end.

%% Session file storage helpers
generate_sid() ->
    hex(crypto:strong_rand_bytes(24)).

sign_sid(Sid, Cfg) ->
    <<Sid/binary, ".", (sid_mac(Sid, Cfg))/binary>>.

sid_mac(Sid, Cfg) ->
    hex(crypto:mac(hmac, sha256, lyn_config:key_for(Cfg, <<"session">>), Sid)).

parse_signed_sid(<<Sid:48/binary, ".", Sig/binary>>, Cfg) ->
    case is_hex(Sid) andalso constant_time_eq(sid_mac(Sid, Cfg), Sig) of
        true -> {ok, Sid};
        false -> error
    end;
parse_signed_sid(_, _) -> error.

is_hex(Bin) ->
    lists:all(fun(C) -> (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) end, binary_to_list(Bin)).

session_dir(Cfg) ->
    unicode:characters_to_list(lyn_config:resolve_path(Cfg, Cfg#lyn_config.session_dir)).

session_file_path(Sid, Cfg) ->
    filename:join(session_dir(Cfg), binary_to_list(Sid) ++ ".json").

load_session_file(Sid, Cfg) ->
    Path = session_file_path(Sid, Cfg),
    case file:read_file(Path) of
        {ok, Bin} ->
            case lyn_json:decode_safe(Bin) of
                {ok, #{<<"exp">> := Exp, <<"data">> := Data}} when is_map(Data), is_integer(Exp) ->
                    case erlang:system_time(second) =< Exp of
                        true -> {ok, Data, Exp};
                        false ->
                            _ = file:delete(Path),
                            miss
                    end;
                _ -> miss
            end;
        _ -> miss
    end.

save_session_file(Sid, Data, Ttl, Cfg) ->
    Path = session_file_path(Sid, Cfg),
    Dir = filename:dirname(Path),
    _ = filelib:is_dir(Dir) orelse (filelib:ensure_path(Dir) =:= ok andalso file:change_mode(Dir, 8#700)),
    Payload = lyn_json:encode(#{
        <<"exp">> => erlang:system_time(second) + Ttl,
        <<"data">> => Data
    }),
    Tmp = Path ++ ".tmp." ++ integer_to_list(erlang:unique_integer([positive])),
    _ = file:write_file(Tmp, <<>>),
    _ = file:change_mode(Tmp, 8#600),
    ok = file:write_file(Tmp, Payload),
    ok = file:rename(Tmp, Path).

delete_session_file(Sid, Cfg) ->
    _ = file:delete(session_file_path(Sid, Cfg)),
    ok.

%% Expired sessions are deleted at most once per 10 minutes, beside the request that notices
maybe_sweep(Cfg) ->
    Now = erlang:system_time(second),
    case Now - lyn_state:get_global(auth, last_sweep, 0) > ?SWEEP_EVERY of
        false -> ok;
        true ->
            lyn_state:put_global(auth, last_sweep, Now),
            _ = spawn(fun() -> sweep_sessions(Cfg) end),
            ok
    end.

%% Deletes the files of expired sessions; answers how many.
sweep_sessions(#lyn_config{session_ttl = Ttl} = Cfg) ->
    Oldest = erlang:system_time(second) - Ttl,
    Files = case file:list_dir(session_dir(Cfg)) of {ok, L} -> L; _ -> [] end,
    length([F || F <- Files, filename:extension(F) =:= ".json" orelse string:find(F, ".json.tmp.") =/= nomatch,
                 Path <- [filename:join(session_dir(Cfg), F)], file_age(Path) < Oldest, file:delete(Path) =:= ok]).

file_age(Path) ->
    case file:read_file_info(Path, [raw, {time, posix}]) of
        {ok, Info} -> element(6, Info);
        _ -> infinity
    end.

b64u_encode(Bin) ->
    B = base64:encode(Bin),
    B1 = binary:replace(B, <<"+">>, <<"-">>, [global]),
    B2 = binary:replace(B1, <<"/">>, <<"_">>, [global]),
    binary:replace(B2, <<"=">>, <<>>, [global]).

b64u_decode(Bin) ->
    B1 = binary:replace(Bin, <<"-">>, <<"+">>, [global]),
    B2 = binary:replace(B1, <<"_">>, <<"/">>, [global]),
    Pad = case byte_size(B2) rem 4 of
        0 -> <<>>;
        2 -> <<"==">>;
        3 -> <<"=">>;
        _ -> <<>>
    end,
    base64:decode(<<B2/binary, Pad/binary>>).

hex(Bin) ->
    <<<<(hc(X bsr 4)), (hc(X band 15))>> || <<X>> <= Bin>>.
hc(N) when N < 10 -> $0 + N;
hc(N) -> $a + (N - 10).

to_bin(undefined) -> <<>>;
to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
