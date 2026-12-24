-module(lyn_jsx_parser).

%% Recursive-descent JSX parser embedded inside Erlang `.lyne` source files.
%% Extracts JSX trees into valid Erlang atom placeholders `'__lyn_jsx_N__'`
%% while preserving exact newline counts so line numbers stay aligned.

-export([
    extract/2,
    is_event_attr/1,
    event_name/1
]).

-define(VOID_TAGS, #{
    <<"area">> => true, <<"base">> => true, <<"br">> => true, <<"col">> => true,
    <<"embed">> => true, <<"hr">> => true, <<"img">> => true, <<"input">> => true,
    <<"link">> => true, <<"meta">> => true, <<"param">> => true, <<"source">> => true,
    <<"track">> => true, <<"wbr">> => true
}).

-define(EXPR_KEYWORDS, #{
    <<"of">> => true, <<"when">> => true, <<"begin">> => true, <<"case">> => true,
    <<"if">> => true, <<"try">> => true, <<"catch">> => true, <<"after">> => true,
    <<"receive">> => true, <<"andalso">> => true, <<"orelse">> => true, <<"not">> => true,
    <<"and">> => true, <<"or">> => true, <<"xor">> => true, <<"rem">> => true,
    <<"div">> => true, <<"band">> => true, <<"bor">> => true, <<"bxor">> => true,
    <<"bsl">> => true, <<"bsr">> => true, <<"bnot">> => true, <<"fun">> => true
}).

is_event_attr(Name) when is_binary(Name) ->
    case Name of
        <<"on", C, _/binary>> when C >= $A, C =< $Z -> true;
        _ -> false
    end.

event_name(<<"onDoubleClick">>) ->
    <<"dblclick">>;
event_name(<<"on", Rest/binary>>) ->
    string:lowercase(Rest);
event_name(Name) ->
    string:lowercase(Name).

-spec extract(binary(), binary() | string()) -> {binary(), #{non_neg_integer() => map()}}.
extract(Source, File0) when is_binary(Source) ->
    File = to_bin(File0),
    St0 = #{
        src => Source,
        len => byte_size(Source),
        file => File,
        next_id => 0,
        nodes => #{},
        braces => none
    },
    {OutIo, St1} = scan_erlang(0, 1, 1, [], true, St0),
    {iolist_to_binary(lists:reverse(OutIo)), maps:get(nodes, St1)}.

%% Scan Erlang source code, detecting JSX in expression positions while safely
%% skipping comments (`%...`), strings (`"..."`), quoted atoms (`'...'`),
%% character literals (`$x`), and Erlang bit-syntax (`<<...>>`).
%% With `braces => {N, Line, Col}` in the state, it is what stands in the `{...}` that opened there, N braces deep in it:
%% the scan ends at its `}`, and `ended` tells where.
scan_erlang(Pos, _Line, _Col, _Acc, _CanJsx, #{len := Len, file := File, braces := {_, Line, Col}}) when Pos >= Len ->
    lyn_compile_error:raise(<<"Unterminated '{' expression in JSX">>, File, Line, Col, Pos);
scan_erlang(Pos, _Line, _Col, Acc, _CanJsx, #{len := Len} = St) when Pos >= Len ->
    {Acc, St};
scan_erlang(Pos, Line, Col, Acc, CanJsx, #{src := Src, len := Len} = St) ->
    Ch = binary:at(Src, Pos),
    case Ch of
        $} when map_get(braces, St) =/= none, element(1, map_get(braces, St)) =:= 0 ->
            {Acc, St#{ended => {Pos + 1, Line, Col + 1}}};
        $} when map_get(braces, St) =/= none ->
            {N, L0, C0} = maps:get(braces, St),
            scan_erlang(Pos + 1, Line, Col + 1, [<<"}">> | Acc], false, St#{braces => {N - 1, L0, C0}});
        ${ when map_get(braces, St) =/= none ->
            {N, L0, C0} = maps:get(braces, St),
            scan_erlang(Pos + 1, Line, Col + 1, [<<"{">> | Acc], true, St#{braces => {N + 1, L0, C0}});
        $% ->
            {NewPos, Chunk} = scan_line_comment(Src, Len, Pos),
            scan_erlang(NewPos, Line, Col + byte_size(Chunk), [Chunk | Acc], CanJsx, St);
        $" ->
            {NewPos, NewLine, NewCol, Chunk} = scan_quoted(Src, Len, Pos, Line, Col, $"),
            scan_erlang(NewPos, NewLine, NewCol, [Chunk | Acc], false, St);
        $' ->
            {NewPos, NewLine, NewCol, Chunk} = scan_quoted(Src, Len, Pos, Line, Col, $'),
            scan_erlang(NewPos, NewLine, NewCol, [Chunk | Acc], false, St);
        $$ ->
            %% Character literal: `$x` or `$\n` or `$\x{...}`
            {NewPos, NewLine, NewCol, Chunk} = scan_char_lit(Src, Len, Pos, Line, Col),
            scan_erlang(NewPos, NewLine, NewCol, [Chunk | Acc], false, St);
        $\n ->
            scan_erlang(Pos + 1, Line + 1, 1, [<<"\n">> | Acc], CanJsx, St);
        C when C =:= $\s; C =:= $\t; C =:= $\r ->
            scan_erlang(Pos + 1, Line, Col + 1, [<<C>> | Acc], CanJsx, St);
        $< ->
            case Pos + 1 < Len andalso binary:at(Src, Pos + 1) =:= $< of
                true ->
                    %% Erlang binary syntax `<<` — never JSX
                    scan_erlang(Pos + 2, Line, Col + 2, [<<"<<">> | Acc], true, St);
                false ->
                    case CanJsx andalso looks_like_jsx_start(Src, Len, Pos) of
                        true ->
                            {El, Pos2, Line2, Col2, St1} = parse_jsx_element(Pos, Line, Col, St),
                            Id = maps:get(next_id, St1),
                            St2 = St1#{
                                next_id => Id + 1,
                                nodes => maps:put(Id, El, maps:get(nodes, St1))
                            },
                            NlCount = Line2 - Line,
                            Placeholder = iolist_to_binary([
                                <<"'__lyn_jsx_">>, integer_to_binary(Id), <<"__'">>,
                                binary:copy(<<"\n">>, max(0, NlCount))
                            ]),
                            scan_erlang(Pos2, Line2, Col2, [Placeholder | Acc], false, St2);
                        false ->
                            scan_erlang(Pos + 1, Line, Col + 1, [<<"<">> | Acc], true, St)
                    end
            end;
        $> ->
            case Pos + 1 < Len andalso binary:at(Src, Pos + 1) =:= $> of
                true ->
                    scan_erlang(Pos + 2, Line, Col + 2, [<<">>">> | Acc], false, St);
                false ->
                    scan_erlang(Pos + 1, Line, Col + 1, [<<">">> | Acc], true, St)
            end;
        $- ->
            case Pos + 1 < Len andalso binary:at(Src, Pos + 1) =:= $> of
                true ->
                    scan_erlang(Pos + 2, Line, Col + 2, [<<"->">> | Acc], true, St);
                false ->
                    scan_erlang(Pos + 1, Line, Col + 1, [<<"-">> | Acc], true, St)
            end;
        $= ->
            case Pos + 1 < Len of
                true ->
                    Next = binary:at(Src, Pos + 1),
                    if
                        Next =:= $> -> scan_erlang(Pos + 2, Line, Col + 2, [<<"=>">> | Acc], true, St);
                        Next =:= $< -> scan_erlang(Pos + 2, Line, Col + 2, [<<"=<">> | Acc], true, St);
                        Next =:= $= -> scan_erlang(Pos + 2, Line, Col + 2, [<<"==">> | Acc], true, St);
                        Next =:= $: ->
                            case Pos + 2 < Len andalso binary:at(Src, Pos + 2) =:= $= of
                                true -> scan_erlang(Pos + 3, Line, Col + 3, [<<"=:=">> | Acc], true, St);
                                false -> scan_erlang(Pos + 1, Line, Col + 1, [<<"=">> | Acc], true, St)
                            end;
                        Next =:= $/ ->
                            case Pos + 2 < Len andalso binary:at(Src, Pos + 2) =:= $= of
                                true -> scan_erlang(Pos + 3, Line, Col + 3, [<<"=/=">> | Acc], true, St);
                                false -> scan_erlang(Pos + 1, Line, Col + 1, [<<"=">> | Acc], true, St)
                            end;
                        true ->
                            scan_erlang(Pos + 1, Line, Col + 1, [<<"=">> | Acc], true, St)
                    end;
                false ->
                    scan_erlang(Pos + 1, Line, Col + 1, [<<"=">> | Acc], true, St)
            end;
        $: ->
            case Pos + 1 < Len andalso binary:at(Src, Pos + 1) =:= $= of
                true -> scan_erlang(Pos + 2, Line, Col + 2, [<<":=">> | Acc], true, St);
                false -> scan_erlang(Pos + 1, Line, Col + 1, [<<":">> | Acc], true, St)
            end;
        C when C =:= $(; C =:= $[; C =:= ${; C =:= $,; C =:= $;; C =:= $|; C =:= $+; C =:= $*; C =:= $/; C =:= $!; C =:= $? ->
            scan_erlang(Pos + 1, Line, Col + 1, [<<C>> | Acc], true, St);
        C when C =:= $); C =:= $]; C =:= $} ->
            scan_erlang(Pos + 1, Line, Col + 1, [<<C>> | Acc], false, St);
        C when (C >= $a andalso C =< $z); (C >= $A andalso C =< $Z); C =:= $_ ->
            {NewPos, Word} = scan_ident(Src, Len, Pos),
            NextCanJsx = maps:is_key(Word, ?EXPR_KEYWORDS),
            scan_erlang(NewPos, Line, Col + byte_size(Word), [Word | Acc], NextCanJsx, St);
        C when C >= $0, C =< $9 ->
            {NewPos, Num} = scan_number(Src, Len, Pos),
            scan_erlang(NewPos, Line, Col + byte_size(Num), [Num | Acc], false, St);
        _ ->
            scan_erlang(Pos + 1, Line, Col + 1, [<<Ch>> | Acc], false, St)
    end.

%% Check whether `<` at Pos begins a JSX fragment `<>` or JSX tag `<Tag...`
looks_like_jsx_start(Src, Len, Pos) ->
    Next = Pos + 1,
    if
        Next >= Len -> false;
        true ->
            C = binary:at(Src, Next),
            if
                C =:= $> ->
                    %% Fragment `<>`
                    true;
                (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) ->
                    {_Tag, AfterTag} = read_tag_name(Src, Len, Next),
                    AfterWs = skip_ws_only(Src, Len, AfterTag),
                    if
                        AfterWs >= Len -> false;
                        true ->
                            C2 = binary:at(Src, AfterWs),
                            C2 =:= $> orelse
                            (C2 =:= $/ andalso AfterWs + 1 < Len andalso binary:at(Src, AfterWs + 1) =:= $>) orelse
                            ((AfterWs > AfterTag) andalso is_attr_start(C2))
                    end;
                true ->
                    false
            end
    end.

is_attr_start(C) ->
    (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse C =:= $_ orelse C =:= $:.

%% Parse a JSX element or fragment starting at `<`
parse_jsx_element(Pos, Line, Col, #{src := Src, len := Len, file := File} = St) ->
    StartLine = Line,
    StartCol = Col,
    %% Skip `<`
    P1 = Pos + 1,
    C1 = Col + 1,
    case P1 < Len andalso binary:at(Src, P1) =:= $> of
        true ->
            %% Fragment `<>...</>`
            {Children, Pos2, Line2, Col2, St1} = parse_jsx_children(P1 + 1, Line, C1 + 1, <<>>, true, St),
            El = #{
                type => element,
                tag => <<>>,
                is_fragment => true,
                is_component => false,
                attrs => [],
                children => Children,
                line => StartLine,
                column => StartCol
            },
            {El, Pos2, Line2, Col2, St1};
        false ->
            {Tag, P2} = read_tag_name(Src, Len, P1),
            case Tag of
                <<>> ->
                    lyn_compile_error:raise(<<"Expected JSX tag name after '<'">>, File, StartLine, StartCol, Pos);
                _ ->
                    C2 = C1 + byte_size(Tag),
                    FirstCh = binary:at(Tag, 0),
                    IsComp = (FirstCh >= $A andalso FirstCh =< $Z),
                    {Attrs, SelfClosing, P3, Line3, Col3, St1} = parse_jsx_attrs(P2, Line, C2, [], St),
                    LowerTag = string:lowercase(Tag),
                    IsVoid = (not IsComp) andalso maps:is_key(LowerTag, ?VOID_TAGS),
                    case SelfClosing orelse IsVoid of
                        true ->
                            El = #{
                                type => element,
                                tag => Tag,
                                is_fragment => false,
                                is_component => IsComp,
                                attrs => Attrs,
                                children => [],
                                line => StartLine,
                                column => StartCol
                            },
                            {El, P3, Line3, Col3, St1};
                        false ->
                            {Children, P4, Line4, Col4, St2} = parse_jsx_children(P3, Line3, Col3, Tag, false, St1),
                            El = #{
                                type => element,
                                tag => Tag,
                                is_fragment => false,
                                is_component => IsComp,
                                attrs => Attrs,
                                children => Children,
                                line => StartLine,
                                column => StartCol
                            },
                            {El, P4, Line4, Col4, St2}
                    end
            end
    end.

parse_jsx_attrs(Pos, Line, Col, Acc, #{src := Src, len := Len, file := File} = St) ->
    {P1, L1, C1} = skip_ws(Src, Len, Pos, Line, Col),
    if
        P1 >= Len ->
            lyn_compile_error:raise(<<"Unterminated JSX opening tag">>, File, L1, C1, P1);
        true ->
            Ch = binary:at(Src, P1),
            IsSelfClose = (Ch =:= $/ andalso P1 + 1 < Len andalso binary:at(Src, P1 + 1) =:= $>),
            if
                Ch =:= $> ->
                    {lists:reverse(Acc), false, P1 + 1, L1, C1 + 1, St};
                IsSelfClose ->
                    {lists:reverse(Acc), true, P1 + 2, L1, C1 + 2, St};
                true ->
                    {AttrName, P2} = read_attr_name(Src, Len, P1),
                    case AttrName of
                        <<>> ->
                            lyn_compile_error:raise(
                                iolist_to_binary(io_lib:format("Unexpected character '~c' in JSX tag", [Ch])),
                                File, L1, C1, P1
                            );
                        _ ->
                            C2 = C1 + byte_size(AttrName),
                            {P3, L3, C3} = skip_ws(Src, Len, P2, L1, C2),
                            case P3 < Len andalso binary:at(Src, P3) =:= $= of
                                false ->
                                    Attr = #{name => AttrName, kind => bool, value => true, line => L1, column => C1},
                                    parse_jsx_attrs(P3, L3, C3, [Attr | Acc], St);
                                true ->
                                    {P4, L4, C4} = skip_ws(Src, Len, P3 + 1, L3, C3 + 1),
                                    if
                                        P4 >= Len ->
                                            lyn_compile_error:raise(<<"Expected attribute value after '='">>, File, L4, C4, P4);
                                        true ->
                                            VCh = binary:at(Src, P4),
                                            if
                                                VCh =:= $" orelse VCh =:= $' ->
                                                    {ValStr, P5, L5, C5} = parse_jsx_attr_string(Src, Len, P4, L4, C4, VCh, File),
                                                    Attr = #{name => AttrName, kind => string, value => ValStr, line => L1, column => C1},
                                                    parse_jsx_attrs(P5, L5, C5, [Attr | Acc], St);
                                                VCh =:= ${ ->
                                                    {ExprCode, P5, L5, C5, St1} = parse_jsx_brace_expr(P4, L4, C4, St),
                                                    is_empty(ExprCode) andalso lyn_compile_error:raise(<<"The value of ", AttrName/binary, "={...} is empty">>, File, L4, C4, P4),
                                                    Attr = #{name => AttrName, kind => expr, value => #{code => ExprCode, line => L4, column => C4}, line => L1, column => C1},
                                                    parse_jsx_attrs(P5, L5, C5, [Attr | Acc], St1);
                                                true ->
                                                    lyn_compile_error:raise(<<"JSX attribute value must be quoted string or {expression}">>, File, L4, C4, P4)
                                            end
                                    end
                            end
                    end
            end
    end.

parse_jsx_children(Pos, Line, Col, OpenTag, IsFrag, St) ->
    parse_jsx_children(Pos, Line, Col, OpenTag, IsFrag, [], St).

parse_jsx_children(Pos, Line, Col, OpenTag, IsFrag, Acc, #{src := Src, len := Len, file := File} = St) ->
    if
        Pos >= Len ->
            Label = case IsFrag of true -> <<"<>">>; false -> <<"<", OpenTag/binary, ">">> end,
            lyn_compile_error:raise(<<"Unterminated JSX element ", Label/binary>>, File, Line, Col, Pos);
        true ->
            Ch = binary:at(Src, Pos),
            if
                Ch =:= $< ->
                    case Pos + 1 < Len andalso binary:at(Src, Pos + 1) =:= $/ of
                        true ->
                            %% Closing tag `</Tag>` or `</>`
                            {CloseTag, P2} = read_tag_name(Src, Len, Pos + 2),
                            C2 = Col + 2 + byte_size(CloseTag),
                            {P3, L3, C3} = skip_ws(Src, Len, P2, Line, C2),
                            case P3 < Len andalso binary:at(Src, P3) =:= $> of
                                false ->
                                    lyn_compile_error:raise(<<"Expected '>' in closing JSX tag">>, File, L3, C3, P3);
                                true ->
                                    case (IsFrag andalso CloseTag =:= <<>>) orelse ((not IsFrag) andalso CloseTag =:= OpenTag) of
                                        true ->
                                            {normalize_children(lists:reverse(Acc)), P3 + 1, L3, C3 + 1, St};
                                        false ->
                                            lyn_compile_error:raise(
                                                <<"Mismatched closing tag </", CloseTag/binary, "> for <", OpenTag/binary, ">">>,
                                                File, Line, Col, Pos
                                            )
                                    end
                            end;
                        false ->
                            {ChildEl, P2, L2, C2, St1} = parse_jsx_element(Pos, Line, Col, St),
                            parse_jsx_children(P2, L2, C2, OpenTag, IsFrag, [ChildEl | Acc], St1)
                    end;
                Ch =:= ${ ->
                    %% Check JSX comment `{/* ... */}`
                    case is_jsx_comment(Src, Len, Pos) of
                        true ->
                            {P2, L2, C2} = skip_jsx_comment(Src, Len, Pos, Line, Col, File),
                            parse_jsx_children(P2, L2, C2, OpenTag, IsFrag, Acc, St);
                        false ->
                            {ExprCode, P2, L2, C2, St1} = parse_jsx_brace_expr(Pos, Line, Col, St),
                            Acc1 = case is_empty(ExprCode) of
                                true -> Acc;
                                false -> [#{type => expr, code => ExprCode, line => Line, column => Col} | Acc]
                            end,
                            parse_jsx_children(P2, L2, C2, OpenTag, IsFrag, Acc1, St1)
                    end;
                true ->
                    {TextBin, P2, L2, C2} = scan_jsx_text(Src, Len, Pos, Line, Col),
                    Node = #{type => text, value => TextBin, line => Line, column => Col},
                    parse_jsx_children(P2, L2, C2, OpenTag, IsFrag, [Node | Acc], St)
            end
    end.

%% Braces without code: nothing in them, or lines that are all comments
is_empty(Code) -> re:run(Code, <<"^\\s*[^%\\s]">>, [multiline, {capture, none}]) =:= nomatch.

%% Parse `{ ... }` inside JSX attribute or child.
%% Recursively extracts any nested JSX inside the expression!
parse_jsx_brace_expr(Pos, Line, Col, #{braces := Outer} = St) ->
    %% Pos points at `{`. In one pass: only the scanner knows that the ' in `<p>don't</p>` is text
    {Io, #{ended := {EndPos, EndLine, EndCol}} = St1} = scan_erlang(Pos + 1, Line, Col + 1, [], true, St#{braces => {0, Line, Col}}),
    {iolist_to_binary(lists:reverse(Io)), EndPos, EndLine, EndCol, St1#{braces => Outer}}.

is_jsx_comment(Src, Len, Pos) ->
    P1 = skip_ws_only(Src, Len, Pos + 1),
    P1 + 1 < Len andalso binary:at(Src, P1) =:= $/ andalso binary:at(Src, P1 + 1) =:= $*.

skip_jsx_comment(Src, Len, Pos, Line, Col, File) ->
    {P1, L1, C1} = skip_ws(Src, Len, Pos + 1, Line, Col + 1),
    skip_jsx_comment_body(Src, Len, P1 + 2, L1, C1 + 2, File).

skip_jsx_comment_body(_Src, Len, Pos, Line, Col, File) when Pos >= Len ->
    lyn_compile_error:raise(<<"Unterminated JSX comment {/* ... */}">>, File, Line, Col, Pos);
skip_jsx_comment_body(Src, Len, Pos, Line, Col, File) ->
    Ch = binary:at(Src, Pos),
    IsEnd = (Ch =:= $* andalso Pos + 1 < Len andalso binary:at(Src, Pos + 1) =:= $/),
    if
        IsEnd ->
            {P2, L2, C2} = skip_ws(Src, Len, Pos + 2, Line, Col + 2),
            case P2 < Len andalso binary:at(Src, P2) =:= $} of
                true -> {P2 + 1, L2, C2 + 1};
                false -> lyn_compile_error:raise(<<"Expected '}' after '*/' in JSX comment">>, File, L2, C2, P2)
            end;
        Ch =:= $\n ->
            skip_jsx_comment_body(Src, Len, Pos + 1, Line + 1, 1, File);
        true ->
            skip_jsx_comment_body(Src, Len, Pos + 1, Line, Col + 1, File)
    end.

scan_jsx_text(Src, Len, Pos, Line, Col) ->
    scan_jsx_text(Src, Len, Pos, Line, Col, Pos).

scan_jsx_text(Src, Len, Pos, Line, Col, Start) ->
    if
        Pos >= Len ->
            {binary:part(Src, Start, Pos - Start), Pos, Line, Col};
        true ->
            Ch = binary:at(Src, Pos),
            if
                Ch =:= $< orelse Ch =:= ${ ->
                    {binary:part(Src, Start, Pos - Start), Pos, Line, Col};
                Ch =:= $\n ->
                    scan_jsx_text(Src, Len, Pos + 1, Line + 1, 1, Start);
                true ->
                    scan_jsx_text(Src, Len, Pos + 1, Line, Col + 1, Start)
            end
    end.

normalize_children(Children) ->
    lists:filtermap(
        fun(#{type := text, value := Raw} = N) ->
            Clean = normalize_jsx_text(Raw),
            case Clean of
                <<>> -> false;
                _ -> {true, N#{value => entities(Clean)}}
            end;
           (Other) ->
            {true, Other}
        end,
        Children
    ).

normalize_jsx_text(Raw) ->
    HasNl = binary:match(Raw, <<"\n">>) =/= nomatch,
    case HasNl of
        false ->
            Raw;
        true ->
            Lines = binary:split(Raw, [<<"\r\n">>, <<"\n">>], [global]),
            LastIdx = length(Lines),
            Cleaned = lists:filtermap(
                fun({Idx, Line}) ->
                    L1 = case Idx > 1 of true -> string:trim(Line, leading); false -> Line end,
                    L2 = case Idx < LastIdx of true -> string:trim(L1, trailing); false -> L1 end,
                    case L2 of
                        <<>> -> false;
                        _ -> {true, L2}
                    end
                end,
                lists:enumerate(1, Lines)
            ),
            iolist_to_binary(lists:join(<<" ">>, Cleaned))
    end.

-define(ENTITIES, #{
    <<"amp">> => $&, <<"lt">> => $<, <<"gt">> => $>, <<"quot">> => $", <<"apos">> => $', <<"nbsp">> => 16#A0, <<"copy">> => 16#A9,
    <<"reg">> => 16#AE, <<"trade">> => 16#2122, <<"euro">> => 16#20AC, <<"deg">> => 16#B0, <<"middot">> => 16#B7, <<"bull">> => 16#2022,
    <<"times">> => 16#D7, <<"minus">> => 16#2212, <<"rarr">> => 16#2192, <<"larr">> => 16#2190, <<"uarr">> => 16#2191, <<"darr">> => 16#2193,
    <<"hellip">> => 16#2026, <<"mdash">> => 16#2014, <<"ndash">> => 16#2013, <<"lsquo">> => 16#2018, <<"rsquo">> => 16#2019,
    <<"ldquo">> => 16#201C, <<"rdquo">> => 16#201D, <<"laquo">> => 16#AB, <<"raquo">> => 16#BB
}).

%% A text as it was meant: `&amp;` is a `&`, which the page then writes as `&amp;` again. Others than these stay as written.
entities(Text) ->
    case binary:split(Text, <<"&">>) of
        [_] -> Text;
        [Before, Rest] ->
            case re:run(Rest, <<"^(?:([a-z]+)|#([0-9]{1,7})|#[xX]([0-9a-fA-F]{1,6}));">>, [{capture, all, binary}]) of
                {match, [All | Name]} ->
                    Char = case Name of
                        [N] -> maps:get(N, ?ENTITIES, none);
                        [<<>>, N] -> binary_to_integer(N);
                        [<<>>, <<>>, N] -> binary_to_integer(N, 16)
                    end,
                    case is_integer(Char) andalso Char > 0 andalso (Char < 16#D800 orelse (Char > 16#DFFF andalso Char =< 16#10FFFF)) of
                        true -> iolist_to_binary([Before, <<Char/utf8>>, entities(binary:part(Rest, byte_size(All), byte_size(Rest) - byte_size(All)))]);
                        false -> iolist_to_binary([Before, <<"&">>, entities(Rest)])
                    end;
                nomatch -> iolist_to_binary([Before, <<"&">>, entities(Rest)])
            end
    end.

parse_jsx_attr_string(Src, Len, Pos, Line, Col, Quote, File) ->
    parse_jsx_attr_string(Src, Len, Pos + 1, Line, Col + 1, Quote, [], File).

parse_jsx_attr_string(_Src, Len, Pos, Line, Col, _Quote, _Acc, File) when Pos >= Len ->
    lyn_compile_error:raise(<<"Unterminated JSX attribute string">>, File, Line, Col, Pos);
parse_jsx_attr_string(Src, Len, Pos, Line, Col, Quote, Acc, File) ->
    Ch = binary:at(Src, Pos),
    %% A text as in HTML: a backslash is one (`pattern="\d+"`), except in front of the quote
    IsQuote = Ch =:= $\\ andalso Pos + 1 < Len andalso binary:at(Src, Pos + 1) =:= Quote,
    if
        Ch =:= Quote ->
            {entities(iolist_to_binary(lists:reverse(Acc))), Pos + 1, Line, Col + 1};
        IsQuote ->
            parse_jsx_attr_string(Src, Len, Pos + 2, Line, Col + 2, Quote, [<<Quote>> | Acc], File);
        Ch =:= $\n ->
            parse_jsx_attr_string(Src, Len, Pos + 1, Line + 1, 1, Quote, [<<"\n">> | Acc], File);
        true ->
            parse_jsx_attr_string(Src, Len, Pos + 1, Line, Col + 1, Quote, [<<Ch>> | Acc], File)
    end.

read_tag_name(Src, Len, Pos) ->
    End = scan_tag_chars(Src, Len, Pos),
    {binary:part(Src, Pos, End - Pos), End}.

scan_tag_chars(Src, Len, Pos) when Pos < Len ->
    C = binary:at(Src, Pos),
    if
        (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse
        (C >= $0 andalso C =< $9) orelse C =:= $_ orelse C =:= $- orelse C =:= $. orelse C =:= $: ->
            scan_tag_chars(Src, Len, Pos + 1);
        true -> Pos
    end;
scan_tag_chars(_Src, _Len, Pos) -> Pos.

read_attr_name(Src, Len, Pos) ->
    End = scan_attr_chars(Src, Len, Pos),
    {binary:part(Src, Pos, End - Pos), End}.

scan_attr_chars(Src, Len, Pos) when Pos < Len ->
    C = binary:at(Src, Pos),
    if
        (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse
        (C >= $0 andalso C =< $9) orelse C =:= $_ orelse C =:= $- orelse C =:= $: orelse C =:= $. ->
            scan_attr_chars(Src, Len, Pos + 1);
        true -> Pos
    end;
scan_attr_chars(_Src, _Len, Pos) -> Pos.

skip_ws(Src, Len, Pos, Line, Col) when Pos < Len ->
    C = binary:at(Src, Pos),
    if
        C =:= $\n -> skip_ws(Src, Len, Pos + 1, Line + 1, 1);
        C =:= $\s orelse C =:= $\t orelse C =:= $\r -> skip_ws(Src, Len, Pos + 1, Line, Col + 1);
        true -> {Pos, Line, Col}
    end;
skip_ws(_Src, _Len, Pos, Line, Col) -> {Pos, Line, Col}.

skip_ws_only(Src, Len, Pos) when Pos < Len ->
    C = binary:at(Src, Pos),
    if
        C =:= $\s orelse C =:= $\t orelse C =:= $\r orelse C =:= $\n ->
            skip_ws_only(Src, Len, Pos + 1);
        true -> Pos
    end;
skip_ws_only(_Src, _Len, Pos) -> Pos.

scan_line_comment(Src, Len, Pos) ->
    End = scan_until_nl(Src, Len, Pos),
    {End, binary:part(Src, Pos, End - Pos)}.

scan_until_nl(Src, Len, Pos) when Pos < Len ->
    case binary:at(Src, Pos) of
        $\n -> Pos;
        _ -> scan_until_nl(Src, Len, Pos + 1)
    end;
scan_until_nl(_Src, _Len, Pos) -> Pos.

scan_quoted(Src, Len, Pos, Line, Col, Quote) ->
    scan_quoted_loop(Src, Len, Pos + 1, Line, Col + 1, Quote, Pos).

scan_quoted_loop(Src, Len, Pos, Line, Col, _Quote, Start) when Pos >= Len ->
    {Pos, Line, Col, binary:part(Src, Start, Pos - Start)};
scan_quoted_loop(Src, Len, Pos, Line, Col, Quote, Start) ->
    Ch = binary:at(Src, Pos),
    if
        Ch =:= $\\ andalso Pos + 1 < Len ->
            Next = binary:at(Src, Pos + 1),
            case Next of
                $\n -> scan_quoted_loop(Src, Len, Pos + 2, Line + 1, 1, Quote, Start);
                _ -> scan_quoted_loop(Src, Len, Pos + 2, Line, Col + 2, Quote, Start)
            end;
        Ch =:= Quote ->
            End = Pos + 1,
            {End, Line, Col + 1, binary:part(Src, Start, End - Start)};
        Ch =:= $\n ->
            scan_quoted_loop(Src, Len, Pos + 1, Line + 1, 1, Quote, Start);
        true ->
            scan_quoted_loop(Src, Len, Pos + 1, Line, Col + 1, Quote, Start)
    end.

scan_char_lit(Src, Len, Pos, Line, Col) ->
    case Pos + 1 >= Len of
        true ->
            {Pos + 1, Line, Col + 1, <<"$">>};
        false ->
            case binary:at(Src, Pos + 1) of
                $\\ ->
                    case Pos + 2 < Len of
                        true ->
                            case binary:at(Src, Pos + 2) of
                                $\n -> {Pos + 3, Line + 1, 1, binary:part(Src, Pos, 3)};
                                _ -> {Pos + 3, Line, Col + 3, binary:part(Src, Pos, 3)}
                            end;
                        false ->
                            {Pos + 2, Line, Col + 2, binary:part(Src, Pos, 2)}
                    end;
                $\n ->
                    {Pos + 2, Line + 1, 1, binary:part(Src, Pos, 2)};
                _ ->
                    {Pos + 2, Line, Col + 2, binary:part(Src, Pos, 2)}
            end
    end.

scan_ident(Src, Len, Pos) ->
    End = scan_ident_chars(Src, Len, Pos),
    {End, binary:part(Src, Pos, End - Pos)}.

scan_ident_chars(Src, Len, Pos) when Pos < Len ->
    C = binary:at(Src, Pos),
    if
        (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse
        (C >= $0 andalso C =< $9) orelse C =:= $_ orelse C =:= $@ ->
            scan_ident_chars(Src, Len, Pos + 1);
        true -> Pos
    end;
scan_ident_chars(_Src, _Len, Pos) -> Pos.

scan_number(Src, Len, Pos) ->
    End = scan_num_chars(Src, Len, Pos),
    {End, binary:part(Src, Pos, End - Pos)}.

scan_num_chars(Src, Len, Pos) when Pos < Len ->
    C = binary:at(Src, Pos),
    if
        (C >= $0 andalso C =< $9) orelse C =:= $_ orelse C =:= $# orelse C =:= $. ->
            scan_num_chars(Src, Len, Pos + 1);
        true -> Pos
    end;
scan_num_chars(_Src, _Len, Pos) -> Pos.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).
