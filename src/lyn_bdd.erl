-module(lyn_bdd).

%% Reduced Ordered Binary Decision Diagrams for exact boolean guard & branch analysis.
%% 0 is false, 1 is true, any other id is a node {Var, High, Low}.
%% Process-dictionary backed for the duration of compiling one component (reset/0).

-export([
    reset/0,
    var/1,
    f_not/1,
    f_and/2,
    f_or/2,
    ite/3,
    exists/2,
    support/1,
    reachable/1
]).

-define(MAX_NODES, 100000).
-define(KEY, lyn_bdd_state).

reset() ->
    put(?KEY, #{nodes => #{}, unique => #{}, memo => #{}, next => 2}),
    ok.

var(V) when is_integer(V) ->
    mk_node(V, 1, 0).

f_not(F) -> ite(F, 0, 1).
f_and(A, B) -> ite(A, B, 0).
f_or(A, B) -> ite(A, 1, B).

ite(1, G, _H) -> G;
ite(0, _G, H) -> H;
ite(_F, G, G) -> G;
ite(F, 1, 0) -> F;
ite(F, G, H) ->
    St = get(?KEY),
    Memo = maps:get(memo, St),
    case maps:find({F, G, H}, Memo) of
        {ok, R} ->
            R;
        error ->
            Nodes = maps:get(nodes, St),
            Vars = [element(1, maps:get(X, Nodes)) || X <- [F, G, H], X > 1],
            V = lists:min(Vars),
            Hi = ite(side(F, V, 2), side(G, V, 2), side(H, V, 2)),
            Lo = ite(side(F, V, 3), side(G, V, 3), side(H, V, 3)),
            R = mk_node(V, Hi, Lo),
            St2 = get(?KEY),
            put(?KEY, St2#{memo => maps:put({F, G, H}, R, maps:get(memo, St2))}),
            R
    end.

exists(F, _Pred) when F < 2 -> F;
exists(F, Pred) ->
    {R, _} = exists(F, Pred, #{}),
    R.

exists(F, _Pred, Memo) when F < 2 -> {F, Memo};
exists(F, Pred, Memo) ->
    case maps:find(F, Memo) of
        {ok, R} -> {R, Memo};
        error ->
            {V, Hi, Lo} = fetch(F),
            {H, Memo1} = exists(Hi, Pred, Memo),
            {L, Memo2} = exists(Lo, Pred, Memo1),
            R = case Pred(V) of
                true -> f_or(H, L);
                false -> ite(var(V), H, L)
            end,
            {R, Memo2#{F => R}}
    end.

support(F) ->
    lists:usort([V || {_, {V, _, _}} <- reachable(F)]).

reachable(F) ->
    lists:sort(maps:to_list(reach(F, #{}))).

reach(F, Seen) when F < 2 -> Seen;
reach(F, Seen) ->
    case maps:is_key(F, Seen) of
        true -> Seen;
        false ->
            {_, Hi, Lo} = N = fetch(F),
            reach(Lo, reach(Hi, Seen#{F => N}))
    end.

side(F, _V, _Idx) when F < 2 -> F;
side(F, V, Idx) ->
    N = fetch(F),
    case element(1, N) =:= V of
        true -> element(Idx, N);
        false -> F
    end.

fetch(F) ->
    maps:get(F, maps:get(nodes, get(?KEY))).

mk_node(_V, Same, Same) -> Same;
mk_node(V, Hi, Lo) ->
    St = get(?KEY),
    Key = {V, Hi, Lo},
    Unique = maps:get(unique, St),
    case maps:find(Key, Unique) of
        {ok, Id} ->
            Id;
        error ->
            Next = maps:get(next, St),
            case Next > ?MAX_NODES of
                true ->
                    lyn_compile_error:raise(
                        <<"This component's conditions are too many to follow together; split it into smaller components">>,
                        <<"<component>">>, 1, 1
                    );
                false ->
                    put(?KEY, St#{
                        nodes => maps:put(Next, Key, maps:get(nodes, St)),
                        unique => maps:put(Key, Next, Unique),
                        next => Next + 1
                    }),
                    Next
            end
    end.
