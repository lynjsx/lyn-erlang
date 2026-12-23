# Mail

```erlang
{ok, _} = lyn_mail:send(#{
    to => <<"ada@example.com">>,
    subject => <<"Welcome">>,
    html => <<"<h1>Hello!</h1>">>,
    text => <<"Hello!">>
}).
```

`lyn_mail:queue/1` sends it from [the job queue](queue-and-schedule.md).

`lyn.json`:

```json
{"mail": {"driver": "smtp", "from": "Shop <shop@example.com>", "host": "smtp.example.com", "port": 587,
          "username": "...", "password": "...", "tls": "starttls"}}
```

| `driver` | Needs |
|----------|-------|
| `smtp` | `host`, `port`, `username`, `password`; `tls` is `starttls`, `implicit` (port 465) or `none` |
| `resend` | `api_key` |
| `postmark` | `token` |
| `http` | `url`, `api_key`: an address that takes the same JSON as Resend |
| `log` (default) | nothing: messages stay in memory |

- The server's certificate is checked against its name. `cacertfile` names a private authority. A password is never sent without TLS.
- `{error, Reason}` means it wasn't sent: check for it.
- A line break in an address or subject is an error, so that nobody adds headers through a form.

While you develop, [Studio](studio.md#activity-what-the-app-does-when-nobody-looks) shows the last mails, sent or not, also those of `lyne queue:work`. Nothing is kept in production.

In tests:

```erlang
lyn_mail:fake(),
{ok, _} = lyn_mail:send(#{to => <<"ada@example.com">>, subject => <<"Hi">>, text => <<"Hi">>}),
ok = lyn_mail:assert_sent(<<"ada@example.com">>),
lyn_mail:unfake().
```
