-module(lyn_bytes).

%% Text that may not be UTF-8, such as a header's value: `string:trim/1` and `string:lowercase/1` stop with an error
%% on such bytes, and one byte in a request must not be a 500. Only ASCII blanks and letters count here.

-export([trim/1, trim/2, lowercase/1]).

-spec trim(binary()) -> binary().
trim(B) -> trim(B, " \t\r\n").

-spec trim(binary(), string()) -> binary().
trim(<<C, Rest/binary>> = B, Chars) ->
    case lists:member(C, Chars) of
        true -> trim(Rest, Chars);
        false -> trim_end(B, Chars)
    end;
trim(<<>>, _) -> <<>>.

trim_end(B, Chars) ->
    case lists:member(binary:last(B), Chars) of
        true -> trim_end(binary:part(B, 0, byte_size(B) - 1), Chars);
        false -> B
    end.

-spec lowercase(binary()) -> binary().
lowercase(B) ->
    try string:lowercase(B)
    catch error:_ -> << <<(if C >= $A, C =< $Z -> C + 32; true -> C end)>> || <<C>> <= B >>
    end.
