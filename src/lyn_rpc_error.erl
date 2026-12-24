-module(lyn_rpc_error).

-export([raise/1, raise/2, raise/3, validation/1, unauthorized/0, unauthorized/1, forbidden/0, forbidden/1, not_found/0, not_found/1]).

raise(Message) ->
    raise(Message, 400, #{}).

raise(Message, Status) ->
    raise(Message, Status, #{}).

raise(Message, Status, Errors) ->
    throw({lyn_rpc_error, Status, to_bin(Message), Errors}).

validation(Errors) when is_map(Errors) ->
    raise(<<"Validation failed">>, 422, Errors).

unauthorized() ->
    unauthorized(<<"Authentication required">>).

unauthorized(Msg) ->
    raise(Msg, 401, #{}).

forbidden() ->
    forbidden(<<"Forbidden">>).

forbidden(Msg) ->
    raise(Msg, 403, #{}).

not_found() ->
    not_found(<<"Not found">>).

not_found(Msg) ->
    raise(Msg, 404, #{}).

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(T) -> iolist_to_binary(io_lib:format("~p", [T])).
