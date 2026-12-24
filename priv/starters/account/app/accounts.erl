-module(accounts).

%% The accounts of this app: the table users and lyn_auth. Of a password only its hash is kept.
-export([register/3, sign_in/2, find/1, rename/2, change_password/3]).

-define(MIN_PASSWORD, 8).

%% Makes an account with the role member: {ok, User} or {error, Message}
register(Name0, Email0, Password) when is_binary(Name0), is_binary(Email0), is_binary(Password) ->
    Name = string:trim(Name0),
    Email = email(Email0),
    case name_problem(Name) ++ email_problem(Email) ++ password_problem(Password) of
        [Problem | _] -> {error, Problem};
        [] ->
            %% The slow part comes first: an address that has an account is answered as late as a new one
            Hash = lyn_auth:hash_password(Password),
            Sql = <<"INSERT INTO users (name, email, password_hash) VALUES (?, ?, ?) ON CONFLICT (email) DO NOTHING">>,
            case lyn_db:execute(Sql, [Name, Email, Hash]) of
                #{changes := 1, last_insert_rowid := Id} -> {ok, find(Id)};
                _ -> {error, <<"This address can't be used. If it is yours, you may have an account already: sign in.">>}
            end
    end;
register(_, _, _) ->
    {error, <<"Give a name, an email address and a password">>}.

%% {ok, User} or {error, Message}; the message and the time it takes don't tell whether the address has an account
sign_in(Email, Password) when is_binary(Email), is_binary(Password) ->
    User = lyn_db:query_one(<<"SELECT id, password_hash FROM users WHERE email = ?">>, [email(Email)]),
    Hash = case User of #{<<"password_hash">> := H} -> H; _ -> undefined end,
    case lyn_auth:verify_password(Password, Hash) of
        true -> {ok, find(maps:get(<<"id">>, User))};
        false -> {error, <<"Wrong email or password">>}
    end;
sign_in(_, _) ->
    {error, <<"Wrong email or password">>}.

%% The account as it is now, without the password's hash
find(Id) ->
    lyn_db:query_one(<<"SELECT id, name, email, role FROM users WHERE id = ?">>, [Id]).

rename(Id, Name0) when is_binary(Name0) ->
    Name = string:trim(Name0),
    case name_problem(Name) of
        [Problem] -> {error, Problem};
        [] -> _ = lyn_db:execute(<<"UPDATE users SET name = ? WHERE id = ?">>, [Name, Id]), ok
    end;
rename(_, _) ->
    {error, <<"Give a name">>}.

change_password(Id, Old, New) when is_binary(Old), is_binary(New) ->
    #{<<"password_hash">> := Hash} = lyn_db:query_one(<<"SELECT password_hash FROM users WHERE id = ?">>, [Id]),
    case {lyn_auth:verify_password(Old, Hash), password_problem(New)} of
        {false, _} -> {error, <<"The current password is wrong">>};
        {true, [Problem]} -> {error, Problem};
        {true, []} ->
            _ = lyn_db:execute(<<"UPDATE users SET password_hash = ? WHERE id = ?">>, [lyn_auth:hash_password(New), Id]),
            ok
    end;
change_password(_, _, _) ->
    {error, <<"Give the current and the new password">>}.

email(Email) -> string:lowercase(string:trim(Email)).

name_problem(Name) ->
    [<<"Give a name of at most 100 characters">> || Name =:= <<>> orelse string:length(Name) > 100].

email_problem(Email) ->
    [<<"This isn't an email address">> || byte_size(Email) > 254 orelse re:run(Email, <<"^[^@\\s]+@[^@\\s]+\\.[^@\\s]+\\z">>, [{capture, none}]) =:= nomatch].

password_problem(Password) ->
    [<<"A password has at least 8 characters">> || string:length(Password) < ?MIN_PASSWORD]
        ++ [<<"This password is too long">> || byte_size(Password) > 1000].
