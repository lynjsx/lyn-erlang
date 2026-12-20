-module(lyn_source_map).

%% Where browser code came from, so that DevTools and VS Code show the `.lyne` file and stop on its lines.
%%
%% The browser compiler marks each statement of an event handler with its line (`mark/1`), and where the handler ends
%% (`end_mark/0`). `strip/1` takes the marks out: that is what production gets. `debug_code/4` starts a line at each
%% mark, so that no line holds a handler's statement and code that runs while the page loads, and adds a source map.
%%
%% A mark is the byte 1, the line in digits (none at the end of a handler) and the byte 2. Strings in generated code are
%% JSON, which escapes control characters.

-export([mark/1, end_mark/0, strip/1, debug_code/4, file_url/1, vlq_encode/1]).

-define(B64, <<"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/">>).

mark(Line) -> <<1, (integer_to_binary(Line))/binary, 2>>.

end_mark() -> <<1, 2>>.

strip(Js) ->
    iolist_to_binary(re:replace(Js, <<1, "[0-9]*", 2>>, <<>>, [global])).

%% The code to run while debugging: named `Url`, with a map to the source at `File`. The map has the text of the
%% handlers, at their lines, and nothing of the lines between them: what only the server does stays off the page, also
%% where a development server is exposed by mistake.
debug_code(Js, Url, Source, File) ->
    case re:split(Js, <<1, "([0-9]*)", 2>>, [{return, binary}]) of
        [_] ->
            <<Js/binary, "\n//# sourceURL=", Url/binary, "\n">>;
        [First | Parts] ->
            Pieces = pieces(Parts),
            Map = lyn_json:encode(#{
                <<"version">> => 3,
                <<"file">> => Url,
                <<"sources">> => [file_url(File)],
                <<"sourcesContent">> => [only_handlers(Source, Pieces)],
                <<"names">> => [],
                <<"mappings">> => mappings([{none, First} | Pieces])
            }),
            iolist_to_binary([
                lists:join(<<"\n">>, [First | [Code || {_, Code} <- Pieces]]),
                <<"\n//# sourceURL=">>, Url,
                <<"\n//# sourceMappingURL=data:application/json;charset=utf-8;base64,">>, base64:encode(Map), <<"\n">>
            ])
    end.

%% [{line of the source, or none, code}]
pieces([]) -> [];
pieces([<<>>, Code | Rest]) -> [{none, Code} | pieces(Rest)];
pieces([Line, Code | Rest]) -> [{binary_to_integer(Line), Code} | pieces(Rest)].

%% (the second line of a piece has no place in the source; generated code has none so far)
mappings(Pieces) ->
    {Lines, _} = lists:mapfoldl(
        fun({At, Code}, Before) ->
            More = binary:copy(<<";">>, length(binary:matches(Code, <<"\n">>))),
            case At of
                none -> {More, Before};
                _ -> {["AA", vlq_encode(At - Before), "A", More], At}
            end
        end, 1, Pieces),
    iolist_to_binary(lists:join(<<";">>, Lines)).

only_handlers(Source, Pieces) ->
    Ranges = ranges(Pieces, []),
    Lines = lists:enumerate(binary:split(to_bin(Source), <<"\n">>, [global])),
    iolist_to_binary(lists:join(<<"\n">>, [
        case lists:any(fun({From, To}) -> N >= From andalso N =< To end, Ranges) of true -> Text; false -> <<>> end
        || {N, Text} <- Lines
    ])).

%% From the first to the last line of the statements that stand together
ranges([], []) -> [];
ranges([], Seen) -> [{lists:min(Seen), lists:max(Seen)}];
ranges([{none, _} | Rest], Seen) -> ranges([], Seen) ++ ranges(Rest, []);
ranges([{Line, _} | Rest], Seen) -> ranges(Rest, [Line | Seen]).

%% The file:// URL of an absolute path, by which debuggers find the file. Another path stays as it is.
file_url(File0) ->
    File = binary:replace(to_bin(File0), <<"\\">>, <<"/">>, [global]),
    case File of
        <<"/", Path/binary>> -> iolist_to_binary([<<"file:///">>, quoted(Path)]);
        <<_, ":/", _/binary>> -> iolist_to_binary([<<"file:///">>, quoted(File)]);
        _ -> File
    end.

quoted(Path) ->
    lists:join(<<"/">>, [
        case re:run(Part, <<"^[A-Za-z]:$">>) of nomatch -> uri_string:quote(Part); _ -> Part end
        || Part <- binary:split(Path, <<"/">>, [global])
    ]).

vlq_encode(N) when is_integer(N) ->
    vlq_loop(if N < 0 -> ((-N) bsl 1) bor 1; true -> N bsl 1 end, <<>>).

vlq_loop(V, Acc) when V > 31 ->
    vlq_loop(V bsr 5, <<Acc/binary, (binary:at(?B64, (V band 31) bor 32))>>);
vlq_loop(V, Acc) ->
    <<Acc/binary, (binary:at(?B64, V))>>.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
