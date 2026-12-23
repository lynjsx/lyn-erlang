-module(lyn_db).

%% Unified Database Facade:
%%   - Parameterized SQLite queries via zero-dep C port (`lyn_sqlite_port`)
%%   - Nested transactions with SAVEPOINTs & `after_commit/1` hooks
%%   - Automatic `lyn_live` table read tracking & write invalidation
%%   - Query profiling integration (`lyn_profiler`)
%%   - Optional named connections & multi-driver adapter hook

-include("lyn.hrl").

-export([
    connect/1, connect/2,
    close/0, close/1,
    connection/0, connection/1,
    is_connected/0,
    connections/0, registered/1, to_text/1,
    query/1, query/2, query/3,
    query_one/1, query_one/2,
    read/3, read/4,
    execute/1, execute/2, execute/3,
    exec_raw/1, exec_raw/2,
    insert_get_id/2,
    transaction/1, transaction/2,
    after_commit/1, after_commit/2,
    left_open/0, ended/1,
    tables/0, tables/1,
    columns/1, columns/2,
    table/1
]).

-define(NS, db_connections).

connect(Path) ->
    connect(default, Path).

connect(Name, Path0) ->
    Path = to_bin(Path0),
    one_at_a_time(Name, fun() -> connect_now(Name, Path) end).

%% Two that open a connection at the same moment get the same one: the second would close it under the first
one_at_a_time(Name, Fun) ->
    global:trans({{?MODULE, Name}, self()}, Fun, [node()]).

connect_now(Name, Path) ->
    case lyn_state:get_global(?NS, Name) of
        Pid when is_pid(Pid) -> lyn_sqlite_port:close(Pid);
        _ -> ok
    end,
    %% (not linked: it belongs to the app, not to the request that happened to need it first, and may be killed)
    case lyn_sqlite_port:start(#{path => Path}) of
        {ok, NewPid} ->
            lyn_state:put_global(?NS, Name, NewPid),
            lyn_state:put_global(?NS, {path, Name}, Path),
            {ok, NewPid};
        {error, {Code, Msg}} -> error({sql_error, Code, Msg, <<"open">>})
    end.

close() -> close(default).
%% Closed means closed: the next query opens the project's database, not the one closed here
close(Name) ->
    lyn_state:delete_global(?NS, {path, Name}),
    case lyn_state:get_global(?NS, Name) of
        Pid when is_pid(Pid) ->
            lyn_sqlite_port:close(Pid),
            lyn_state:delete_global(?NS, Name),
            ok;
        _ -> ok
    end.

connection() -> connection(default).
connection(Name) ->
    case lyn_state:get_req({tx_pid, Name}) of
        undefined ->
            case lyn_state:get_global(?NS, Name) of
                Pid when is_pid(Pid) ->
                    case is_process_alive(Pid) of
                        true -> Pid;
                        false -> auto_connect(Name)
                    end;
                _ ->
                    auto_connect(Name)
            end;
        %% In a transaction it is the connection that this began on. On another one the rest would be kept, whatever
        %% becomes of the first part.
        Pid ->
            is_process_alive(Pid) orelse
                error({sql_error, 10, <<"The connection to the database was lost during a transaction: nothing of the transaction was kept">>, <<"transaction">>}),
            Pid
    end.

%% ...for this statement
connection(Name, Sql) ->
    try connection(Name)
    catch error:{sql_error, 10, _, <<"transaction">>} = Lost ->
        lyn_state:get_req({tx_depth, Name}, 0) =:= 0 andalso ended_in_sql(Name, Sql),
        error(Lost)
    end.

%% The app's COMMIT or ROLLBACK is the end of a transaction in SQL whose connection is gone, too
ended_in_sql(Name, Sql) ->
    re:run(Sql, <<"^\\s*(?:COMMIT|END|ROLLBACK)\\b(?!\\s+(?:TRANSACTION\\s+)?TO\\b)">>, [caseless, {capture, none}]) =:= match
        andalso lyn_state:delete_req({tx_pid, Name}).

%% The names of the app's connections: the default (when there is a database to look at), then the others by name
-spec connections() -> [term()].
connections() ->
    Named = [Name || {{path, Name}, _} <- lyn_state:list_global(?NS), Name =/= default],
    [default || is_connected()] ++ lists:sort(fun(A, B) -> to_text(A) =< to_text(B) end, Named).

%% The connection of the app that somebody else named (Studio, by text): {ok, Name}, or `error`. The text is compared
%% with the names there are; it never becomes an atom, nor a connection.
-spec registered(binary()) -> {ok, term()} | error.
registered(<<"default">>) -> {ok, default};
registered(Text) ->
    case [Name || Name <- connections(), to_text(Name) =:= Text] of
        [Name | _] -> {ok, Name};
        [] -> error
    end.

%% Is there a database to look at: a connection, or the project's database file (opening it would create it). One that
%% can't be opened, or whose program ended, is there: it is tried again, and the error says what is wrong.
is_connected() ->
    case lyn_state:get_global(?NS, {path, default}) of
        undefined ->
            case lyn_project:current() of
                #{config := #lyn_config{db_path = Db} = Cfg} -> file:read_file_info(lyn_config:resolve_path(Cfg, Db)) =/= {error, enoent};
                _ -> false
            end;
        _ -> true
    end.

auto_connect(Name) ->
    one_at_a_time(Name, fun() ->
        %% (another process may have opened it meanwhile)
        case lyn_state:get_global(?NS, Name) of
            Pid when is_pid(Pid) ->
                case is_process_alive(Pid) of
                    true -> Pid;
                    false -> open_again(Name)
                end;
            _ -> open_again(Name)
        end
    end).

open_again(Name) ->
    Path = case lyn_state:get_global(?NS, {path, Name}) of
        %% (closed, or never connected: the default connection's database mustn't stand in for it)
        undefined when Name =/= default -> error({sql_error, 14, <<"No connection is called \"", (to_text(Name))/binary, "\": connect it first">>, <<"open">>});
        undefined ->
            case lyn_project:current() of
                #{config := #lyn_config{db_path = Db} = Cfg} ->
                    lyn_config:resolve_path(Cfg, Db);
                _ ->
                    <<":memory:">>
            end;
        P -> P
    end,
    {ok, Pid} = connect_now(Name, Path),
    Pid.

table(TableName) ->
    lyn_query:from(TableName).

query(Sql) -> query(Sql, []).
query(Sql, Bindings) -> query(default, Sql, Bindings).
query(ConnName, Sql0, Bindings) ->
    Sql = to_bin(Sql0),
    Pid = connection(ConnName, Sql),
    track_sql_tables(Sql),
    Start = erlang:monotonic_time(microsecond),
    Res = lyn_sqlite_port:query(Pid, Sql, Bindings),
    Dur = erlang:monotonic_time(microsecond) - Start,
    may_begin(ConnName, Pid, Sql),
    lyn_profiler:record_sql(ConnName, Sql, Bindings, Dur, case Res of {ok, #{rows := Rs}} -> length(Rs); _ -> 0 end),
    case Res of
        {ok, #{rows := Rows}} ->
            %% (INSERT ... RETURNING)
            notify_write_tables(ConnName, Sql),
            Rows;
        {error, {Code, Msg}} -> error({sql_error, Code, Msg, Sql})
    end.

query_one(Sql) -> query_one(Sql, []).
query_one(Sql, Bindings) ->
    case query(Sql, Bindings) of
        [First | _] -> First;
        [] -> undefined
    end.

%% For Studio's SQL Runner: one statement that only reads (SQLite refuses it when it writes, whatever it looks like).
%% Keeps `Keep` rows, counts the others, and stops after `Ms`.
-spec read(iodata(), non_neg_integer(), pos_integer()) -> #{rows := [map()], count := non_neg_integer()}.
read(Sql, Keep, Ms) -> read(default, Sql, Keep, Ms).

-spec read(term(), iodata(), non_neg_integer(), pos_integer()) -> #{rows := [map()], count := non_neg_integer()}.
read(ConnName, Sql0, Keep, Ms) ->
    Sql = to_bin(Sql0),
    Pid = connection(ConnName, Sql),
    Res = lyn_sqlite_port:read(Pid, Sql, Keep, Ms),
    may_begin(ConnName, Pid, Sql),
    case Res of
        {ok, #{rows := Rows, changes := Count}} -> #{rows => Rows, count => Count};
        {error, {Code, Msg}} -> error({sql_error, Code, Msg, Sql})
    end.

execute(Sql) -> execute(Sql, []).
execute(Sql, Bindings) -> execute(default, Sql, Bindings).
execute(ConnName, Sql0, Bindings) ->
    Sql = to_bin(Sql0),
    Pid = connection(ConnName, Sql),
    Start = erlang:monotonic_time(microsecond),
    Res = lyn_sqlite_port:query(Pid, Sql, Bindings),
    Dur = erlang:monotonic_time(microsecond) - Start,
    may_begin(ConnName, Pid, Sql),
    lyn_profiler:record_sql(ConnName, Sql, Bindings, Dur, case Res of {ok, #{changes := Ch}} -> Ch; _ -> 0 end),
    case Res of
        {ok, #{changes := Changes, last_insert_rowid := LastId}} ->
            notify_write_tables(ConnName, Sql),
            #{changes => Changes, last_insert_rowid => LastId};
        {error, {Code, Msg}} ->
            error({sql_error, Code, Msg, Sql})
    end.

insert_get_id(Sql, Bindings) ->
    #{last_insert_rowid := Id} = execute(Sql, Bindings),
    Id.

exec_raw(Sql) -> exec_raw(default, Sql).
exec_raw(ConnName, Sql0) ->
    Sql = to_bin(Sql0),
    Pid = connection(ConnName, Sql),
    Res = lyn_sqlite_port:exec_raw(Pid, Sql),
    may_begin(ConnName, Pid, Sql),
    case Res of
        {ok, _} ->
            notify_write_tables(ConnName, Sql),
            ok;
        {error, {Code, Msg}} ->
            error({sql_error, Code, Msg, Sql})
    end.

%% Nested transactions with SAVEPOINT + after_commit hooks!
transaction(Fun) -> transaction(default, Fun).
transaction(ConnName, Fun) when is_function(Fun, 0) ->
    Pid = connection(ConnName),
    case lyn_state:get_req({tx_depth, ConnName}, 0) of
        0 ->
            case lyn_sqlite_port:begin_tx(Pid, <<"BEGIN IMMEDIATE">>) of
                {ok, _} -> ok;
                {error, Err} -> error({tx_begin_failed, Err})
            end,
            lyn_state:put_req({tx_pid, ConnName}, Pid),
            lyn_state:put_req({tx_depth, ConnName}, 1),
            lyn_state:put_req({tx_hooks, ConnName}, []),
            lyn_state:put_req(tx_open, [ConnName | lyn_state:get_req(tx_open, [])]),
            {Result, Hooks} = try
                R = Fun(),
                done(lyn_sqlite_port:finish_tx(Pid, <<"COMMIT">>), <<"COMMIT">>),
                {R, lists:reverse(lyn_state:get_req({tx_hooks, ConnName}, []))}
            catch
                Class:Reason:Stack ->
                    %% (whatever comes of it: what the caller has to know is the first error)
                    _ = lyn_sqlite_port:finish_tx(Pid, <<"ROLLBACK">>),
                    erlang:raise(Class, Reason, Stack)
            after
                lists:foreach(fun lyn_state:delete_req/1, [{tx_pid, ConnName}, {tx_depth, ConnName}, {tx_hooks, ConnName}]),
                lyn_state:put_req(tx_open, lists:delete(ConnName, lyn_state:get_req(tx_open, [])))
            end,
            lists:foreach(fun(H) -> H() end, Hooks),
            Result;
        N ->
            Sp = <<"sp_", (integer_to_binary(N))/binary>>,
            Save = <<"SAVEPOINT ", Sp/binary>>,
            done(lyn_sqlite_port:exec_raw(Pid, Save), Save),
            Before = lyn_state:get_req({tx_hooks, ConnName}, []),
            lyn_state:put_req({tx_depth, ConnName}, N + 1),
            try
                Result = Fun(),
                Release = <<"RELEASE ", Save/binary>>,
                done(lyn_sqlite_port:exec_raw(Pid, Release), Release),
                Result
            catch
                Class:Reason:Stack ->
                    _ = lyn_sqlite_port:exec_raw(Pid, <<"ROLLBACK TO ", Save/binary>>),
                    _ = lyn_sqlite_port:exec_raw(Pid, <<"RELEASE ", Save/binary>>),
                    %% (what was to happen after the part that is taken back doesn't)
                    lyn_state:put_req({tx_hooks, ConnName}, Before),
                    erlang:raise(Class, Reason, Stack)
            after
                lyn_state:put_req({tx_depth, ConnName}, N)
            end
    end.

done({ok, _}, _) -> ok;
done({error, {Code, Msg}}, Sql) -> error({sql_error, Code, Msg, Sql}).

%% Runs when the transaction that was begun last is done, and never when it is taken back; at once without one
after_commit(Fun) ->
    case lyn_state:get_req(tx_open, []) of
        [Conn | _] -> after_commit(Conn, Fun);
        [] -> after_commit(default, Fun)
    end.

%% ...of the transaction on this connection
after_commit(ConnName, Fun) when is_function(Fun, 0) ->
    case lyn_state:get_req({tx_depth, ConnName}, 0) of
        0 ->
            Fun(),
            ok;
        _ ->
            Hooks = lyn_state:get_req({tx_hooks, ConnName}, []),
            lyn_state:put_req({tx_hooks, ConnName}, [Fun | Hooks]),
            ok
    end.

%% After a statement that may have begun or ended a transaction in SQL: is this process in one? Then the connection is
%% kept for the rest of it, as in transaction/2.
may_begin(ConnName, Pid, Sql) ->
    Words = case lyn_state:get_req({tx_pid, ConnName}) of
        undefined -> <<"\\b(?:BEGIN|SAVEPOINT)\\b">>;
        _ -> <<"\\b(?:COMMIT|END|ROLLBACK|RELEASE)\\b">>
    end,
    case lyn_state:get_req({tx_depth, ConnName}, 0) =:= 0 andalso re:run(Sql, Words, [caseless, {capture, none}]) of
        match ->
            case lyn_sqlite_port:holds(Pid) of
                {ok, true} ->
                    lyn_state:put_req({tx_pid, ConnName}, Pid),
                    lyn_state:put_req(may_have_begun, lists:usort([ConnName | lyn_state:get_req(may_have_begun, [])]));
                {ok, false} -> lyn_state:delete_req({tx_pid, ConnName});
                %% (gone: the next statement says so)
                {error, _} -> ended_in_sql(ConnName, Sql)
            end;
        _ -> ok
    end.

%% The connections on which this process began a transaction in SQL (`BEGIN`) and never ended it. It is taken back:
%% nobody else could write until this process ends, and then all of it would be gone. For the end of a request, a job, a
%% task and a statement of Studio's SQL Runner.
-spec left_open() -> [term()].
left_open() ->
    Names = lyn_state:get_req(may_have_begun, []),
    lyn_state:delete_req(may_have_begun),
    [Name || Name <- Names, Pid <- [lyn_state:get_req({tx_pid, Name})], is_pid(Pid), lyn_state:get_req({tx_depth, Name}, 0) =:= 0,
             lyn_state:delete_req({tx_pid, Name}) =:= ok, not is_process_alive(Pid) orelse lyn_sqlite_port:leave_open(Pid)].

%% What Fun gives; an error when it leaves such a transaction open
ended(Fun) ->
    Result = try Fun() catch Class:Reason:Stack -> _ = left_open(), erlang:raise(Class, Reason, Stack) end,
    case left_open() of
        [] -> Result;
        _ -> error({sql_error, 1, <<"A transaction was begun (BEGIN) and never ended: it was taken back. lyn_db:transaction/1 ends its own.">>, <<"BEGIN">>})
    end.

tables() -> tables(default).
tables(ConnName) ->
    Rows = query(ConnName, <<"SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name">>, []),
    [maps:get(<<"name">>, R) || R <- Rows].

columns(Table) -> columns(default, Table).
columns(ConnName, Table0) ->
    Table = safe_ident(Table0),
    query(ConnName, <<"PRAGMA table_info(\"", Table/binary, "\")">>, []).

track_sql_tables(Sql) ->
    [lyn_live:record_read(<<"table:", T/binary>>) || T <- lyn_sql_columns:tables(Sql, read)],
    ok.

notify_write_tables(ConnName, Sql) ->
    case lyn_sql_columns:tables(Sql, write) of
        [] -> ok;
        Tables ->
            after_commit(ConnName, fun() ->
                lists:foreach(fun(T) -> lyn_live:publish(<<"table:", T/binary>>, #{<<"table">> => T}) end, Tables)
            end)
    end.

safe_ident(Name) ->
    re:replace(to_bin(Name), <<"[^A-Za-z0-9_]">>, <<>>, [global, {return, binary}]).

%% A connection's name as Studio shows it
to_text(Name) when is_binary(Name) -> lyn_json:sanitize_utf8(Name);
to_text(Name) when is_atom(Name) -> atom_to_binary(Name, utf8);
to_text(Name) -> unicode:characters_to_binary(io_lib:format("~0tp", [Name])).

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
