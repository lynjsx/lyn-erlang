-module(lyn_cache).
-behaviour(gen_server).

%% Multi-driver Cache (`ets`, `file`, and pure-Erlang TCP `redis` RESP store):
%%   get/1, get/2, put/2, put/3, remember/3, forget/1, flush/0, increment/2, use_driver/1.

-include("lyn.hrl").

-export([
    start_link/0,
    use_driver/1,
    get/1, get/2,
    put/2, put/3,
    remember/3,
    forget/1,
    flush/0,
    try_forget/1, try_flush/0,
    increment/1, increment/2,
    store/0, entries/1,
    init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2
]).

-define(TAB, lyn_cache_tab).
-define(COUNTER_TTL, 3600).
%% (of 5 ms each)
-define(LOCK_TRIES, 400).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

use_driver(DriverSpec) ->
    lyn_state:put_global(cache, driver, DriverSpec),
    ok.

current_driver() ->
    case lyn_state:get_global(cache, driver) of
        undefined ->
            case lyn_project:current() of
                #{config := #lyn_config{cache_driver = <<"file">>, cache_file_dir = Dir} = Cfg} ->
                    {file, unicode:characters_to_list(lyn_config:resolve_path(Cfg, Dir))};
                #{config := #lyn_config{cache_driver = <<"redis">>, redis_url = Url}} when Url =/= undefined ->
                    {redis, Url};
                _ ->
                    ets
            end;
        D -> D
    end.

get(Key) -> ?MODULE:get(Key, undefined).
get(Key0, Default) ->
    Key = to_bin(Key0),
    case current_driver() of
        ets -> ets_get(Key, Default);
        {file, Dir} -> file_get(Dir, Key, Default);
        {redis, Url} -> redis_get(Url, Key, Default)
    end.

put(Key, Val) -> ?MODULE:put(Key, Val, 3600).
put(Key0, Val, TtlSec) ->
    Key = to_bin(Key0),
    case current_driver() of
        ets -> ets_put(Key, Val, TtlSec);
        {file, Dir} -> file_put(Dir, Key, Val, TtlSec);
        {redis, Url} -> redis_put(Url, Key, Val, TtlSec)
    end.

remember(Key0, TtlSec, ComputeFun) when is_function(ComputeFun, 0) ->
    Key = to_bin(Key0),
    Sentinel = '$lyn_cache_miss',
    case ?MODULE:get(Key, Sentinel) of
        Sentinel ->
            Val = ComputeFun(),
            ?MODULE:put(Key, Val, TtlSec),
            Val;
        Cached ->
            Cached
    end.

forget(Key0) ->
    Key = to_bin(Key0),
    case current_driver() of
        ets -> ensure_tab(), ets:delete(?TAB, Key), ok;
        {file, Dir} -> _ = file:delete(cache_file_path(Dir, Key)), ok;
        {redis, Url} -> _ = redis_cmd(Url, [<<"DEL">>, Key]), ok
    end.

flush() ->
    case current_driver() of
        ets -> ensure_tab(), ets:delete_all_objects(?TAB), ok;
        {file, Dir} ->
            lists:foreach(fun file:delete/1, filelib:wildcard(filename:join(Dir, "*.cache"))),
            ok;
        {redis, Url} -> _ = redis_cmd(Url, [<<"FLUSHDB">>]), ok
    end.

%% The same for Studio, which says when the store can't be reached. (To an app a cache that is down is an empty one.)
-spec try_forget(binary()) -> ok | {error, term()}.
try_forget(Key) -> tried([<<"DEL">>, Key], fun() -> forget(Key) end).

-spec try_flush() -> ok | {error, term()}.
try_flush() -> tried([<<"FLUSHDB">>], fun flush/0).

tried(Command, Otherwise) ->
    case current_driver() of
        {redis, Url} -> case redis_cmd(Url, Command) of {ok, _} -> ok; {error, _} = Err -> Err end;
        _ -> Otherwise()
    end.

%% Counts in one step, whoever else counts at the same time. A counter that isn't there yet, or isn't a number, starts at 0
%% and is kept for an hour; one that is there keeps the time it has.
increment(Key) -> increment(Key, 1).
increment(Key0, Delta) ->
    Key = to_bin(Key0),
    case current_driver() of
        ets -> ets_increment(Key, Delta);
        {file, Dir} -> file_increment(Dir, Key, Delta);
        {redis, Url} -> redis_increment(Url, Key, Delta)
    end.

%% For Studio: the store's name, and its keys (never the values: they may be what one visitor saw)
store() ->
    case current_driver() of
        ets -> <<"EtsStore">>;
        {file, _} -> <<"FileStore">>;
        {redis, _} -> <<"RedisStore">>
    end.

%% `{ok, [#{key, bytes, expiresAt}]}` (at most Limit), `unlisted` for a store that can't list its keys (Redis), or
%% `{error, Why}` when that can't be reached
entries(Limit) ->
    Now = erlang:system_time(second),
    Live = fun(Exp) -> Exp =:= infinity orelse Now =< Exp end,
    At = fun(infinity) -> null; (E) -> E end,
    case current_driver() of
        ets ->
            ensure_tab(),
            All = [#{<<"key">> => K, <<"bytes">> => byte_size(term_to_binary(V)), <<"expiresAt">> => At(Exp)}
                   || {K, V, Exp} <- ets:tab2list(?TAB), Live(Exp)],
            {ok, lists:sublist(lists:sort(fun(A, B) -> maps:get(<<"key">>, A) =< maps:get(<<"key">>, B) end, All), Limit)};
        {file, Dir} ->
            All = lists:filtermap(fun(F) ->
                case file:read_file(F) of
                    {ok, Bin} ->
                        try binary_to_term(Bin, [safe]) of
                            {Exp, _, K} when is_binary(K) ->
                                case Live(Exp) of
                                    true -> {true, #{<<"key">> => K, <<"bytes">> => byte_size(Bin), <<"expiresAt">> => At(Exp)}};
                                    false -> false
                                end;
                            _ -> false
                        catch _:_ -> false
                        end;
                    _ -> false
                end
            end, filelib:wildcard(filename:join(Dir, "*.cache"))),
            {ok, lists:sublist(lists:sort(fun(A, B) -> maps:get(<<"key">>, A) =< maps:get(<<"key">>, B) end, All), Limit)};
        {redis, Url} ->
            case redis_cmd(Url, [<<"PING">>]) of
                {ok, _} -> unlisted;
                {error, _} = Err -> Err
            end
    end.

%% ETS driver
ets_get(Key, Default) ->
    ensure_tab(),
    Now = erlang:system_time(second),
    case ets:lookup(?TAB, Key) of
        [{_, Val, Exp}] when Exp =:= infinity orelse Now =< Exp -> Val;
        [{_, _, _}] -> ets:delete(?TAB, Key), Default;
        [] -> Default
    end.

ets_put(Key, Val, TtlSec) ->
    ensure_tab(),
    Exp = case TtlSec of
        infinity -> infinity;
        N when is_integer(N) -> erlang:system_time(second) + N
    end,
    ets:insert(?TAB, {Key, Val, Exp}),
    ok.

ets_increment(Key, Delta) ->
    ensure_tab(),
    Now = erlang:system_time(second),
    case ets:lookup(?TAB, Key) of
        [{_, N, Exp}] when is_integer(N), Exp =:= infinity orelse Now =< Exp ->
            %% (gone, or something else, since it was looked at: again)
            try ets:update_counter(?TAB, Key, {2, Delta}) catch error:badarg -> ets_increment(Key, Delta) end;
        Old ->
            [ets:delete_object(?TAB, O) || O <- Old],
            case ets:insert_new(?TAB, {Key, Delta, Now + ?COUNTER_TTL}) of
                true -> Delta;
                false -> ets_increment(Key, Delta)
            end
    end.

%% File driver
cache_file_path(Dir, Key) ->
    Hash = hex(crypto:hash(sha256, Key)),
    filename:join(Dir, binary_to_list(Hash) ++ ".cache").

file_get(Dir, Key, Default) ->
    case file_entry(cache_file_path(Dir, Key)) of
        {_, Val} -> Val;
        none -> Default
    end.

%% {When it runs out, Value}, or `none`
file_entry(Path) ->
    case file:read_file(Path) of
        {ok, Bin} ->
            try
                {Exp, Val} = case binary_to_term(Bin, [safe]) of
                    {E, V, _Key} -> {E, V};
                    {E, V} -> {E, V}
                end,
                case Exp =:= infinity orelse erlang:system_time(second) =< Exp of
                    true -> {Exp, Val};
                    false -> _ = file:delete(Path), none
                end
            catch
                _:_ -> none
            end;
        _ -> none
    end.

file_put(Dir, Key, Val, TtlSec) ->
    file_write(Dir, Key, Val, case TtlSec of infinity -> infinity; N -> erlang:system_time(second) + N end).

%% One process of this Erlang counts at a time (this server), and one Erlang of those that share the folder (a lock file)
file_increment(Dir, Key, Delta) ->
    case whereis(?MODULE) of
        Pid when is_pid(Pid), Pid =/= self() ->
            case gen_server:call(Pid, {increment, Dir, Key, Delta}, 15000) of
                {failed, Why} -> error(Why);
                N -> N
            end;
        _ -> file_count(Dir, Key, Delta)
    end.

file_count(Dir, Key, Delta) ->
    Path = cache_file_path(Dir, Key),
    ok = filelib:ensure_dir(Path),
    Lock = Path ++ ".lock",
    Held = file_lock(Lock, ?LOCK_TRIES),
    try
        {N, Exp} = case file_entry(Path) of
            {E, V} when is_integer(V) -> {V + Delta, E};
            _ -> {Delta, erlang:system_time(second) + ?COUNTER_TTL}
        end,
        ok = file_write(Dir, Key, N, Exp),
        N
    after
        Held andalso file:delete(Lock)
    end.

%% (one that is still there after so long belongs to a process that ended before it could give it back)
file_lock(Lock, 0) -> _ = file:delete(Lock), file_lock(Lock, 1);
file_lock(Lock, Left) ->
    case file:open(Lock, [write, exclusive, raw]) of
        {ok, Fd} -> ok = file:close(Fd), true;
        {error, eexist} -> timer:sleep(5), file_lock(Lock, Left - 1);
        %% (writing the counter says what is wrong with the folder)
        {error, _} -> false
    end.

file_write(Dir, Key, Val, Exp) ->
    Path = cache_file_path(Dir, Key),
    ok = filelib:ensure_dir(Path),
    %% (the key too, so that Studio can list the keys)
    Bin = term_to_binary({Exp, Val, Key}),
    Tmp = Path ++ ".tmp." ++ integer_to_list(erlang:unique_integer([positive])),
    ok = file:write_file(Tmp, Bin),
    ok = file:rename(Tmp, Path),
    ok.

%% Pure-Erlang TCP Redis RESP client
redis_get(Url, Key, Default) ->
    case redis_cmd(Url, [<<"GET">>, Key]) of
        {ok, undefined} -> Default;
        {ok, Bin} ->
            case lyn_json:decode_safe(Bin) of
                {ok, Val} -> Val;
                _ -> Bin
            end;
        _ -> Default
    end.

redis_put(Url, Key, Val, TtlSec) ->
    Payload = lyn_json:encode(Val),
    Cmd = case TtlSec of
        infinity -> [<<"SET">>, Key, Payload];
        N -> [<<"SET">>, Key, Payload, <<"EX">>, integer_to_binary(max(1, N))]
    end,
    _ = redis_cmd(Url, Cmd),
    ok.

redis_increment(Url, Key, Delta) ->
    Counted = redis(Url, fun(Ask) ->
        _ = Ask([<<"SET">>, Key, <<"0">>, <<"EX">>, integer_to_binary(?COUNTER_TTL), <<"NX">>]),
        case Ask([<<"INCRBY">>, Key, integer_to_binary(Delta)]) of
            {error, <<"ERR value is not an integer", _/binary>>} ->
                _ = Ask([<<"SET">>, Key, integer_to_binary(Delta), <<"EX">>, integer_to_binary(?COUNTER_TTL)]),
                {ok, Delta};
            Answer -> Answer
        end
    end),
    case Counted of
        {ok, N} when is_integer(N) -> N;
        %% (a cache that is down is an empty one)
        _ -> Delta
    end.

redis_cmd(Url, Args) -> redis(Url, fun(Ask) -> Ask(Args) end).

%% Gives Fun what asks this server one thing after another
redis(Url, Fun) ->
    case redis_address(to_bin(Url)) of
        error ->
            %% (the app only sees an empty cache: said once, on its terminal)
            Why0 = <<"Not a Redis address: ", (to_bin(Url))/binary, " (redis://user:password@host:6379/0, where the last number is the database)">>,
            lyn_config:notice(lyn_mask:secrets(Why0)),
            {error, Why0};
        #{login := Login, host := Host, port := Port, database := Db} = Address ->
            case redis_connect(Address) of
                {ok, Conn} ->
                    Ask = fun(Args) -> redis_ask(Conn, Args) end,
                    try
                        %% (a server without a password says so, and answers the command all the same)
                        _ = Login =:= [] orelse Ask([<<"AUTH">> | Login]),
                        %% (never the command on another database than the one that was named)
                        case Db =:= <<"0">> orelse Ask([<<"SELECT">>, Db]) of
                            {error, _} = No -> No;
                            _ -> Fun(Ask)
                        end
                    after
                        redis_close(Conn)
                    end;
                {error, Why} ->
                    {error, iolist_to_binary(io_lib:format("Redis at ~ts:~p can't be reached: ~0tp", [Host, Port, Why]))}
            end
    end.

redis_connect(#{host := Host, port := Port, tls := none}) ->
    case gen_tcp:connect(Host, Port, [binary, {active, false}], 3000) of
        {ok, Sock} -> {ok, {gen_tcp, Sock}};
        Err -> Err
    end;
%% The server's certificate is checked against its name
redis_connect(#{host := Host, port := Port, tls := Options}) ->
    {ok, _} = application:ensure_all_started(ssl),
    try ssl:connect(Host, Port, [binary, {active, false} | lyn_outbound:tls_options(Host, Options)], 5000) of
        {ok, Sock} -> {ok, {ssl, Sock}};
        {error, _} = Err -> Err
    catch _:Why -> {error, Why}
    end.

redis_close({Mod, Sock}) -> Mod:close(Sock).

redis_ask({Mod, Sock} = Conn, Args) ->
    case Mod:send(Sock, encode_resp(Args)) of
        ok -> read_resp(Conn);
        Err -> Err
    end.

%% `redis://[[user]:password@]host[:port][/database]`, `rediss://` with TLS: up to the last `@`, as a password may have
%% one, or a `/`
redis_address(Url) ->
    {match, [Scheme, Rest]} = re:run(Url, <<"^(?:(redis|rediss)://)?(.*)">>, [caseless, dotall, {capture, all_but_first, binary}]),
    {Login, Place} = case binary:matches(Rest, <<"@">>) of
        [] -> {[], Rest};
        Ats ->
            {At, 1} = lists:last(Ats),
            <<Who:At/binary, "@", P/binary>> = Rest,
            {case binary:split(Who, <<":">>) of
                 [<<>>, Password] -> [lyn_bytes:percent_decode(Password)];
                 [User, Password] -> [lyn_bytes:percent_decode(User), lyn_bytes:percent_decode(Password)];
                 [Password] -> [lyn_bytes:percent_decode(Password)]
             end, P}
    end,
    case re:run(Place, <<"^(?:\\[([0-9A-Fa-f:.]+)\\]|([^/?#:\\s]+))(?::(\\d{1,5}))?(?:/(\\d{0,9}))?(?:\\?([^#]*))?(?:#.*)?\\z">>, [{capture, all_but_first, binary}]) of
        {match, [Six, Name | More]} ->
            [Port, Db, Query | _] = More ++ [<<>>, <<>>, <<>>],
            #{login => Login, host => binary_to_list(<<Six/binary, Name/binary>>), port => case Port of <<>> -> 6379; _ -> binary_to_integer(Port) end,
              database => case Db of <<>> -> <<"0">>; _ -> integer_to_binary(binary_to_integer(Db)) end,
              tls => case lyn_bytes:lowercase(Scheme) of <<"rediss">> -> authority(Query); _ -> none end};
        nomatch -> error
    end.

%% `?cacertfile=/path/ca.pem`: the authority that signed the server's certificate, when the system doesn't know it
authority(Query) ->
    case [V || <<"cacertfile=", V/binary>> <- binary:split(Query, <<"&">>, [global])] of
        [File | _] -> #{cacertfile => lyn_bytes:percent_decode(File)};
        [] -> #{}
    end.

encode_resp(Args) ->
    Count = integer_to_binary(length(Args)),
    Body = [[<<"$">>, integer_to_binary(byte_size(A)), <<"\r\n">>, A, <<"\r\n">>] || A <- Args],
    iolist_to_binary([<<"*">>, Count, <<"\r\n">>, Body]).

%% One answer, however many pieces it comes in
read_resp(Conn) -> read_resp(Conn, <<>>).

read_resp(Conn, Buf) ->
    case binary:split(Buf, <<"\r\n">>) of
        [_] -> read_more(Conn, Buf);
        [<<"$-1">>, _] -> {ok, undefined};
        [<<"$", LenBin/binary>>, Data] ->
            case string:to_integer(LenBin) of
                {Len, <<>>} when Len >= 0, byte_size(Data) >= Len -> {ok, binary:part(Data, 0, Len)};
                {Len, <<>>} when Len >= 0 -> read_more(Conn, Buf);
                _ -> {error, malformed}
            end;
        [<<"+", Text/binary>>, _] -> {ok, Text};
        [<<":", Number/binary>>, _] -> {ok, binary_to_integer(Number)};
        [<<"-", Why/binary>>, _] -> {error, Why};
        _ -> {error, malformed}
    end.

read_more({Mod, Sock} = Conn, Buf) ->
    case Mod:recv(Sock, 0, 3000) of
        {ok, More} -> read_resp(Conn, <<Buf/binary, More/binary>>);
        Err -> Err
    end.

init([]) ->
    ensure_tab(),
    erlang:send_after(60000, self(), sweep),
    {ok, #{}}.

handle_call({increment, Dir, Key, Delta}, _From, State) ->
    %% (a folder that can't be written is the caller's error, not the end of this server)
    {reply, try file_count(Dir, Key, Delta) catch _:Why -> {failed, Why} end, State};
handle_call(_Req, _From, State) -> {reply, ok, State}.
handle_cast(_Msg, State) -> {noreply, State}.
handle_info(sweep, State) ->
    Now = erlang:system_time(second),
    ets:foldl(
        fun({K, _, Exp}, _) when is_integer(Exp), Exp < Now -> ets:delete(?TAB, K);
           (_, _) -> ok
        end,
        ok,
        ?TAB
    ),
    erlang:send_after(60000, self(), sweep),
    {noreply, State}.
terminate(_, _) -> ok.

ensure_tab() ->
    case ets:whereis(?TAB) of
        undefined ->
            try ets:new(?TAB, [named_table, public, set, {read_concurrency, true}, {write_concurrency, true}]) catch error:badarg -> ok end;
        _ -> ok
    end.

hex(Bin) -> <<<<(hc(X bsr 4)), (hc(X band 15))>> || <<X>> <= Bin>>.
hc(N) when N < 10 -> $0 + N;
hc(N) -> $a + (N - 10).

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
