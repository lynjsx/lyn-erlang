# Testing

`lyn_test` asks an app without a server in between, from EUnit:

```erlang
Client = lyn_test:new(<<"examples/board">>),
Res = lyn_test:get(Client, <<"/">>),
ok = lyn_test:assert_status(Res, 200),
ok = lyn_test:assert_see(Res, <<"Sprint board">>),

%% The page in a small DOM in Node, with the code a browser gets
{ok, #{<<"result">> := _First}} = lyn_test:browser_eval(maps:get(body, Res), <<"
    document.querySelectorAll('.toolbar button')[1].click();
    await flush();
    return document.querySelector('.card .title').textContent.trim();
">>),

%% A function that browser code doesn't call isn't there
ok = lyn_test:assert_status(lyn_test:rpc(Client, <<"board:secret">>, []), 404).
```

Also `post/3`, `post_json/3`, `upload/4`, `assert_dont_see/2`, `assert_json/3`, `assert_live_published/2` and `lyn_mail:fake/0`. `browser_eval/2` needs Node.

Lyn's own tests: `rebar3 eunit`. They include `docs/`: each Erlang block on these pages is compiled and checked.
