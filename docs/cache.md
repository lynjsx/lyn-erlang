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

A user and password go in the address: `redis://app:secret@host:6379`, or `redis://:secret@host:6379` with only a password. A `%` in them is written `%25`, and a `:` in the user `%3A`; other signs may stand as they are. The number after the host is the database (`redis://host:6379/2`; without one, 0): `lyn_cache:flush/0` empties that one, so give each app its own.

`rediss://` is Redis with TLS. The server's certificate has to be good for the host's name; one signed by an authority of your own names that: `rediss://app:secret@host:6380/0?cacertfile=/etc/redis-ca.pem`.

`lyn_cache:increment(<<"visits">>)` and `increment/2` count in one step, so that requests at the same time lose nothing. A new counter is kept for an hour, one that is there keeps the time it has.
