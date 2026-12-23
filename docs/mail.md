# Mail

```erlang
{ok, _} = lyn_mail:send(#{
    to => <<"ada@example.com">>,
    subject => <<"Welcome">>,
    html => <<"<h1>Hello!</h1>">>,
    text => <<"Hello!">>
}).
```

`to`, `cc`, `bcc` and `reply_to` are an address or a list of them, with or without a name: `<<"Ann <ann@example.com>">>`. With both `html` and `text`, the reader's mail program chooses. `headers` is a map of further ones (`#{<<"List-Unsubscribe">> => <<"<https://...>">>}`). Attachments aren't supported: such a message is refused with `{error, {not_supported, attachments}}`; link to [a file](uploads-and-storage.md) instead.

`lyn_mail:queue/1` gives the message to [the job queue](queue-and-schedule.md): `lyne queue:work` sends it, and tries again later when the mail server can't be reached or refuses it.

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
- `{error, Reason}` means it wasn't sent: check for it, or use `queue/1`.
- A line break in an address or subject is an error, so that nobody adds headers through a form.

While you develop, [Studio](studio.md#activity-what-the-app-does-when-nobody-looks) shows the last mails, sent or not, also those of `lyne queue:work`. Nothing is kept in production.

In tests:

```erlang
lyn_mail:fake(),
{ok, _} = lyn_mail:send(#{to => <<"ada@example.com">>, subject => <<"Hi">>, text => <<"Hi">>}),
ok = lyn_mail:assert_sent(<<"ada@example.com">>),
lyn_mail:unfake().
```
