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
  `group_order`, `ability`, `fields`, `columns`, `confirm`, `danger`, `auto_load`, `submit_label`, `hidden`. `form`, `action`,
  `import` and `custom` never load by themselves, whatever `auto_load` says.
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
| Nothing (development) | This computer only: a loopback peer, no tunnel or proxy that says it connects for someone elsewhere (below), Host `localhost`, `*.localhost`, an IP or a name in `LYN_ADMIN_HOSTS` |
| Nothing (production) | Signed-in users with the permission `admin.access` |
| `lyn_admin:configure(#{ability => <<"...">>})` | Signed-in users (of the app, or of the console's sign-in) with that permission |
| `lyn_admin:configure(#{guard => fun(Req) -> ... end})` | Requests for which the fun returns exactly `true` |
| `LYN_ADMIN_PASSWORD` (12 characters or more) or `LYN_ADMIN_PASSWORD_HASH` (from `lyn_auth:hash_password/1`) | Who signs in as `LYN_ADMIN_EMAIL` or `LYN_ADMIN_USER` (default `admin`) with it |
| `lyn_admin:configure(#{authenticate => fun(Email, Password, Req) -> ... end})` | Whom the fun accepts (it returns the user's map, `true`, or `false`) |
| A `users` table | Accounts whose `role` is `admin`, `super`, `superadmin`, `super_admin` or `owner` (any account with the ability, when one is set) |

Other options: `title`, `prefix`, `allowed_hosts`, `built_in_login` (`false` sends people to the app's `/login`),
`require_login`, `studio_url`. `prefix` is a path (`/manage`); with anything else the console stays at `/_lyn/admin`.
`studio_url` is a path of this site or `http(s)://...`, or there is no link to Studio.

While the database can't be reached, Lyn can't tell whether there are accounts, so the console refuses everybody, you too:
pages with 403, the API with 503. The terminal or log has the error. What needs no accounts goes on: `LYN_ADMIN_PASSWORD`
(or `_HASH`), a `guard`, an `authenticate` of your own, and `require_login => false`.

Sign-in allows 10 tries a minute per address and 20 per 5 minutes per account from addresses that haven't signed in
to it lately (then `429` with `Retry-After`). There is no default password. A new password, or a changed role,
signs the session out.

### Quick sign-in, and tunnels

In development, the sign-in page lists the administrators of the `users` table to sign in as with one click
(`POST /_lyn/admin/api/dev-login`). It asks for no password, so it is only for you, at this computer:

- The address in the browser has to be `localhost`, `*.localhost`, `127.0.0.1` or `[::1]`. A name in
  `LYN_ADMIN_HOSTS` or `allowed_hosts` doesn't count: it may be a tunnel's.
- It is off once `LYN_ADMIN_PASSWORD` (or `_HASH`), `ability`, `guard` or `authenticate` is set: sign in with that
  instead. A session it made ends then too, and when its cookie is used anywhere the quick sign-in isn't open.
- Visitors of a tunnel or proxy that says whom it connects for (ngrok and cloudflared do) don't get it, though it
  connects from `127.0.0.1` too: an address it passes on in `X-Forwarded-For`, `X-Real-IP`, `CF-Connecting-IP`,
  `True-Client-IP`, `X-Client-IP`, `X-Cluster-Client-IP`, `Fly-Client-IP` or `Forwarded` (any spelling, every line)
  isn't this computer's, or `X-Forwarded-Host` names another host than the one asked for. In an app without
  `LYN_ADMIN_PASSWORD` or another rule, the same goes for the whole console, and the refusal names the header.
- Its session is over when the account is deleted or isn't an administrator any more.

**To show the console to someone through a tunnel, set `LYN_ADMIN_PASSWORD`, and put the tunnel's name in
`LYN_ADMIN_HOSTS`**: in development a password doesn't switch the check of the host name off, or a page on another site
could reach the console through DNS rebinding. What passes on no address can't be
told from you, and opens the console to everyone it lets in while no password is set:

- Raw TCP forwards: `ssh -R`, `ngrok tcp`, a port forwarded in a router.
- A proxy that isn't set to pass the address on. nginx's plain `proxy_pass` is one.

A proxy on your own computer needs these lines, with the name you browse to in `LYN_ADMIN_HOSTS` (Apache passes the
address on by itself; add `ProxyPreserveHost On`):

```nginx
proxy_set_header Host $host;
proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
```

Every call to the console's API needs the header `X-Lyn-Admin: 1`, and is refused when the browser says another
site sent it (`Sec-Fetch-Site`, `Origin`). Every answer is `no-store`, can't be framed, and isn't shared with other
origins.

## Access Control

Administrators (and holders of `admin.rbac`) manage permissions, roles and groups there; others with `admin.rbac`
may only grant what they hold. The tables (`lyn_roles`, `lyn_user_groups`, ...) are created in the app's database
with the first role, group or permission that is saved; looking makes none. The permissions listed are those the app uses (`-permission`, `lyn_permissions:allowed/2` and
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
function for what you need. The chart of table sizes, the CSV export of a whole table and the CSV import into one are
gone: a table an `-admin` function shows has its own export, and one with `type => import` takes a CSV file. The console's form posts with a CSRF token became API calls with `X-Lyn-Admin: 1`.
