# Live updates

`live(...)` is state that follows the server. The browser asks `/_lyn/live` for news: after a second, and up to every 8 seconds while nothing happens. Tabs share the answers, and hidden ones wait. `/_lyn/live` also gives an event stream (`Accept: text/event-stream`) to clients of your own.

## What a function reads

```erlang
-module(task_board).

-rpc.
-auth(true).
list_tasks() -> lyn_query:get(lyn_query:from(<<"tasks">>)).

-page("/tasks").
-auth(true).
tasks() ->
    Tasks = live(list_tasks()),
    <ul>{[<li key={maps:get(<<"id">>, T)}>{maps:get(<<"title">>, T)}</li> || T <- Tasks]}</ul>.
```

Lyn notes which tables `list_tasks()` reads. After a write to one of them (and its commit) the browser asks the function again, so it has to be marked `-rpc.`, and its guards hold each time.

## A channel of your own

```erlang
-module(job_bar).

-rpc.
job_percent(Id) -> lyn_cache:get(<<"job:", (integer_to_binary(Id))/binary>>, 0).

-component.
job_bar(#{<<"id">> := Id}) ->
    Percent = live(<<"percent:", (integer_to_binary(Id))/binary>>, job_percent(Id)),
    <progress value={Percent} max="100" />.
```

```erlang
lyn_live:publish(<<"percent:7">>, 40).
```

## Who may listen

Nobody, until the server says so. Drawing `live(...)` puts a signed grant in the page, for those channels, this user and 12 hours. A client of your own, without a page, needs a rule:

```erlang
lyn_live:allow_channel(<<"orders:*">>, fun(User, <<"orders:", Team/binary>>) ->
    is_map(User) andalso maps:get(<<"team">>, User, undefined) =:= Team
end).
```

A `*` at the end stands for the rest of the name.

[Studio](studio.md#activity-what-the-app-does-when-nobody-looks) lists the channels and the last events, and publishes one for a try.

## Several servers

Events live in the memory of one server: the last 1,000. A page that missed more, or the start of a new server, gets one event for each of its channels with `null` as `payload`: ask for the value again. `MERCURE_URL` and `MERCURE_JWT` publish them to a Mercure hub too, for clients of your own that listen there.
