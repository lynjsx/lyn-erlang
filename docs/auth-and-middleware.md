# Sign-in, permissions and middleware

## Passwords and sessions

```erlang
-module(account).

-rpc.
-rate_limit({5, 300}).
sign_in(Email, Password) ->
    User = lyn_db:query_one(<<"SELECT * FROM users WHERE email = ?">>, [Email]),
    Hash = case User of #{<<"password_hash">> := H} -> H; _ -> undefined end,
    %% Also for an unknown address: the answer takes as long, so it doesn't tell who has an account
    case lyn_auth:verify_password(Password, Hash) of
        true -> lyn_auth:login(User), #{<<"ok">> => true};
        false -> #{<<"ok">> => false, <<"message">> => <<"Wrong e-mail or password">>}
    end.

-rpc.
sign_out() -> lyn_auth:logout().

-page("/login").
login_page() ->
    Email = state(<<>>),
    Password = state(<<>>),
    Message = state(<<>>),
    <form onSubmit={fun(E) ->
        E.preventDefault(),
        R = sign_in(Email, Password),
        case maps:get(<<"ok">>, R) of
            true -> navigate(<<"/">>);
            false -> Message := maps:get(<<"message">>, R)
        end
    end}>
        <input type="email" value={Email} onInput={fun(E) -> Email := E.target.value end} />
        <input type="password" value={Password} onInput={fun(E) -> Password := E.target.value end} />
        <button type="submit">Sign in</button>
        <p>{Message}</p>
        <button type="button" onClick={fun() -> sign_out() end}>Sign out</button>
    </form>.
```

- `lyn_auth:hash_password/1` uses PBKDF2-HMAC-SHA256 with 600,000 rounds. `needs_rehash/1` is true for a hash made with fewer: hash the password again after a successful sign-in. `verify_password/2` still reads the old ones.
- A visitor gets a session (file and cookie) only when something is stored in it. The session id and the CSRF token change at sign-in and sign-out.
- The cookie is `HttpOnly`, `SameSite=Lax` and, in production and over HTTPS, `Secure`. Production without HTTPS needs `LYN_SESSION_SECURE=0`, or nobody stays signed in.

### A removed or demoted user loses access at once

Tell Lyn in `app/bootstrap.erl` how to read the user. It then does so on every request; without it, the session keeps the user as they were at sign-in.

```erlang
lyn_auth:set_user_loader(fun(#{<<"id">> := Id}) ->
    lyn_db:query_one(<<"SELECT id, name, role FROM users WHERE id = ? AND active = 1">>, [Id])
end).
```

## Access tokens for other clients

```erlang
-module(token_api).

-route({post, "/api/token"}).
-auth(true).
new_token() ->
    #{<<"token">> => lyn_auth:issue_token(lyn_auth:user(), #{ttl => 3600})}.
```

A client sends `Authorization: Bearer <token>`. Only tokens from `issue_token/1,2` count: one signed for another purpose (a file link, a live grant) or without an expiry is refused.

## Guards

```erlang
-module(reports_page).

-page("/reports").
-auth(true).
-permission(<<"reports.read">>).
-middleware([office_hours]).
reports() -> <h1>Reports</h1>.
```

| Guard | Meaning |
|-------|---------|
| `-auth(true).` | A signed-in user. A page sends others to `/login`, or to `#{redirect => <<"/enter">>}` |
| `-auth(#{role => <<"admin">>}).` | A signed-in user with this role |
| `-permission(<<"tasks.write">>).` | This permission. Two of them: both |
| `-rate_limit({60, 10}).` | 60 calls in 10 seconds |
| `-middleware([my_mw]).` | Goes through `my_mw:call/2` (or `{Mod, Fun}`) |

Guards work on pages, layouts, `-route` and `-rpc` functions. One that Lyn can't read, that stands there twice, or that names a middleware that doesn't exist is a compile error: the app doesn't start without it.

```erlang
-module(office_hours).

call(Req, Next) ->
    {_, {Hour, _, _}} = calendar:local_time(),
    case Hour >= 8 andalso Hour < 18 of
        true -> Next(Req);
        false -> lyn_response:text(<<"Closed">>, 403)
    end.
```

## Roles and policies

```erlang
lyn_permissions:define_role(<<"editor">>, [<<"posts.*">>]),
lyn_permissions:define_policy(<<"posts.delete">>, fun(User, Post) ->
    maps:get(<<"id">>, User) =:= maps:get(<<"author_id">>, Post)
end).
```

Ask with `can(<<"posts.write">>)` in a component, `lyn_permissions:require(<<"posts.write">>)` in a function (403 without it), and `lyn_permissions:allowed(User, <<"posts.delete">>, Post)` for a policy. Hiding a button is no protection: guard the function it calls.

## OAuth 2.0 with PKCE

`lyn.json`:

```json
{"oauth": {"github": {"client_id": "...", "client_secret": "...", "redirect_uri": "https://example.com/_lyn/oauth/github/callback"}}}
```

Link to `/_lyn/oauth/github/redirect`. Google, GitHub, Discord and Microsoft are known; others give `auth_url`, `token_url` and `userinfo_url`. Decide in `app/bootstrap.erl` which user of yours it is:

```erlang
lyn_oauth:set_callback_handler(fun(_Provider, #{user := Profile}) ->
    Key = maps:get(<<"id">>, Profile),  %% "github:583231"
    case lyn_db:query_one(<<"SELECT * FROM users WHERE oauth_id = ?">>, [Key]) of
        undefined -> lyn_response:redirect(<<"/join">>);
        User -> lyn_auth:login(User), lyn_response:redirect(<<"/">>)
    end
end).
```

The profile is what the provider says: `id`, `provider`, `name`, `avatar`, and `email` only if the provider checked it (never for Microsoft). Roles are never taken from it. Without a handler, the visitor is signed in as that bare profile.
