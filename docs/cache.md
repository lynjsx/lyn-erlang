# Cache

```erlang
Stats = lyn_cache:remember(<<"dashboard:stats">>, 300, fun() ->
    #{<<"users">> => lyn_query:count(lyn_query:from(<<"users">>))}
end),
lyn_cache:put(<<"greeting">>, <<"Hello">>, 60),
lyn_cache:forget(<<"greeting">>),
Stats.
```

In memory unless `app/bootstrap.erl` chooses another place:

```erlang
lyn_cache:use_driver({file, <<".lyn-cache/cache">>}),
lyn_cache:use_driver({redis, <<"redis://127.0.0.1:6379">>}).
```
