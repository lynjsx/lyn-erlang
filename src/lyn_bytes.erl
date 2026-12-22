-module(lyn_bytes).

%% Text that may not be UTF-8, such as a header's value: `string:trim/1` and `string:lowercase/1` stop with an error
%% on such bytes, `uri_string:parse/1` and `uri_string:percent_decode/1` too, and one byte in a request must not be a 500. Only ASCII blanks and letters
%% count here.

-export([trim/1, trim/2, lowercase/1, parse_uri/1, percent_decode/1]).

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

%% The parts of a URL, `error` for what isn't one. Without a port when it has none ("http://localhost:" too)
-spec parse_uri(binary()) -> map() | error.
parse_uri(Url) ->
    try uri_string:parse(Url) of
        #{port := undefined} = Parts -> maps:remove(port, Parts);
        #{} = Parts -> Parts;
        _ -> error
    catch error:_ -> error
    end.

%% %41 as A; what has an escape that isn't one (%zz), or isn't UTF-8 then, stays as it was sent
-spec percent_decode(binary()) -> binary().
percent_decode(B) ->
    try uri_string:percent_decode(B) of
        Text when is_binary(Text) -> Text;
        _ -> B
    catch _:_ -> B
    end.
