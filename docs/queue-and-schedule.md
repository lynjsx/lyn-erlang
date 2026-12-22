# Jobs and schedules

Both are set up in `app/bootstrap.erl`, which every process of the app runs.

## Jobs

```erlang
lyn_queue:register_handler(<<"export_csv">>, fun(#{<<"team">> := _Team}, JobId) ->
    lyn_queue:progress(JobId, 50, <<"Writing rows">>),
    ok
end),
lyn_queue:enqueue_unique(<<"export_csv">>, <<"export:42">>, #{<<"team">> => 42}).
```

`lyne queue:work` runs them. They are in the database, so they survive a restart. A job that fails is tried again, later each time; one that says nothing for 5 minutes is taken up by another worker, so a job may run twice, and a long one should call `progress/3`, which keeps it. The worker that lost it stops there. `enqueue_unique/3` gives the id of the same job if it still waits.

`lyn_queue:progress/3` publishes on the channel `job:<id>` for [`live`](live.md). Progress and results are for who started the job: check that in the function that reads them.

## Schedules

```erlang
lyn_schedule:register(<<"cleanup">>, <<"0 3 * * *">>, fun() -> lyn_cache:flush() end).
```

Five fields, or `@hourly`, `@daily` and so on. `lyne schedule:work` keeps running; `lyne schedule:run` does what is due now, for a crontab. With several servers, one of them runs each task.
