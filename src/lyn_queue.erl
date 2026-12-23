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
          "created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, "
          "updated_at INTEGER, "
          "last_trace TEXT, "
          "public_error TEXT);">>
    ),
    %% (a table made by an older version doesn't have these)
    Have = [N || #{<<"name">> := N} <- lyn_db:query(<<"PRAGMA table_info(lyn_jobs)">>, [])],
    [add_column(<<Name/binary, " ", Type/binary>>)
     || {Name, Type} <- [{<<"updated_at">>, <<"INTEGER">>}, {<<"last_trace">>, <<"TEXT">>}, {<<"public_error">>, <<"TEXT">>}], not lists:member(Name, Have)],
    ok.

%% Is there a queue yet? Looking at it makes no table, and adds no column to an old one.
has_table() ->
    lyn_db:query(<<"SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'lyn_jobs'">>, []) =/= [].

%% The rows of a look at the queue
look(Sql, Bindings) ->
    case has_table() of
        true -> lyn_db:query(Sql, Bindings);
        false -> []
    end.

%% (another process may add it at the same moment)
add_column(Column) ->
    try lyn_db:exec_raw(<<"ALTER TABLE lyn_jobs ADD COLUMN ", Column/binary>>)
    catch Class:Reason ->
        Text = iolist_to_binary(io_lib:format("~p", [Reason])),
        case binary:match(Text, <<"duplicate column">>) of
            nomatch -> erlang:raise(Class, Reason, []);
            _ -> ok
        end
    end.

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
            lyn_db:execute(<<"UPDATE lyn_jobs SET progress = ?, progress_msg = ?, updated_at = ? WHERE id = ?">>,
                           [Pct, MsgBin, erlang:system_time(second), JobId]);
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
        <<"UPDATE lyn_jobs SET ", Set/binary, ", updated_at = ? WHERE id = ? AND status = 'running' AND attempts = ?">>,
        Values ++ [erlang:system_time(second), Id, Attempt]
    ),
    N =:= 1.

status(JobId) ->
    case look(<<"SELECT * FROM lyn_jobs WHERE id = ?">>, [JobId]) of
        [] -> undefined;
        [Row | _] -> for_app(Row)
    end.

%% What an app may show its visitors: that a job failed, not why (an error names tables, files and hosts), in development
%% too. A job that ends with lyn_rpc_error:raise/1,2,3 writes for them. Studio and the log have the reason.
for_app(Row0) ->
    Row = maps:without([<<"last_trace">>, <<"public_error">>], Row0),
    case maps:get(<<"last_error">>, Row, undefined) of
        Why when is_binary(Why) -> Row#{<<"last_error">> := public_error(maps:get(<<"public_error">>, Row0, undefined))};
        _ -> Row
    end.

public_error(Text) when is_binary(Text) -> Text;
public_error(_) -> <<"The job failed">>.

list() -> list(50).
list(Limit) ->
    [for_app(R) || R <- look(<<"SELECT * FROM lyn_jobs ORDER BY id DESC LIMIT ?">>, [Limit])].

run_next() -> run_next(<<"default">>).
run_next(Queue0) ->
    ensure_table(),
    write_ends(),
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
                    <<"UPDATE lyn_jobs SET status = 'running', attempts = ?, leased_until = ?, updated_at = ? WHERE id = ?">>,
                    [Att + 1, LeaseUntil, Now, Id]
                ),
                R#{<<"attempts">> => Att + 1}
        end
    end),
    case Row of
        undefined ->
            empty;
        #{<<"id">> := Id, <<"job">> := JobName, <<"payload">> := PayJson, <<"attempts">> := Attempts, <<"max_attempts">> := MaxAtt} ->
            erlang:put({lyn_lease, Id}, Attempts),
            try
                case lyn_json:decode_safe(PayJson) of
                    %% its last worker died without a word, and so did those before
                    _ when Attempts > MaxAtt -> fail_job(Id, JobName, <<"The worker stopped while running this job">>, null, null, Attempts, MaxAtt);
                    {ok, Payload} -> execute_job(Id, JobName, Payload, Attempts, MaxAtt);
                    %% (not without its payload, and not again: it stays as it is)
                    _ -> fail_job(Id, JobName, <<"The job's payload can't be read as JSON">>, null, null, Attempts, Attempts)
                end
            after
                erlang:erase({lyn_lease, Id})
            end
    end.

execute_job(Id, JobName, Payload, Attempts, MaxAtt) ->
    case handler(JobName) of
        undefined ->
            fail_job(Id, JobName, <<"No handler registered for job ", JobName/binary>>, null, null, Attempts, MaxAtt);
        Fun ->
            try lyn_db:ended(fun() ->
                    case erlang:fun_info(Fun, arity) of
                        {arity, 2} -> Fun(Payload, Id);
                        _ -> Fun(Payload)
                    end
                end) of
                Res ->
                  %% (not in the try: a job that is done hasn't failed when that can't be written)
                  case ended(Id, Attempts, <<"status = 'completed', progress = 100, last_error = NULL, last_trace = NULL, public_error = NULL">>, []) of
                    true ->
                        lyn_live:publish(<<"job:", (integer_to_binary(Id))/binary>>, #{<<"id">> => Id, <<"status">> => <<"completed">>, <<"progress">> => 100}),
                        {ok, Id, Res};
                    false ->
                        {taken_over, Id}
                  end
            catch
                Class:Reason:Stack ->
                    Err = iolist_to_binary(io_lib:format("~p:~p", [Class, Reason])),
                    Where = unicode:characters_to_binary(erl_error:format_exception(Class, Reason, Stack)),
                    Public = case Reason of
                        {lyn_rpc_error, _, Said, _} when is_binary(Said) -> Said;
                        _ -> null
                    end,
                    fail_job(Id, JobName, Err, string:slice(Where, 0, 4000), Public, Attempts, MaxAtt)
            end
    end.

%% How a job ended. When the database doesn't take that (away, full), it is kept as long as this program runs and written
%% before the next job: the row still says "running", and the job would run a second time.
ended(Id, Attempt, Set, Values) ->
    try held(Id, Attempt, Set, Values)
    catch Class:Reason ->
        logger:error("Lyn queue: how job ~p ended can't be written yet: ~ts", [Id, lyn_mask:reason(Class, Reason)]),
        lyn_state:put_global(queue_ends, Id, {Attempt, Set, Values}),
        true
    end.

write_ends() ->
    lists:foreach(fun({Id, {Attempt, Set, Values}}) ->
        _ = held(Id, Attempt, Set, Values), % (false: another worker has the job by now, and its news count)
        lyn_state:delete_global(queue_ends, Id)
    end, lyn_state:list_global(queue_ends)).

%% (lyn_mail:queue/1's own is always there: the worker is often another program than the one that wrote the mail)
handler(JobName) ->
    case lyn_state:get_global(queue_handlers, JobName) of
        undefined when JobName =:= <<"lyn:mail">> -> fun lyn_mail:send_queued/1;
        Fun -> Fun
    end.

%% (the channel says that it failed, not why: visitors may follow it, and an error can hold anything)
fail_job(Id, JobName, Err, Trace, Public, Attempts, MaxAtt) ->
    logger:error("Lyn queue: job ~p (~ts) failed, attempt ~p of ~p: ~ts", [Id, lyn_mask:secrets(JobName), Attempts, MaxAtt, lyn_mask:secrets(case Trace of null -> Err; _ -> Trace end)]),
    case Attempts >= MaxAtt of
        true ->
            case ended(Id, Attempts, <<"status = 'failed', last_error = ?, last_trace = ?, public_error = ?">>, [Err, Trace, Public]) of
                true ->
                    lyn_live:publish(<<"job:", (integer_to_binary(Id))/binary>>, #{<<"id">> => Id, <<"status">> => <<"failed">>, <<"error">> => public_error(Public)}),
                    {failed, Id, Err};
                false ->
                    {taken_over, Id}
            end;
        false ->
            Backoff = round(math:pow(2, Attempts)) * 5,
            NextAt = erlang:system_time(second) + Backoff,
            case ended(Id, Attempts, <<"status = 'pending', available_at = ?, last_error = ?, last_trace = ?, public_error = ?">>, [NextAt, Err, Trace, Public]) of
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
    work_loop(Queue, SleepMs, undefined).

%% A database that is away for a moment doesn't end the worker; one that stays away does.
-define(AWAY_MS, 60000).

work_loop(Queue, SleepMs, AwaySince) ->
    try run_next(Queue) of
        empty ->
            timer:sleep(SleepMs),
            work_loop(Queue, SleepMs, undefined);
        _ ->
            work_loop(Queue, SleepMs, undefined)
    catch Class:Reason:Stack ->
        Now = erlang:monotonic_time(millisecond),
        Since = case AwaySince of undefined -> Now; _ -> AwaySince end,
        AwaySince =:= undefined andalso logger:error("Lyn queue: the worker can't read its jobs, and tries again: ~ts", [lyn_mask:reason(Class, Reason)]),
        Now - Since < ?AWAY_MS orelse erlang:raise(Class, Reason, Stack),
        timer:sleep(max(100, SleepMs)),
        work_loop(Queue, SleepMs, Since)
    end.

%% For Studio's Queue section (docs/studio-api.md)

stats() ->
    Now = erlang:system_time(second),
    Count = fun(Where, Args) ->
        case look(<<"SELECT COUNT(*) AS n FROM lyn_jobs WHERE ", Where/binary>>, Args) of
            [#{<<"n">> := N}] -> N;
            [] -> 0
        end
    end,
    Queues = maps:from_list([{Q, N} || #{<<"queue">> := Q, <<"n">> := N} <- look(
        <<"SELECT queue, COUNT(*) AS n FROM lyn_jobs WHERE status IN ('pending', 'running') GROUP BY queue ORDER BY queue">>, [])]),
    #{
        <<"pending">> => Count(<<"status = 'pending' AND available_at <= ?">>, [Now]),
        <<"delayed">> => Count(<<"status = 'pending' AND available_at > ?">>, [Now]),
        <<"reserved">> => Count(<<"status = 'running'">>, []),
        <<"failed">> => Count(<<"status = 'failed'">>, []),
        <<"queues">> => Queues
    }.

%% (times are Unix seconds)
-define(ROWS, "SELECT *, CAST(strftime('%s', created_at) AS INTEGER) AS made_at FROM lyn_jobs ").

%% Jobs waiting or running
active(Limit) ->
    [job_view(R) || R <- look(<<?ROWS, "WHERE status IN ('pending', 'running') ORDER BY id DESC LIMIT ?">>, [Limit])].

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
        <<"lastError">> => shown(maps:get(<<"last_error">>, R, null)),
        <<"createdAt">> => maps:get(<<"made_at">>, R)
    }.

%% (whole, but without secrets)
shown(Text) when is_binary(Text) -> lyn_mask:secrets(Text);
shown(_) -> null.

%% When something last happened to the job
last_change(#{<<"updated_at">> := At}) when is_integer(At) -> At;
last_change(#{<<"made_at">> := At}) -> At.

failed(Limit) ->
    [begin
         {Class, Message} = what_failed(shown(maps:get(<<"last_error">>, R, null))),
         #{
             <<"id">> => maps:get(<<"id">>, R),
             <<"queue">> => maps:get(<<"queue">>, R),
             <<"name">> => maps:get(<<"job">>, R),
             <<"payload">> => maps:get(<<"payload">>, R),
             <<"attempts">> => maps:get(<<"attempts">>, R),
             <<"exception_class">> => Class,
             <<"error_message">> => Message,
             <<"trace">> => shown(maps:get(<<"last_trace">>, R, null)),
             <<"failed_at">> => last_change(R)
         }
     end || R <- look(<<?ROWS, "WHERE status = 'failed' ORDER BY id DESC LIMIT ?">>, [Limit])].

%% `error:badarg` as its class and its reason
what_failed(Text) when is_binary(Text) ->
    case binary:split(Text, <<":">>) of
        [Class, Reason] when Class =:= <<"error">>; Class =:= <<"exit">>; Class =:= <<"throw">> -> {Class, Reason};
        _ -> {<<"error">>, Text}
    end;
what_failed(_) -> {<<"error">>, <<>>}.

recent_progress(Limit) ->
    [#{
        <<"jobId">> => maps:get(<<"id">>, R),
        <<"queue">> => maps:get(<<"queue">>, R),
        <<"name">> => maps:get(<<"job">>, R),
        <<"status">> => maps:get(<<"status">>, R),
        <<"progress">> => maps:get(<<"progress">>, R),
        <<"message">> => shown(maps:get(<<"progress_msg">>, R)),
        <<"result">> => null,
        <<"error">> => shown(maps:get(<<"last_error">>, R, null)),
        <<"updatedAt">> => last_change(R)
    } || R <- look(<<?ROWS, "WHERE progress > 0 OR progress_msg <> '' OR status IN ('running', 'failed') "
                             "ORDER BY id DESC LIMIT ?">>, [Limit])].

%% A failed job runs again, from its first attempt; the same id
retry(Id) ->
    ensure_table(),
    #{changes := N} = lyn_db:execute(<<"UPDATE lyn_jobs SET status = 'pending', attempts = 0, available_at = ?1, updated_at = ?1, leased_until = 0 "
                                       "WHERE id = ? AND status = 'failed'">>, [erlang:system_time(second), Id]),
    case N of 1 -> {ok, Id}; 0 -> {error, not_failed} end.

retry_all() ->
    ensure_table(),
    #{changes := N} = lyn_db:execute(<<"UPDATE lyn_jobs SET status = 'pending', attempts = 0, available_at = ?1, updated_at = ?1, leased_until = 0 "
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
