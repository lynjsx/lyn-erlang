-module(lyn_queue).

%% Durable SQLite-backed Job Queue with:
%%   - Worker leases (crash recovery)
%%   - Exponential backoff retries + dead-letter queue
%%   - Unique job deduplication (`enqueue_unique/3`)
%%   - Live job progress reporting (`progress/3` broadcasts on `lyn_live`)

-export([
    ensure_table/0,
    register_handler/2,
    enqueue/2, enqueue/3,
    enqueue_unique/3, enqueue_unique/4,
    progress/3,
    status/1,
    list/0, list/1,
    run_next/0, run_next/1,
    drain/0,
    work/1,
    stats/0, active/1, failed/1, recent_progress/1,
    retry/1, retry_all/0, forget/1, flush_failed/0,
    work_some/2
]).

%% Seconds that a job may be silent before another worker takes it
-define(LEASE, 300).

ensure_table() ->
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS lyn_jobs ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "queue TEXT NOT NULL DEFAULT 'default', "
          "job TEXT NOT NULL, "
          "payload TEXT NOT NULL, "
          "unique_key TEXT, "
          "status TEXT NOT NULL DEFAULT 'pending', "
          "attempts INTEGER NOT NULL DEFAULT 0, "
          "max_attempts INTEGER NOT NULL DEFAULT 3, "
          "progress INTEGER NOT NULL DEFAULT 0, "
          "progress_msg TEXT NOT NULL DEFAULT '', "
          "available_at INTEGER NOT NULL, "
          "leased_until INTEGER NOT NULL DEFAULT 0, "
          "last_error TEXT, "
          "created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);">>
    ).

register_handler(JobName, Fun) when is_function(Fun, 2) orelse is_function(Fun, 1) ->
    lyn_state:put_global(queue_handlers, to_bin(JobName), Fun),
    ok.

enqueue(JobName, Payload) -> enqueue(JobName, Payload, #{}).
enqueue(JobName0, Payload, Opts) ->
    ensure_table(),
    JobName = to_bin(JobName0),
    Queue = to_bin(maps:get(queue, Opts, <<"default">>)),
    MaxAttempts = maps:get(max_attempts, Opts, 3),
    Delay = maps:get(delay, Opts, 0),
    UniqueKey = maps:get(unique_key, Opts, undefined),
    Avail = erlang:system_time(second) + Delay,
    Id = lyn_db:insert_get_id(
        <<"INSERT INTO lyn_jobs (queue, job, payload, unique_key, max_attempts, available_at) VALUES (?, ?, ?, ?, ?, ?)">>,
        [Queue, JobName, lyn_json:encode(Payload), UniqueKey, MaxAttempts, Avail]
    ),
    lyn_live:publish(<<"job:", (integer_to_binary(Id))/binary>>, #{<<"id">> => Id, <<"status">> => <<"pending">>, <<"progress">> => 0}),
    Id.

enqueue_unique(JobName, UniqueKey, Payload) ->
    enqueue_unique(JobName, UniqueKey, Payload, #{}).
enqueue_unique(JobName, UniqueKey0, Payload, Opts) ->
    ensure_table(),
    UK = to_bin(UniqueKey0),
    %% one transaction: two requests at the same moment get the same job
    lyn_db:transaction(fun() ->
        case lyn_db:query_one(
            <<"SELECT id FROM lyn_jobs WHERE unique_key = ? AND status IN ('pending', 'running') LIMIT 1">>,
            [UK]
        ) of
            #{<<"id">> := ExistingId} -> ExistingId;
            undefined -> enqueue(JobName, Payload, Opts#{unique_key => UK})
        end
    end).

%% Tells how far a job is, and keeps it: a job that says nothing for five minutes counts
%% as lost and runs again. One that was lost meanwhile stops here.
progress(JobId, Percent, Msg) ->
    ensure_table(),
    Pct = max(0, min(100, Percent)),
    MsgBin = to_bin(Msg),
    case erlang:get({lyn_lease, JobId}) of
        undefined ->
            lyn_db:execute(<<"UPDATE lyn_jobs SET progress = ?, progress_msg = ? WHERE id = ?">>, [Pct, MsgBin, JobId]);
        Attempt ->
            Until = erlang:system_time(second) + ?LEASE,
            held(JobId, Attempt, <<"progress = ?, progress_msg = ?, leased_until = ?">>, [Pct, MsgBin, Until])
                orelse error(job_taken_over)
    end,
    lyn_live:publish(<<"job:", (integer_to_binary(JobId))/binary>>, #{
        <<"id">> => JobId,
        <<"status">> => <<"running">>,
        <<"progress">> => Pct,
        <<"message">> => MsgBin
    }),
    ok.

%% Changes a running job, but only for the attempt that holds it.
held(Id, Attempt, Set, Values) ->
    #{changes := N} = lyn_db:execute(
        <<"UPDATE lyn_jobs SET ", Set/binary, " WHERE id = ? AND status = 'running' AND attempts = ?">>,
        Values ++ [Id, Attempt]
    ),
    N =:= 1.

status(JobId) ->
    ensure_table(),
    lyn_db:query_one(<<"SELECT * FROM lyn_jobs WHERE id = ?">>, [JobId]).

list() -> list(50).
list(Limit) ->
    ensure_table(),
    lyn_db:query(<<"SELECT * FROM lyn_jobs ORDER BY id DESC LIMIT ?">>, [Limit]).

run_next() -> run_next(<<"default">>).
run_next(Queue0) ->
    ensure_table(),
    Queue = to_bin(Queue0),
    Now = erlang:system_time(second),
    LeaseUntil = Now + ?LEASE,
    Row = lyn_db:transaction(fun() ->
        case lyn_db:query_one(
            <<"SELECT * FROM lyn_jobs WHERE queue = ? AND ((status = 'pending' AND available_at <= ?) OR (status = 'running' AND leased_until < ?)) ORDER BY id ASC LIMIT 1">>,
            [Queue, Now, Now]
        ) of
            undefined -> undefined;
            #{<<"id">> := Id, <<"attempts">> := Att} = R ->
                lyn_db:execute(
                    <<"UPDATE lyn_jobs SET status = 'running', attempts = ?, leased_until = ? WHERE id = ?">>,
                    [Att + 1, LeaseUntil, Id]
                ),
                R#{<<"attempts">> => Att + 1}
        end
    end),
    case Row of
        undefined ->
            empty;
        #{<<"id">> := Id, <<"job">> := JobName, <<"payload">> := PayJson, <<"attempts">> := Attempts, <<"max_attempts">> := MaxAtt} ->
            Payload = case lyn_json:decode_safe(PayJson) of {ok, P} -> P; _ -> #{} end,
            erlang:put({lyn_lease, Id}, Attempts),
            try
                case Attempts > MaxAtt of
                    %% its last worker died without a word, and so did those before
                    true -> fail_job(Id, <<"The worker stopped while running this job">>, Attempts, MaxAtt);
                    false -> execute_job(Id, JobName, Payload, Attempts, MaxAtt)
                end
            after
                erlang:erase({lyn_lease, Id})
            end
    end.

execute_job(Id, JobName, Payload, Attempts, MaxAtt) ->
    case lyn_state:get_global(queue_handlers, JobName) of
        undefined ->
            fail_job(Id, <<"No handler registered for job ", JobName/binary>>, Attempts, MaxAtt);
        Fun ->
            try
                Res = case erlang:fun_info(Fun, arity) of
                    {arity, 2} -> Fun(Payload, Id);
                    _ -> Fun(Payload)
                end,
                case held(Id, Attempts, <<"status = 'completed', progress = 100">>, []) of
                    true ->
                        lyn_live:publish(<<"job:", (integer_to_binary(Id))/binary>>, #{<<"id">> => Id, <<"status">> => <<"completed">>, <<"progress">> => 100}),
                        {ok, Id, Res};
                    false ->
                        {taken_over, Id}
                end
            catch
                Class:Reason ->
                    Err = iolist_to_binary(io_lib:format("~p:~p", [Class, Reason])),
                    fail_job(Id, Err, Attempts, MaxAtt)
            end
    end.

fail_job(Id, Err, Attempts, MaxAtt) ->
    case Attempts >= MaxAtt of
        true ->
            case held(Id, Attempts, <<"status = 'failed', last_error = ?">>, [Err]) of
                true ->
                    lyn_live:publish(<<"job:", (integer_to_binary(Id))/binary>>, #{<<"id">> => Id, <<"status">> => <<"failed">>, <<"error">> => Err}),
                    {failed, Id, Err};
                false ->
                    {taken_over, Id}
            end;
        false ->
            Backoff = round(math:pow(2, Attempts)) * 5,
            NextAt = erlang:system_time(second) + Backoff,
            case held(Id, Attempts, <<"status = 'pending', available_at = ?, last_error = ?">>, [NextAt, Err]) of
                true -> {retrying, Id, Err};
                false -> {taken_over, Id}
            end
    end.

drain() ->
    drain_loop(0).

drain_loop(N) ->
    case run_next() of
        empty -> N;
        _ -> drain_loop(N + 1)
    end.

work(Opts) ->
    Queue = maps:get(queue, Opts, <<"default">>),
    SleepMs = maps:get(sleep_ms, Opts, 1000),
    io:format("[lyn-queue] Working queue '~s'...~n", [Queue]),
    work_loop(Queue, SleepMs).

work_loop(Queue, SleepMs) ->
    case run_next(Queue) of
        empty ->
            timer:sleep(SleepMs),
            work_loop(Queue, SleepMs);
        _ ->
            work_loop(Queue, SleepMs)
    end.

%% For Studio's Queue section (docs/studio-api.md)

stats() ->
    ensure_table(),
    Now = erlang:system_time(second),
    Count = fun(Where, Args) ->
        #{<<"n">> := N} = lyn_db:query_one(<<"SELECT COUNT(*) AS n FROM lyn_jobs WHERE ", Where/binary>>, Args), N
    end,
    Queues = maps:from_list([{Q, N} || #{<<"queue">> := Q, <<"n">> := N} <- lyn_db:query(
        <<"SELECT queue, COUNT(*) AS n FROM lyn_jobs WHERE status IN ('pending', 'running') GROUP BY queue ORDER BY queue">>, [])]),
    #{
        <<"pending">> => Count(<<"status = 'pending' AND available_at <= ?">>, [Now]),
        <<"delayed">> => Count(<<"status = 'pending' AND available_at > ?">>, [Now]),
        <<"reserved">> => Count(<<"status = 'running'">>, []),
        <<"failed">> => Count(<<"status = 'failed'">>, []),
        <<"queues">> => Queues
    }.

%% Jobs waiting or running
active(Limit) ->
    ensure_table(),
    [job_view(R) || R <- lyn_db:query(
        <<"SELECT * FROM lyn_jobs WHERE status IN ('pending', 'running') ORDER BY id DESC LIMIT ?">>, [Limit])].

job_view(R) ->
    Running = maps:get(<<"status">>, R) =:= <<"running">>,
    #{
        <<"id">> => maps:get(<<"id">>, R),
        <<"queue">> => maps:get(<<"queue">>, R),
        <<"name">> => maps:get(<<"job">>, R),
        <<"payload">> => payload(R),
        <<"attempts">> => maps:get(<<"attempts">>, R),
        <<"maxAttempts">> => maps:get(<<"max_attempts">>, R),
        <<"priority">> => 0,
        <<"availableAt">> => maps:get(<<"available_at">>, R),
        <<"reservedAt">> => case Running of true -> maps:get(<<"leased_until">>, R) - ?LEASE; false -> null end,
        <<"reservedBy">> => null,
        <<"uniqueKey">> => null_if_undefined(maps:get(<<"unique_key">>, R, undefined)),
        <<"lastError">> => null_if_undefined(maps:get(<<"last_error">>, R, undefined)),
        <<"createdAt">> => maps:get(<<"created_at">>, R)
    }.

failed(Limit) ->
    ensure_table(),
    [#{
        <<"id">> => maps:get(<<"id">>, R),
        <<"queue">> => maps:get(<<"queue">>, R),
        <<"name">> => maps:get(<<"job">>, R),
        <<"payload">> => payload(R),
        <<"attempts">> => maps:get(<<"attempts">>, R),
        <<"exception_class">> => <<"error">>,
        <<"error_message">> => null_if_undefined(maps:get(<<"last_error">>, R, undefined)),
        <<"failed_at">> => maps:get(<<"created_at">>, R)
    } || R <- lyn_db:query(<<"SELECT * FROM lyn_jobs WHERE status = 'failed' ORDER BY id DESC LIMIT ?">>, [Limit])].

recent_progress(Limit) ->
    ensure_table(),
    [#{
        <<"jobId">> => maps:get(<<"id">>, R),
        <<"queue">> => maps:get(<<"queue">>, R),
        <<"name">> => maps:get(<<"job">>, R),
        <<"status">> => maps:get(<<"status">>, R),
        <<"progress">> => maps:get(<<"progress">>, R),
        <<"message">> => maps:get(<<"progress_msg">>, R),
        <<"error">> => null_if_undefined(maps:get(<<"last_error">>, R, undefined)),
        <<"updatedAt">> => maps:get(<<"created_at">>, R)
    } || R <- lyn_db:query(<<"SELECT * FROM lyn_jobs WHERE progress > 0 OR progress_msg <> '' OR status IN ('running', 'failed') "
                             "ORDER BY id DESC LIMIT ?">>, [Limit])].

%% A failed job runs again, from its first attempt; the same id
retry(Id) ->
    ensure_table(),
    #{changes := N} = lyn_db:execute(<<"UPDATE lyn_jobs SET status = 'pending', attempts = 0, available_at = ?, leased_until = 0 "
                                       "WHERE id = ? AND status = 'failed'">>, [erlang:system_time(second), Id]),
    case N of 1 -> {ok, Id}; 0 -> {error, not_failed} end.

retry_all() ->
    ensure_table(),
    #{changes := N} = lyn_db:execute(<<"UPDATE lyn_jobs SET status = 'pending', attempts = 0, available_at = ?, leased_until = 0 "
                                       "WHERE status = 'failed'">>, [erlang:system_time(second)]),
    N.

forget(Id) ->
    ensure_table(),
    #{changes := N} = lyn_db:execute(<<"DELETE FROM lyn_jobs WHERE id = ? AND status = 'failed'">>, [Id]),
    N =:= 1.

flush_failed() ->
    ensure_table(),
    #{changes := N} = lyn_db:execute(<<"DELETE FROM lyn_jobs WHERE status = 'failed'">>, []),
    N.

%% Runs at most Max jobs of these queues, stopping when they are empty; how many ran
work_some(Queues, Max) ->
    work_some(Queues, Max, 0).

work_some(_Queues, Max, Done) when Done >= Max -> Done;
work_some(Queues, Max, Done) ->
    case lists:dropwhile(fun(Q) -> run_next(Q) =:= empty end, Queues) of
        [] -> Done;
        _ -> work_some(Queues, Max, Done + 1)
    end.

payload(R) ->
    case lyn_json:decode_safe(maps:get(<<"payload">>, R, <<"null">>)) of
        {ok, P} -> P;
        _ -> maps:get(<<"payload">>, R, null)
    end.

null_if_undefined(undefined) -> null;
null_if_undefined(V) -> V.

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
