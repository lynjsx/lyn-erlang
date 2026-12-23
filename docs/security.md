# Security

What Lyn does by itself, and what it leaves to you.

## Production settings

```bash
export LYN_ENV=prod
export LYN_SECRET="$(openssl rand -hex 32)"     # needed; keep it, or everybody is signed out
export LYN_SERVICE_SECRET="$(openssl rand -hex 32)"   # only with services
```

Production doesn't start without a `LYN_SECRET` (or the `APP_KEY` that `lyne new` writes into `.env`) of 32 characters or more. Debug pages, hot reloading and Studio are off there whatever `lyn.json` says, and the admin console is off until `LYN_ADMIN=1`. Sessions, access tokens, file links, live grants, services and the console each sign with a key of their own, made from the secret: a token for one is worth nothing for another.

| Variable | For |
|----------|-----|
| `LYN_ENV=prod` | production; `lyne serve --prod` and `dist/server` set it. `APP_ENV=production` in `.env` does the same. Only `development` (`dev`), `local` and `test` (`testing`) are for a developer's computer: any other name, such as `staging`, counts as production |
| `LYN_SECRET` | everything that is signed |
| `LYN_SERVICE_SECRET` | calls between services |
| `LYN_ADMIN`, `LYN_ADMIN_PASSWORD`, `LYN_ADMIN_PASSWORD_HASH`, `LYN_ADMIN_EMAIL`, `LYN_ADMIN_USER`, `LYN_ADMIN_HOSTS` | [the admin console](admin.md) |
| `LYN_STUDIO_HOSTS` | host names [Studio](studio.md) answers to besides localhost |
| `LYN_SESSION_SECURE=0` | production without HTTPS |
| `HOST`, `PORT`, `LYN_DB_PATH`, `REDIS_URL`, `MERCURE_URL`, `MERCURE_JWT` | addresses |

They may stand in `.env` beside `lyn.json`. Keep that file out of git. A value ends at its closing quote, or at a `#` with a blank before it: `APP_ENV=production # live` is production. What has such a `#` in it goes in quotes.

## What a browser can call

- `/_lyn/rpc` runs a function only if it is marked `-rpc.` and browser code of the app calls it. Every other name gets the same 404. The number of arguments must be right.
- It takes JSON only, from this site only (`Sec-Fetch-Site`, `Origin` with the same scheme, host and port) or with the session's CSRF token.
- Forms and routes that change something need the same, see [endpoints](endpoints.md).
- Guards are checked again on every request. One that Lyn can't read stops the app from starting.

## What a page gives away

- Data of a branch that the server ruled out isn't in the page.
- `{Value}` is escaped; `javascript:` and similar addresses, `srcdoc`, and event attributes with values from data are dropped, on the server and in the browser.
- The data of a page is in a `<script>` as JSON from which no text can break out.
- A mistake in production shows "500 Internal Server Error". The details go to the log.

## Error pages

In development, a mistake shows a page with the message, the `.lyne` file and line, the code around it and the stack, but only to a browser on this computer, by the rule that [Studio](studio.md) has too. Everybody else, in the same network, through a tunnel or behind a proxy, gets "500 Internal Server Error" and nothing about the app, as in production. Passwords in a message (of an address, `password=`, a secret setting of yours) are masked for everybody.

## Files and addresses

- `public/`: no `..`, dotfiles (except `.well-known`) or backslashes, and no symlink that leads out of the folder.
- Uploads come back as a download, unless their bytes are a picture, and no script in them runs. See [uploads](uploads-and-storage.md).
- `lyn_page:redirect/1` and `lyn_response:redirect/1` stay on this site; `redirect_external/1` leaves it on purpose. The address goes out in ASCII (`/č` as `/%C4%8D`).
- `lyn_outbound` fetches addresses that a visitor gave, and refuses those inside your network:

```erlang
case lyn_outbound:get(<<"https://example.com/feed.xml">>) of
    {ok, #{status := 200, body := Body}} -> Body;
    {ok, #{status := _}} -> undefined;
    {error, _Why} -> undefined
end.
```

## Limits

`lyn.json`, with what holds if you leave them out:

```json
{"limits": {"maxBodyBytes": 16777216, "maxRpcBytes": 1048576, "maxConnections": 4096,
            "maxConnectionsPerIp": 256, "headerTimeout": 10000, "bodyTimeout": 60000}}
```

A request whose end is unclear (a length and chunks, two lengths, a bad chunk size) is a 400.

## Behind a proxy

```json
{"trustedProxies": ["10.0.0.0/8"], "csp": "default-src 'self'"}
```

`X-Forwarded-For` and `X-Forwarded-Proto` count only from an address in `trustedProxies`; without it every visitor has the proxy's address, also for rate limits.

What is only for the developer at this computer ([Studio](studio.md), the [Admin Console](admin.md) without a password and its quick sign-in, hot reloading) goes by the address that connected, never by one `trustedProxies` took from a header, and refuses a request when a header (`X-Forwarded-For`, `X-Real-IP`, `CF-Connecting-IP`, `Forwarded`...) names an address elsewhere. A tunnel or proxy that passes on no address (`ssh -R`, `ngrok tcp`, a router's port forward, nginx with only `proxy_pass`) can't be told from you: don't put one in front of a development server, or set `LYN_ADMIN_PASSWORD` and a Studio guard.

## Left to you

- **A content security policy.** None is sent until you set `csp`. Pages hold their data in an inline JSON script and their component code in an inline module, so a policy without `'unsafe-inline'` for scripts stops interactive components.
- **The host name.** Lyn answers under any `Host`, except for Studio, and for the Admin Console in development. Let the proxy accept your names only.
- **HTTPS** is the proxy's work.
- **Rate limits** count in the memory of one server.
- Whether this user may see this very row: guards know users and roles, not your data.

Report a problem as [SECURITY.md](../SECURITY.md) says.
