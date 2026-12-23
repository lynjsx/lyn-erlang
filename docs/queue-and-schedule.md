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

`lyn_queue:progress/3` publishes on the channel `job:<id>` for [`live`](live.md). Progress and results are for who started the job: check that in the function that reads them. When a job fails, the channel, `lyn_queue:status/1` and `lyn_queue:list/1` say "The job failed" and not why, in development too: an error can name tables, files and passwords. A job that ends with `lyn_rpc_error:raise(<<"The file has no rows">>)` writes for the visitor, and that text is told. The real error is in the log, in Studio and in `lyn_queue:failed/1`.

A job whose payload can't be read fails without running. When the database is away as a job ends, the worker writes the end down as soon as it can, so the job doesn't run twice; a worker that can't read its jobs tries again for a minute before it stops.

## Schedules

```erlang
lyn_schedule:register(<<"cleanup">>, <<"0 3 * * *">>, fun() -> lyn_cache:flush() end).
```

Five fields (minute, hour, day, month, weekday), or `@hourly`, `@daily` and so on, all in UTC. A field is `*`, a number, a range (`1-5`), a list (`1,15`) or a step (`*/10`; `5/15` is every 15 from 5 on); months and weekdays are numbers, and Sunday is `0` or `7`. A task runs on a day that both the day and the weekday allow. An expression that can't be read never runs, and the app and the other tasks go on: `lyne schedule:work` says so when it starts, `lyne schedule:run` counts it as failed, and so does [Studio](studio.md#activity-what-the-app-does-when-nobody-looks), which also runs a task on demand.

`lyne schedule:work` keeps running; `lyne schedule:run` does what is due now, for a crontab. With several servers that share the database, one of them runs each task. A task that fails or is killed doesn't stop the others. `schedule:run` prints what failed and then ends with status 1.

Options are the fourth argument:

```erlang
lyn_schedule:register(<<"report">>, <<"0 6 * * 1-5">>, fun() -> lyn_cache:forget(<<"report">>) end,
                      #{description => <<"The morning report">>, lock_ttl => 1800, without_overlapping => true}).
```

`without_overlapping` (on unless you say `false`) skips a run while the one before still goes on, for at most `lock_ttl` seconds (300).
