-module(lyn_compile_error).

-export([new/4, new/5, raise/4, raise/5, raise_all/1, all/1, format/1]).

new(Message, File, Line, Col) ->
    new(Message, File, Line, Col, 0).

new(Message, File, Line, Col, Offset) ->
    #{
        type => lyn_compile_error,
        message => to_bin(Message),
        file => to_bin(File),
        line => Line,
        column => Col,
        offset => Offset
    }.

raise(Message, File, Line, Col) ->
    raise(Message, File, Line, Col, 0).

raise(Message, File, Line, Col, Offset) ->
    throw({lyn_compile_error, new(Message, File, Line, Col, Offset)}).

%% Several at once: the first, which carries the others
raise_all([First | Others]) ->
    throw({lyn_compile_error, First#{others => Others}}).

all(Err) ->
    [maps:remove(others, Err) | maps:get(others, Err, [])].

format(#{message := Msg, file := File, line := Line, column := Col}) ->
    unicode:characters_to_binary(io_lib:format("~ts:~p:~p: ~ts", [File, Line, Col, Msg])).

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(T) -> iolist_to_binary(io_lib:format("~p", [T])).
