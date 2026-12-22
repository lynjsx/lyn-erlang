-module(lyn_sqlite_port).
-behaviour(gen_server).

%% Zero-dependency SQLite 3 Port Driver GenServer speaking 4-byte length-prefixed
%% binary frames (`{packet, 4}`) to `priv/lyn_sqlite_port`.
%% Serializes transactions per owner process and rolls back automatically on crash.
%%
%% How long a query may run is decided in that program, which stops it (`query_ms` in start_link/1, 30 seconds unless
%% set). This process always waits for the answer: if it gave up first, the late one would answer the next query,
%% and one visitor would get another one's rows.

-export([
    start_link/1, start/1,
    exec_raw/2,
    query/2, query/3,
    read/4,
    begin_tx/2,
    finish_tx/2,
    close/1,
    init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2
]).

-define(OP_OPEN, 1).
-define(OP_EXEC_RAW, 2).
-define(OP_QUERY, 3).
-define(OP_CLOSE, 4).
-define(OP_READ, 5).

-define(TYPE_NULL, 0).
-define(TYPE_INT, 1).
-define(TYPE_FLOAT, 2).
-define(TYPE_TEXT, 3).
-define(TYPE_BLOB, 4).

-define(MAX_WAIT, 30000).
-define(QUERY_MS, 30000).

start_link(Opts) when is_map(Opts) ->
    gen_server:start_link(?MODULE, Opts, []).

%% The same, but not linked to the caller
start(Opts) when is_map(Opts) ->
    gen_server:start(?MODULE, Opts, []).

exec_raw(Pid, Sql) ->
    gen_server:call(Pid, {{exec_raw, to_bin(Sql)}, self()}, infinity).

query(Pid, Sql) ->
    query(Pid, Sql, []).

%% The values are encoded here, in the caller: one that SQLite has no type for is this caller's mistake, and mustn't
%% stop the connection that everyone uses
query(Pid, Sql, Bindings) ->
    Values = [encode_binding(B) || B <- Bindings],
    gen_server:call(Pid, {{query, to_bin(Sql), length(Values), Values}, self()}, infinity).

%% One statement that only reads: SQLite refuses it if it writes. The first `Keep` rows, how many there are in all
%% (`changes`), and an error when it runs longer than `Ms`.
read(Pid, Sql, Keep, Ms) ->
    gen_server:call(Pid, {{read, to_bin(Sql), Keep, Ms}, self()}, infinity).

begin_tx(Pid, Sql) ->
    gen_server:call(Pid, {{begin_tx, to_bin(Sql)}, self()}, infinity).

finish_tx(Pid, Sql) ->
    gen_server:call(Pid, {{finish_tx, to_bin(Sql)}, self()}, infinity).

close(Pid) ->
    case is_process_alive(Pid) of
        true ->
            try gen_server:call(Pid, close, 5000) catch exit:_ -> ok end;
        false ->
            ok
    end.

init(Opts) ->
    Path = to_bin(maps:get(path, Opts, <<":memory:">>)),
    Wal = case maps:get(wal, Opts, Path =/= <<":memory:">>) of true -> 1; false -> 0 end,
    case Path of
        <<":memory:">> -> ok;
        %% (a folder that can't be made is an error when the file is opened)
        _ -> _ = filelib:ensure_dir(unicode:characters_to_list(Path)), ok
    end,
    Bin = port_binary(),
    Port = open_port({spawn_executable, Bin}, [binary, {packet, 4}, exit_status, use_stdio]),
    Frame = <<?OP_OPEN, (byte_size(Path)):32/big-unsigned, Path/binary, Wal:8>>,
    case send_and_recv(Port, Frame) of
        {ok, _} ->
            _ = send_and_recv(Port, raw_frame(<<"PRAGMA foreign_keys = ON;">>)),
            {ok, #{port => Port, path => Path, owner => undefined, waiting => queue:new(), query_ms => maps:get(query_ms, Opts, ?QUERY_MS)}};
        {error, Reason} ->
            safe_close_port(Port),
            {stop, Reason}
    end.

handle_call(close, _From, #{port := Port} = State) ->
    _ = send_and_recv(Port, <<?OP_CLOSE>>),
    safe_close_port(Port),
    {stop, normal, ok, State};
handle_call({Request, CallerPid}, From, #{owner := Owner} = State) ->
    case may_run(Owner, CallerPid) of
        true ->
            {Reply, State1} = run_op(Request, CallerPid, State),
            gen_server:reply(From, Reply),
            {noreply, drain_waiting(State1)};
        false ->
            Ref = make_ref(),
            Timer = erlang:send_after(?MAX_WAIT, self(), {waited_too_long, Ref}),
            Q1 = queue:in({Ref, Timer, Request, CallerPid, From}, maps:get(waiting, State)),
            {noreply, State#{waiting => Q1}}
    end.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({'DOWN', MonRef, process, Pid, _Reason}, #{owner := {Pid, MonRef}, port := Port} = State) ->
    _ = send_and_recv(Port, raw_frame(<<"ROLLBACK">>)),
    {noreply, drain_waiting(State#{owner => undefined})};
handle_info({waited_too_long, Ref}, #{waiting := Q} = State) ->
    {Late, Keep} = lists:partition(fun(Item) -> element(1, Item) =:= Ref end, queue:to_list(Q)),
    lists:foreach(
        fun({_, _, _, _, From}) ->
            gen_server:reply(From, {error, {-1, <<"Timed out waiting for transaction lock">>}})
        end,
        Late
    ),
    {noreply, State#{waiting => queue:from_list(Keep)}};
handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, #{port := Port}) ->
    safe_close_port(Port),
    ok.

may_run(undefined, _Pid) -> true;
may_run({OwnerPid, _Mon}, Pid) -> OwnerPid =:= Pid.

drain_waiting(#{owner := undefined, waiting := Q} = State) ->
    case queue:out(Q) of
        {empty, _} ->
            State;
        {{value, {_Ref, Timer, Request, CallerPid, From}}, Q1} ->
            _ = erlang:cancel_timer(Timer),
            {Reply, State1} = run_op(Request, CallerPid, State#{waiting => Q1}),
            gen_server:reply(From, Reply),
            drain_waiting(State1)
    end;
drain_waiting(State) ->
    State.

run_op({exec_raw, Sql}, _Pid, #{port := Port} = State) ->
    {send_and_recv(Port, raw_frame(Sql)), State};
run_op({query, Sql, Count, Values}, _Pid, #{port := Port, query_ms := Ms} = State) ->
    Frame = iolist_to_binary([
        <<?OP_QUERY, Ms:32/big-unsigned, (byte_size(Sql)):32/big-unsigned>>,
        Sql,
        <<Count:32/big-unsigned>>,
        Values
    ]),
    {send_and_recv(Port, Frame), State};
run_op({read, Sql, Keep, Ms}, _Pid, #{port := Port} = State) ->
    {send_and_recv(Port, <<?OP_READ, Keep:32/big-unsigned, Ms:32/big-unsigned, (byte_size(Sql)):32/big-unsigned, Sql/binary>>), State};
run_op({begin_tx, Sql}, Pid, #{port := Port, owner := undefined} = State) ->
    case send_and_recv(Port, raw_frame(Sql)) of
        {ok, _} = Ok ->
            Mon = monitor(process, Pid),
            {Ok, State#{owner => {Pid, Mon}}};
        Err ->
            {Err, State}
    end;
run_op({begin_tx, _Sql}, _Pid, State) ->
    {{error, {1, <<"Transaction already open">>}}, State};
run_op({finish_tx, Sql}, _Pid, #{port := Port, owner := Owner} = State) ->
    Reply = send_and_recv(Port, raw_frame(Sql)),
    ShouldRelease = Owner =/= undefined andalso (element(1, Reply) =:= ok orelse Sql =/= <<"COMMIT">>),
    case ShouldRelease of
        true ->
            {_, Mon} = Owner,
            demonitor(Mon, [flush]),
            {Reply, State#{owner => undefined}};
        false ->
            {Reply, State}
    end.

raw_frame(Sql) ->
    <<?OP_EXEC_RAW, (byte_size(Sql)):32/big-unsigned, Sql/binary>>.

send_and_recv(Port, Frame) ->
    port_command(Port, Frame),
    receive
        {Port, {data, Resp}} ->
            decode_response(Resp);
        {Port, {exit_status, Status}} ->
            {error, {Status, iolist_to_binary(io_lib:format("SQLite port exited with status ~p", [Status]))}}
    end.

encode_binding(undefined) -> <<?TYPE_NULL>>;
encode_binding(nil) -> <<?TYPE_NULL>>;
encode_binding(null) -> <<?TYPE_NULL>>;
encode_binding(true) -> <<?TYPE_INT, 1:64/big-signed>>;
encode_binding(false) -> <<?TYPE_INT, 0:64/big-signed>>;
encode_binding(I) when is_integer(I), I >= -16#8000000000000000, I =< 16#7FFFFFFFFFFFFFFF -> <<?TYPE_INT, I:64/big-signed>>;
%% More than 64 bits: as text, as SQLite keeps such a number. Its last 64 bits would be another row's id.
encode_binding(I) when is_integer(I) -> encode_binding(integer_to_binary(I));
encode_binding(F) when is_float(F) -> <<?TYPE_FLOAT, F:64/big-float>>;
encode_binding({blob, B}) when is_binary(B) -> <<?TYPE_BLOB, (byte_size(B)):32/big-unsigned, B/binary>>;
encode_binding(B) when is_binary(B) -> <<?TYPE_TEXT, (byte_size(B)):32/big-unsigned, B/binary>>;
encode_binding(A) when is_atom(A) ->
    S = atom_to_binary(A, utf8),
    <<?TYPE_TEXT, (byte_size(S)):32/big-unsigned, S/binary>>;
encode_binding(L) when is_list(L) ->
    S = unicode:characters_to_binary(L),
    <<?TYPE_TEXT, (byte_size(S)):32/big-unsigned, S/binary>>.

decode_response(<<1, Code:32/big-signed, MLen:32/big-unsigned, Msg:MLen/binary, _/binary>>) ->
    {error, {Code, Msg}};
decode_response(<<0, ColCount:32/big-unsigned, Rest0/binary>>) ->
    {Cols, Rest1} = decode_strings(ColCount, Rest0, []),
    <<RowCount:32/big-unsigned, Rest2/binary>> = Rest1,
    {Rows, Rest3} = decode_rows(RowCount, Cols, Rest2, []),
    <<Changes:64/big-signed, LastId:64/big-signed, _/binary>> = Rest3,
    {ok, #{columns => Cols, rows => Rows, changes => Changes, last_insert_rowid => LastId}};
decode_response(Other) ->
    {error, {-1, iolist_to_binary(io_lib:format("Malformed SQLite response (~p bytes)", [byte_size(Other)]))}}.

decode_strings(0, Rest, Acc) -> {lists:reverse(Acc), Rest};
decode_strings(N, <<Len:32/big-unsigned, Str:Len/binary, Rest/binary>>, Acc) ->
    decode_strings(N - 1, Rest, [Str | Acc]).

decode_rows(0, _Cols, Rest, Acc) -> {lists:reverse(Acc), Rest};
decode_rows(N, Cols, Rest0, Acc) ->
    {Row, Rest1} = decode_row_cols(Cols, Rest0, #{}),
    decode_rows(N - 1, Cols, Rest1, [Row | Acc]).

decode_row_cols([], Rest, Map) -> {Map, Rest};
decode_row_cols([Col | Cols], Rest0, Map) ->
    {Val, Rest1} = decode_val(Rest0),
    decode_row_cols(Cols, Rest1, Map#{Col => Val}).

decode_val(<<?TYPE_NULL, Rest/binary>>) -> {undefined, Rest};
decode_val(<<?TYPE_INT, V:64/big-signed, Rest/binary>>) -> {V, Rest};
decode_val(<<?TYPE_FLOAT, V:64/big-float, Rest/binary>>) -> {V, Rest};
%% (Erlang has no float for infinity: SELECT 9e999. SQLite makes NULL of what isn't a number.)
decode_val(<<?TYPE_FLOAT, 0:1, _:63, Rest/binary>>) -> {<<"Infinity">>, Rest};
decode_val(<<?TYPE_FLOAT, 1:1, _:63, Rest/binary>>) -> {<<"-Infinity">>, Rest};
decode_val(<<?TYPE_TEXT, Len:32/big-unsigned, S:Len/binary, Rest/binary>>) -> {S, Rest};
decode_val(<<?TYPE_BLOB, Len:32/big-unsigned, B:Len/binary, Rest/binary>>) -> {B, Rest}.

safe_close_port(Port) ->
    try
        case erlang:port_info(Port) of
            undefined -> ok;
            _ -> port_close(Port)
        end
    catch
        _:_ -> ok
    end.

port_binary() ->
    case lyn_package:file(["priv", "lyn_sqlite_port"]) of
        {ok, Path} -> Path;
        error -> error(missing_lyn_sqlite_port_binary)
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).
