-module(lyn_context).

-export([
    provide/2,
    use_context/2, use_context/3,
    all/0,
    clear/0,
    client_payload/0
]).

provide(Key, Value) ->
    K = to_bin(Key),
    Map = lyn_state:get_req(contexts, #{}),
    lyn_state:put_req(contexts, Map#{K => Value}),
    Value.

use_context(Key, Default) ->
    use_context(Key, Default, undefined).

use_context(Key, Default, _ComponentName) ->
    K = to_bin(Key),
    Map = lyn_state:get_req(contexts, #{}),
    case maps:find(K, Map) of
        {ok, Val} -> Val;
        error ->
            %% Also mark default so client receives initial context value if needed
            Default
    end.

all() ->
    lyn_state:get_req(contexts, #{}).

clear() ->
    lyn_state:delete_req(contexts),
    ok.

client_payload() ->
    all().

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
