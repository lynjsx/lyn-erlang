-module(lyn_state).

-export([
    init/0,
    get_global/2, get_global/3,
    put_global/3,
    delete_global/2,
    list_global/1,
    clear_global/1,
    get_req/1, get_req/2,
    put_req/2,
    delete_req/1,
    clear_req/0
]).

-define(TAB, lyn_global_state).

init() ->
    case ets:whereis(?TAB) of
        undefined ->
            try
                ets:new(?TAB, [named_table, public, set, {read_concurrency, true}, {write_concurrency, true}])
            catch
                error:badarg -> ok
            end;
        _ ->
            ok
    end,
    ok.

get_global(Ns, Key) ->
    get_global(Ns, Key, undefined).

get_global(Ns, Key, Default) ->
    init(),
    case ets:lookup(?TAB, {Ns, Key}) of
        [{_, Val}] -> Val;
        [] -> Default
    end.

put_global(Ns, Key, Val) ->
    init(),
    ets:insert(?TAB, {{Ns, Key}, Val}),
    ok.

delete_global(Ns, Key) ->
    init(),
    ets:delete(?TAB, {Ns, Key}),
    ok.

list_global(Ns) ->
    init(),
    ets:foldl(
        fun({{N, K}, V}, Acc) when N =:= Ns -> [{K, V} | Acc];
           (_, Acc) -> Acc
        end,
        [],
        ?TAB
    ).

clear_global(Ns) ->
    init(),
    lists:foreach(
        fun({K, _}) -> ets:delete(?TAB, {Ns, K}) end,
        list_global(Ns)
    ),
    ok.

%% Process-dictionary scoped per-request state (isolated per Erlang HTTP worker process!)
get_req(Key) ->
    get_req(Key, undefined).

get_req(Key, Default) ->
    case get({lyn_req_state, Key}) of
        undefined -> Default;
        Val -> Val
    end.

put_req(Key, Val) ->
    put({lyn_req_state, Key}, Val),
    ok.

delete_req(Key) ->
    erase({lyn_req_state, Key}),
    ok.

clear_req() ->
    lists:foreach(
        fun({{lyn_req_state, _} = K, _}) -> erase(K);
           (_) -> ok
        end,
        get()
    ),
    ok.
