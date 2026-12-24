-module(lyn_rate_limit).
-behaviour(gen_server).

%% Sliding-window rate limiter in ETS, per IP, user, route or RPC function.
%%
%% Each key has one counter per window; the previous window counts for the part of it that still lies in the last
%% `WindowSec` seconds. Counting is one atomic step, so requests at the same moment can't slip past the limit, and a
%% key costs two small rows however high its limit is. At most ?MAX_KEYS rows are kept.

-export([
    start_link/0,
    check/3,
    visitor/1,
    reset/0,
    reset/1,
    init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2
]).

-define(TAB, lyn_rate_limit_tab).
-define(MAX_KEYS, 100000).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec check(binary(), integer(), pos_integer()) -> {ok, non_neg_integer()} | {denied, pos_integer()}.
check(Key, Max, WindowSec) ->
    ensure_tab(),
    Now = erlang:system_time(millisecond),
    Win = WindowSec * 1000,
    Bucket = Now div Win,
    Gone = (Now rem Win) / Win,
    Prev = case ets:lookup(?TAB, {Key, Bucket - 1}) of
        [{_, N, _}] -> min(N, Max);
        [] -> 0
    end,
    Row = {{Key, Bucket}, 0, (Bucket + 2) * Win},
    _ = ets:member(?TAB, {Key, Bucket}) orelse make_room(Now),
    Cur = ets:update_counter(?TAB, {Key, Bucket}, {2, 1, Max + 1, Max + 1}, Row),
    Used = Cur + ceil(Prev * (1 - Gone)),
    case Used > Max of
        true -> {denied, max(1, ceil((Win - Now rem Win) / 1000))};
        false -> {ok, Max - Used}
    end.

%% Whom an address counts as: an IPv6 visitor has a whole /64 network of them, and may use another one for each request
-spec visitor(binary()) -> binary().
visitor(Ip) ->
    case inet:parse_ipv6strict_address(binary_to_list(Ip)) of
        {ok, {0, 0, 0, 0, 0, 16#FFFF, A, B}} -> list_to_binary(inet:ntoa({A bsr 8, A band 255, B bsr 8, B band 255}));
        {ok, {0, 0, 0, 0, _, _, _, _}} -> Ip;
        {ok, {A, B, C, D, _, _, _, _}} -> <<(list_to_binary(inet:ntoa({A, B, C, D, 0, 0, 0, 0})))/binary, "/64">>;
        _ -> Ip
    end.

make_room(Now) ->
    case ets:info(?TAB, size) >= ?MAX_KEYS of
        false -> ok;
        true ->
            purge(Now),
            drop(max(0, ets:info(?TAB, size) - (?MAX_KEYS * 9) div 10))
    end.

drop(0) -> ok;
drop(N) ->
    case ets:first(?TAB) of
        '$end_of_table' -> ok;
        K -> ets:delete(?TAB, K), drop(N - 1)
    end.

purge(Now) ->
    ets:select_delete(?TAB, [{{'_', '_', '$1'}, [{'<', '$1', Now}], [true]}]).

reset() ->
    ensure_tab(),
    ets:delete_all_objects(?TAB),
    ok.

reset(Key) ->
    ensure_tab(),
    ets:match_delete(?TAB, {{Key, '_'}, '_', '_'}),
    ok.

init([]) ->
    ensure_tab(),
    erlang:send_after(60000, self(), cleanup),
    {ok, #{}}.

handle_call(_Req, _From, State) -> {reply, ok, State}.
handle_cast(_Msg, State) -> {noreply, State}.
handle_info(cleanup, State) ->
    _ = purge(erlang:system_time(millisecond)),
    erlang:send_after(60000, self(), cleanup),
    {noreply, State};
handle_info(_, State) ->
    {noreply, State}.

terminate(_Reason, _State) -> ok.

ensure_tab() ->
    case ets:whereis(?TAB) of
        undefined ->
            try ets:new(?TAB, [named_table, public, set, {write_concurrency, true}]), ok catch error:badarg -> ok end;
        _ -> ok
    end.
