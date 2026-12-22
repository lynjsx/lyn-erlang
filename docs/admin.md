# Admin Console (`/_lyn/admin`)

The console lists the app's admin endpoints and functions, each with a form (or a table, stats, a chart, a log,
CSV import) built from its arguments, grouped into tabs. It has an Access Control tab for roles, groups and
permissions, and a Docs tab. It is the same page, with the same API, in every Lyn port; the page itself is
`priv/ui/admin.html` (a copy of lyn-php's, never edited here).

```erlang
-module(team_admin).

%% Removes sessions that have expired
-admin(#{title => <<"Remove old sessions">>, group => <<"Maintenance">>, type => action,
         confirm => <<"Remove them now?">>, danger => true}).
purge_sessions() ->
    lyn_auth:sweep_sessions(lyn_auth:current_config()).

-admin(#{title => <<"Find a user">>, group => <<"Users">>, type => table, columns => [<<"id">>, <<"email">>]}).
find_user(Email) when is_binary(Email) ->
    lyn_db:query(<<"SELECT id, email FROM users WHERE email LIKE ?">>, [<<"%", Email/binary, "%">>]).
```

A plain `-admin` function (no `-rpc`, no `-route`) runs from the console only: `/_lyn/rpc` answers 404 for it.
The `%%` comment above it is its description. Its arguments become the form's fields, named in snake case
(`Email` is `email`); a guard (`is_binary`, `is_integer`, `is_boolean`, ...) gives the field its type.

## What the console lists

- Functions and endpoints with `-admin.`, `-admin("Title").` or `-admin(#{...}).` Keys: `title`, `group`,
  `description`, `type` (`table stats chart log detail form import action custom`), `icon`, `order`,
  `group_order`, `ability`, `fields`, `columns`, `confirm`, `danger`, `auto_load`, `submit_label`, `hidden`.
- By convention, without `-admin`: endpoints under `/api/admin/` (or `/admin/`), functions named `admin_*`, the
  functions of a module named `admin`, `admin_*` or `*_admin`, and those with `-auth(#{role => <<"admin">>})`.
  `lyn_admin:configure(#{auto_discover => false})` turns that off; `include_all => true` lists every endpoint and
  server function.
- Funs registered in `app/bootstrap.erl`. `fields` is an ordered list: it names the fun's arguments.

```erlang
-module(bootstrap).
-export([init/1]).

init(_Cfg) ->
    lyn_admin:group(<<"Operations">>, #{icon => <<"terminal">>, order => 5, description => <<"Upkeep">>}),
    lyn_admin:register(<<"flush_cache">>,
        fun(Key, DryRun) ->
            #{<<"key">> => Key, <<"flushed">> => DryRun =/= true andalso lyn_cache:forget(Key) =:= ok}
        end,
        #{group => <<"Operations">>, type => action, title => <<"Flush a cache key">>,
          fields => [{key, #{required => true}}, {dry_run, #{type => checkbox}}]}),
    ok.
```

An item's `ability` (or the function's `-permission`) hides it from those without that permission. The function's
own `-auth`, `-permission`, `-rate_limit` and `-middleware` apply when the console calls it, as they do anywhere.

## Who gets in

In development the console is on. **In production it is off** until `LYN_ADMIN=1` (or `"admin": true` in
`lyn.json`), and then it is never open to everyone.

| Set up | Who gets in |
|--------|-------------|
| Nothing (development) | This computer only: a loopback peer, no proxy in between, Host `localhost`, `*.localhost`, an IP or a name in `LYN_ADMIN_HOSTS` |
| Nothing (production) | Signed-in users with the permission `admin.access` |
| `lyn_admin:configure(#{ability => <<"...">>})` | Signed-in users (of the app, or of the console's sign-in) with that permission |
| `lyn_admin:configure(#{guard => fun(Req) -> ... end})` | Requests for which the fun returns exactly `true` |
| `LYN_ADMIN_PASSWORD` (12 characters or more) or `LYN_ADMIN_PASSWORD_HASH` (from `lyn_auth:hash_password/1`) | Who signs in as `LYN_ADMIN_EMAIL` or `LYN_ADMIN_USER` (default `admin`) with it |
| `lyn_admin:configure(#{authenticate => fun(Email, Password, Req) -> ... end})` | Whom the fun accepts (it returns the user's map, `true`, or `false`) |
| A `users` table | Accounts whose `role` is `admin`, `super`, `superadmin`, `super_admin` or `owner` (any account with the ability, when one is set) |

Other options: `title`, `prefix`, `allowed_hosts`, `built_in_login` (`false` sends people to the app's `/login`),
`require_login`, `studio_url`.

Sign-in allows 10 tries a minute per address and 20 per 5 minutes per account from addresses that haven't signed in
to it lately (then `429` with `Retry-After`). There is no default password. A new password, or a changed role,
signs the session out. In development, on this computer, the sign-in page lists the administrators of the `users`
table to sign in as with one click.

Every call to the console's API needs the header `X-Lyn-Admin: 1`, and is refused when the browser says another
site sent it (`Sec-Fetch-Site`, `Origin`). Every answer is `no-store`, can't be framed, and isn't shared with other
origins.

## Access Control

Administrators (and holders of `admin.rbac`) manage permissions, roles and groups there; others with `admin.rbac`
may only grant what they hold. The tables (`lyn_roles`, `lyn_user_groups`, ...) are created in the app's database
on first use. The permissions listed are those the app uses (`-permission`, `lyn_permissions:allowed/2` and
`require/2` calls, `permission="..."` in markup), those it declares, and custom ones:

```erlang
lyn_permissions:define(<<"reports.view">>, #{label => <<"View reports">>, category => <<"Reports">>}).
```

A role given to a user, or to a group the user is in, counts in every permission check of the app
(`lyn_permissions:allowed/2`, `-permission`), next to the roles defined in code with
`lyn_permissions:define_role/2`. "Inspect" shows a user's roles, groups and permissions.

## Coming from an older lyn-erlang

The console used to browse the database's tables and sign in as another user. Those are in
[Studio](studio.md) now (Database and Auth tabs), which is for development; in production, write an `-admin`
function for what you need. The console's form posts with a CSRF token became API calls with `X-Lyn-Admin: 1`.
