# Admin console (`/_lyn/admin`)

Functions marked `-admin` get a form in the console, next to the tables of the database (search, pages, CSV export and import) and signing in as another user.

```erlang
-module(team_admin).

-admin(#{title => <<"Remove old sessions">>, group => <<"Maintenance">>}).
purge_sessions() ->
    lyn_auth:sweep_sessions(lyn_auth:current_config()).
```

An `-admin` function runs from the console only. `/_lyn/rpc` answers 404 for it.

## Who gets in

In development the console is on. **In production it is off** until `LYN_ADMIN=1` (or `"admin": true` in `lyn.json`).

| Way in | Needs |
|--------|-------|
| A signed-in user of your app | the permission `admin.access`; the role `admin` has it unless you define that role yourself |
| The console's own sign-in | `LYN_ADMIN_PASSWORD`, 12 characters or more. With `LYN_ADMIN_EMAIL`, that address (or a plain name, such as `admin`) too |

There is no default password, and no way in without one in development either: without `LYN_ADMIN_PASSWORD` the sign-in form stays closed. To show the console to somebody through a tunnel, use one that passes the visitor's address on: others [open Studio too](studio.md#tunnels-and-proxies). After 5 wrong tries an address waits 5 minutes. A new password signs everybody out of the console.

```erlang
lyn_permissions:define_role(<<"support">>, [<<"tickets.*">>, <<"admin.access">>]).
```

Everything that changes something is a POST with the session's CSRF token. Columns whose names say password, secret, token, hash or API key are never shown or exported.
