-module(lyn_maps).

%% A map's entries in an order that the server and the browser agree on. Erlang leaves the order of a map's keys open:
%% texts come sorted up to 32 keys and mixed up beyond, atoms as the running system numbered them. The browser can't know
%% that, so `maps:keys`, `maps:values`, `maps:to_list` and `maps:fold` in a .lyne file, maps as attributes and JSON go by
%% this order (runtime/erlang.js, keyCmp): whole numbers by size, then the others by their text. Whether a key was a
%% number, an atom or a binary makes no difference, as the browser has texts for all of them.

-export([keys/1, values/1, to_list/1, fold/3, in_browser_order/1]).

-spec keys(map()) -> [term()].
keys(M) when is_map(M) -> [K || {K, _} <- to_list(M)];
keys(M) -> maps:keys(M).

-spec values(map()) -> [term()].
values(M) when is_map(M) -> [V || {_, V} <- to_list(M)];
values(M) -> maps:values(M).

-spec fold(fun((term(), term(), Acc) -> Acc), Acc, map() | maps:iterator()) -> Acc.
fold(F, Acc, M) when is_map(M) -> lists:foldl(fun({K, V}, A) -> F(K, V, A) end, Acc, to_list(M));
fold(F, Acc, Other) -> maps:fold(F, Acc, Other).

-spec to_list(map() | maps:iterator()) -> [{term(), term()}].
to_list(M) when is_map(M) ->
    Entries = maps:to_list(M),
    %% (small maps of texts have this order already)
    case map_size(M) =< 32 andalso lists:all(fun({K, _}) -> plain_text(K) end, Entries) of
        true -> Entries;
        false -> [E || {_, E} <- lists:keysort(1, [{place(K), E} || {K, _} = E <- Entries])]
    end;
to_list(Other) -> maps:to_list(Other).

plain_text(<<C, _/binary>>) -> C > $9 orelse (C < $0 andalso C =/= $-);
plain_text(K) -> K =:= <<>>.

place(K) when is_integer(K), abs(K) < 10000000000000000000 -> {0, K};
place(K) when is_binary(K) -> number_or_text(K);
place(K) when is_atom(K) -> number_or_text(atom_to_binary(K, utf8));
place(K) -> {1, iolist_to_binary(io_lib:format("~tp", [K]))}.

number_or_text(<<"0">>) -> {0, 0};
number_or_text(<<C, _/binary>> = B) when byte_size(B) =< 20, C =:= $- orelse (C >= $1 andalso C =< $9) ->
    case re:run(B, <<"^-?[1-9][0-9]{0,18}\\z">>, [{capture, none}]) of
        match -> {0, binary_to_integer(B)};
        nomatch -> {1, B}
    end;
number_or_text(B) -> {1, B}.

%% Erlang's abstract code with this module's functions for those of `maps`
-spec in_browser_order(term()) -> term().
in_browser_order({remote, L, {atom, L2, maps}, {atom, _, F} = Fn}) when F =:= keys; F =:= values; F =:= to_list; F =:= fold ->
    {remote, L, {atom, L2, ?MODULE}, Fn};
in_browser_order({function, {atom, L, maps}, {atom, _, F} = Fn, Arity}) when F =:= keys; F =:= values; F =:= to_list; F =:= fold ->
    {function, {atom, L, ?MODULE}, Fn, Arity};
in_browser_order(T) when is_tuple(T) -> list_to_tuple([in_browser_order(E) || E <- tuple_to_list(T)]);
in_browser_order([H | T]) -> [in_browser_order(H) | in_browser_order(T)];
in_browser_order(Other) -> Other.
