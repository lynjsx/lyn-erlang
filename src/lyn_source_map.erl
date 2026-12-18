-module(lyn_source_map).

-export([v3/4, debug_code/4, vlq_encode/1]).

-define(B64, <<"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/">>).

v3(GenFile, SrcFile, Source, LinePairs) ->
    Mappings = encode_mappings(LinePairs),
    lyn_json:encode(#{
        <<"version">> => 3,
        <<"file">> => to_bin(GenFile),
        <<"sources">> => [to_bin(SrcFile)],
        <<"sourcesContent">> => [to_bin(Source)],
        <<"names">> => [],
        <<"mappings">> => Mappings
    }).

debug_code(JsCode, GenFile, Source, SrcFile) ->
    Lines = length(binary:split(to_bin(JsCode), <<"\n">>, [global])),
    Pairs = [{L, 1} || L <- lists:seq(1, max(1, Lines))],
    MapJson = v3(GenFile, SrcFile, Source, Pairs),
    B64 = base64:encode(MapJson),
    <<(to_bin(JsCode))/binary, "\n//# sourceMappingURL=data:application/json;base64,", B64/binary>>.

encode_mappings(LinePairs) ->
    {Segs, _PrevSrcLine} = lists:foldl(
        fun({_GenLine, SrcLine}, {Acc, Prev}) ->
            Delta = (SrcLine - 1) - Prev,
            Seg = iolist_to_binary([vlq_encode(0), vlq_encode(0), vlq_encode(Delta), vlq_encode(0)]),
            {[Seg | Acc], SrcLine - 1}
        end,
        {[], 0},
        LinePairs
    ),
    iolist_to_binary(lists:join(<<";">>, lists:reverse(Segs))).

vlq_encode(N) when is_integer(N) ->
    V = if N < 0 -> ((-N) bsl 1) bor 1; true -> N bsl 1 end,
    vlq_loop(V, []).

vlq_loop(V, Acc) ->
    Digit = V band 31,
    Next = V bsr 5,
    Byte = case Next > 0 of
        true -> Digit bor 32;
        false -> Digit
    end,
    Ch = binary:at(?B64, Byte),
    case Next > 0 of
        true -> vlq_loop(Next, [Ch | Acc]);
        false -> list_to_binary(lists:reverse([Ch | Acc]))
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).
