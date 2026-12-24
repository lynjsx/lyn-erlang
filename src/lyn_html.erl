-module(lyn_html).

-include("lyn.hrl").

-export([
    float_text/1,
    escape/1,
    safe_url/1, safe_url/2,
    element/3,
    fragment/1,
    text/1,
    render_children/1,
    each/1,
    classes/1,
    handler_attr/1,
    is_handler/1,
    new_handler/2
]).

-define(VOID_TAGS, #{
    <<"area">> => true, <<"base">> => true, <<"br">> => true, <<"col">> => true,
    <<"embed">> => true, <<"hr">> => true, <<"img">> => true, <<"input">> => true,
    <<"link">> => true, <<"meta">> => true, <<"param">> => true, <<"source">> => true,
    <<"track">> => true, <<"wbr">> => true
}).

-define(BOOLEAN_ATTRS, #{
    <<"disabled">> => true, <<"checked">> => true, <<"selected">> => true,
    <<"readonly">> => true, <<"required">> => true, <<"multiple">> => true,
    <<"hidden">> => true, <<"open">> => true, <<"autofocus">> => true,
    <<"novalidate">> => true
}).

-define(STRING_BOOLEANS, #{
    <<"draggable">> => true, <<"spellcheck">> => true, <<"contenteditable">> => true
}).

-define(URL_ATTRS, #{
    <<"href">> => true, <<"xlink:href">> => true, <<"src">> => true,
    <<"action">> => true, <<"formaction">> => true, <<"poster">> => true,
    <<"cite">> => true, <<"srcset">> => true
}).

-define(IMAGE_ATTRS, #{
    <<"src">> => true, <<"poster">> => true, <<"srcset">> => true
}).

-define(SAFE_SCHEMES, #{
    <<"http">> => true, <<"https">> => true, <<"mailto">> => true,
    <<"tel">> => true, <<"sms">> => true, <<"blob">> => true
}).

new_handler(CompId, HandlerId) ->
    {lyn_handler, to_bin(CompId), to_bin(HandlerId)}.

is_handler({lyn_handler, _, _}) -> true;
is_handler(_) -> false.

handler_attr(List) when is_list(List) ->
    Parts = lists:filtermap(
        fun({{lyn_handler, CId, HId}, Event}) ->
            {true, <<CId/binary, ":", HId/binary, ":", (to_bin(Event))/binary>>};
           (_) ->
            false
        end,
        List
    ),
    case Parts of
        [] -> undefined;
        _ -> iolist_to_binary(lists:join(<<" ">>, Parts))
    end.

escape(undefined) -> <<>>;
escape(nil) -> <<>>;
escape(null) -> <<>>;
escape(true) -> <<"true">>;
escape(false) -> <<"false">>;
escape(N) when is_integer(N) -> integer_to_binary(N);
escape(F) when is_float(F) -> float_text(F);
escape(B) when is_binary(B) -> escape_bin(B);
escape(A) when is_atom(A) -> escape_bin(atom_to_binary(A, utf8));
escape(L) when is_list(L) ->
    case io_lib:printable_unicode_list(L) of
        true -> escape_bin(unicode:characters_to_binary(L));
        false -> escape_bin(iolist_to_binary(io_lib:format("~p", [L])))
    end;
escape(Other) ->
    escape_bin(iolist_to_binary(io_lib:format("~p", [Other]))).

escape_bin(Bin) ->
    B1 = binary:replace(Bin, <<"&">>, <<"&amp;">>, [global]),
    B2 = binary:replace(B1, <<"<">>, <<"&lt;">>, [global]),
    B3 = binary:replace(B2, <<">">>, <<"&gt;">>, [global]),
    B4 = binary:replace(B3, <<"\"">>, <<"&quot;">>, [global]),
    binary:replace(B4, <<"'">>, <<"&#039;">>, [global]).

safe_url(Url) ->
    safe_url(Url, <<"href">>).

safe_url(undefined, _Attr) -> <<>>;
safe_url(nil, _Attr) -> <<>>;
safe_url(Url0, Attr0) ->
    Url = to_bin(Url0),
    AttrL = string:lowercase(to_bin(Attr0)),
    case AttrL of
        <<"srcset">> ->
            Entries = binary:split(Url, <<",">>, [global]),
            AllSafe = lists:all(
                fun(E) ->
                    T = string:trim(E),
                    case T of
                        <<>> -> true;
                        _ ->
                            [U | _] = re:split(T, <<"\\s+">>, [{parts, 2}]),
                            safe_single_url(U, <<"srcset">>)
                    end
                end,
                Entries
            ),
            case AllSafe of true -> Url; false -> <<"about:blank">> end;
        _ ->
            case safe_single_url(Url, AttrL) of
                true -> Url;
                false -> <<"about:blank">>
            end
    end.

safe_single_url(Url, AttrL) ->
    Bare = re:replace(Url, <<"[\\x00-\\x20\\x7F]+">>, <<>>, [global, {return, binary}]),
    Lower = string:lowercase(Bare),
    case Bare of
        <<>> -> true;
        <<"#", _/binary>> -> true;
        <<"/", _/binary>> -> true;
        <<".", _/binary>> -> true;
        <<"?", _/binary>> -> true;
        _ ->
            case re:run(Lower, <<"^([a-z][a-z0-9+.\\-]*):">>, [{capture, [1], binary}]) of
                nomatch ->
                    true;
                {match, [Scheme]} ->
                    case maps:is_key(Scheme, ?SAFE_SCHEMES) of
                        true -> true;
                        false ->
                            Scheme =:= <<"data">> andalso
                                maps:is_key(AttrL, ?IMAGE_ATTRS) andalso
                                re:run(Bare, <<"^data:image/(png|jpe?g|gif|webp|avif|bmp|x-icon|vnd\\.microsoft\\.icon)[;,]">>, [caseless]) =/= nomatch
                    end
            end
    end.

element(Tag0, Attrs, Children) ->
    Tag = to_bin(Tag0),
    LowerTag = string:lowercase(Tag),
    AttrList0 = normalize_attrs(Attrs),
    {HtmlVal, AttrList1} = pop_attr(AttrList0, <<"html">>),
    {_KeyVal, AttrList2} = pop_attr(AttrList1, <<"key">>),
    {SelOrTaVal, AttrList3} = case LowerTag of
        <<"textarea">> -> pop_attr(AttrList2, <<"value">>);
        <<"select">> -> pop_attr(AttrList2, <<"value">>);
        _ -> {none, AttrList2}
    end,
    AttrList4 = case HtmlVal of
        none -> AttrList3;
        _ -> AttrList3 ++ [{<<"data-pe-html">>, true}]
    end,
    AttrsHtml = iolist_to_binary([render_attr(A) || A <- AttrList4]),
    case maps:is_key(LowerTag, ?VOID_TAGS) of
        true ->
            #lyn_raw{html = <<"<", Tag/binary, AttrsHtml/binary, ">">>};
        false ->
            Inner = case HtmlVal of
                none ->
                    case {LowerTag, SelOrTaVal} of
                        {<<"textarea">>, V} when V =/= none ->
                            %% (browsers leave out the first line break after <textarea>)
                            case control_text(V) of
                                <<C, _/binary>> = Text when C =:= $\n; C =:= $\r -> <<"\n", (escape_bin(Text))/binary>>;
                                Text -> escape_bin(Text)
                            end;
                        {<<"select">>, V} when V =/= none ->
                            RawC = render_children(Children),
                            mark_selected_option(RawC, control_text(V));
                        {<<"style">>, _} ->
                            re:replace(render_children(Children), <<"</style">>, <<"<\\\\/style">>, [global, caseless, {return, binary}]);
                        _ ->
                            render_children(Children)
                    end;
                undefined -> <<>>;
                nil -> <<>>;
                #lyn_raw{html = H} -> H;
                V -> to_bin(V)
            end,
            #lyn_raw{html = <<"<", Tag/binary, AttrsHtml/binary, ">", Inner/binary, "</", Tag/binary, ">">>}
    end.

%% What value={V} shows in a control, as the browser's runtime has it
control_text(false) -> <<>>;
control_text(true) -> <<"1">>;
control_text(V) -> to_bin(V).

fragment(Children) ->
    #lyn_raw{html = render_children(Children)}.

text(undefined) -> <<>>;
text(nil) -> <<>>;
text(null) -> <<>>;
text(false) -> <<>>;
text(true) -> <<>>;
text(#lyn_raw{html = H}) -> H;
text(L) when is_list(L) -> render_children(L);
text(Val) -> escape(Val).

%% A list that is certainly one, as the children between two tags or a comprehension, where `[65]` is the number 65.
%% For a value that may also be text, `render_children/1` takes a list of characters for a string, as Erlang does.
each(List) ->
    #lyn_raw{html = iolist_to_binary([render_children(C) || C <- List])}.

render_children(undefined) -> <<>>;
render_children(nil) -> <<>>;
render_children(null) -> <<>>;
render_children(false) -> <<>>;
render_children(true) -> <<>>;
render_children(#lyn_raw{html = H}) -> H;
render_children([]) -> <<>>;
render_children(L) when is_list(L) ->
    case io_lib:printable_unicode_list(L) of
        true -> escape_bin(unicode:characters_to_binary(L));
        false -> iolist_to_binary([render_children(C) || C <- L])
    end;
render_children(Val) ->
    escape(Val).

classes(List) when is_list(List) ->
    Parts = lists:filtermap(
        fun(Item) ->
            case Item of
                undefined -> false;
                nil -> false;
                false -> false;
                <<>> -> false;
                B when is_binary(B) ->
                    case string:trim(B) of
                        <<>> -> false;
                        T -> {true, T}
                    end;
                {Name, Cond} ->
                    case truthy_attr(Cond) of
                        true -> {true, to_bin(Name)};
                        false -> false
                    end;
                M when is_map(M) ->
                    T = token_list_map(M),
                    case T of <<>> -> false; _ -> {true, T} end;
                L when is_list(L) ->
                    case io_lib:printable_unicode_list(L) of
                        true ->
                            case string:trim(unicode:characters_to_binary(L)) of
                                <<>> -> false;
                                T -> {true, T}
                            end;
                        false ->
                            T = classes(L),
                            case T of <<>> -> false; _ -> {true, T} end
                    end;
                _ -> false
            end
        end,
        List
    ),
    iolist_to_binary(lists:join(<<" ">>, Parts));
classes(Map) when is_map(Map) ->
    token_list_map(Map);
classes(Bin) when is_binary(Bin) ->
    string:trim(Bin);
classes(_) ->
    <<>>.

normalize_attrs(M) when is_map(M) ->
    [{to_bin(K), V} || {K, V} <- lyn_maps:to_list(M)];
normalize_attrs(L) when is_list(L) ->
    [{to_bin(K), V} || {K, V} <- L];
normalize_attrs(_) ->
    [].

pop_attr(List, Key) ->
    pop_attr(List, Key, none, []).

pop_attr([], _Key, Found, Acc) ->
    {Found, lists:reverse(Acc)};
pop_attr([{K, V} | Rest], Key, Found, Acc) ->
    case string:lowercase(K) =:= Key of
        true -> pop_attr(Rest, Key, V, Acc);
        false -> pop_attr(Rest, Key, Found, [{K, V} | Acc])
    end.

render_attr({_, undefined}) -> <<>>;
render_attr({_, nil}) -> <<>>;
render_attr({_, null}) -> <<>>;
render_attr({_, {lyn_handler, _, _}}) -> <<>>;
render_attr({RawName, Val}) ->
    Name = case RawName of
        <<"className">> -> <<"class">>;
        <<"htmlFor">> -> <<"for">>;
        Other -> Other
    end,
    Lower = string:lowercase(Name),
    IsOn = case Lower of <<"on", _/binary>> -> true; _ -> false end,
    ValidName = re:run(Name, <<"^[A-Za-z_:][A-Za-z0-9_.\\-:]*\\z">>) =/= nomatch,
    if
        IsOn orelse Lower =:= <<"srcdoc">> orelse (not ValidName) ->
            <<>>;
        true ->
            case maps:is_key(Lower, ?BOOLEAN_ATTRS) of
                true ->
                    case truthy_attr(Val) of
                        true -> <<" ", Name/binary>>;
                        false -> <<>>
                    end;
                false ->
                    IsAria = case Lower of <<"aria-", _/binary>> -> true; _ -> false end,
                    case maps:is_key(Lower, ?STRING_BOOLEANS) orelse IsAria of
                        true ->
                            case Val of
                                true -> <<" ", Name/binary, "=\"true\"">>;
                                false -> <<" ", Name/binary, "=\"false\"">>;
                                _ -> <<" ", Name/binary, "=\"", (escape(Val))/binary, "\"">>
                            end;
                        false ->
                            render_normal_attr(Name, Lower, Val)
                    end
            end
    end.

render_normal_attr(<<"style">>, <<"style">>, Val) when is_map(Val) ->
    Css = iolist_to_binary([
        <<(css_escape(to_bin(K)))/binary, ":", (css_escape(to_bin(V)))/binary, ";">>
        || {K, V} <- lyn_maps:to_list(Val),
           V =/= undefined, V =/= nil, V =/= false, V =/= <<>>
    ]),
    case Css of
        <<>> -> <<>>;
        _ -> <<" style=\"", (escape_bin(Css))/binary, "\"">>
    end;
render_normal_attr(Name, _Lower, Val) when is_map(Val) ->
    case token_list_map(Val) of
        <<>> -> <<>>;
        T -> <<" ", Name/binary, "=\"", (escape_bin(T))/binary, "\"">>
    end;
render_normal_attr(Name, Lower, Val) when is_list(Val) ->
    case io_lib:printable_unicode_list(Val) of
        true ->
            render_scalar_attr(Name, Lower, unicode:characters_to_binary(Val));
        false ->
            case classes(Val) of
                <<>> -> <<>>;
                T -> <<" ", Name/binary, "=\"", (escape_bin(T))/binary, "\"">>
            end
    end;
render_normal_attr(Name, Lower, Val) ->
    render_scalar_attr(Name, Lower, Val).

render_scalar_attr(Name, Lower, Val) ->
    case maps:is_key(Lower, ?URL_ATTRS) of
        true ->
            Cleaned = safe_url(Val, Lower),
            <<" ", Name/binary, "=\"", (escape_bin(Cleaned))/binary, "\"">>;
        false ->
            case Val of
                false -> <<>>;
                true -> <<" ", Name/binary>>;
                _ -> <<" ", Name/binary, "=\"", (escape(Val))/binary, "\"">>
            end
    end.

css_escape(Bin) ->
    re:replace(Bin, <<"[;{}\r\n]+">>, <<>>, [global, {return, binary}]).

token_list_map(M) ->
    Keys = [to_bin(K) || {K, V} <- lyn_maps:to_list(M), truthy_attr(V)],
    iolist_to_binary(lists:join(<<" ">>, Keys)).

truthy_attr(undefined) -> false;
truthy_attr(nil) -> false;
truthy_attr(null) -> false;
truthy_attr(false) -> false;
truthy_attr(<<>>) -> false;
truthy_attr(0) -> false;
truthy_attr(_) -> true.

mark_selected_option(Html, <<>>) ->
    Html;
mark_selected_option(Html, Val) ->
    EscVal = escape_bin(Val),
    Pattern = <<"(<option\\b[^>]*\\bvalue=\"", (re_escape(EscVal))/binary, "\"[^>]*)(>)">>,
    re:replace(Html, Pattern, <<"\\1 selected\\2">>, [caseless, {return, binary}]).

re_escape(Bin) ->
    re:replace(Bin, <<"([.\\\\+*?\\[\\^\\]$(){}=!<>|:\\-])">>, <<"\\\\\\1">>, [global, {return, binary}]).

to_bin(undefined) -> <<>>;
to_bin(nil) -> <<>>;
to_bin(null) -> <<>>;
to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(I) when is_integer(I) -> integer_to_binary(I);
to_bin(F) when is_float(F) -> float_text(F);
to_bin(L) when is_list(L) ->
    case io_lib:printable_unicode_list(L) of
        true -> unicode:characters_to_binary(L);
        false -> iolist_to_binary(L)
    end;
to_bin(Other) -> iolist_to_binary(io_lib:format("~p", [Other])).

%% A float as pages show it, the same from the server and the browser (which has one kind of number): a whole number
%% without `.0`, others with at most 14 digits, so 0.1 + 0.2 is 0.3. Use float_to_binary/2 for another form.
float_text(F) when trunc(F) == F, abs(F) < 9223372036854775808.0 ->
    case F == 0 andalso <<F/float>> =/= <<0.0/float>> of
        true -> <<"-0">>;
        false -> integer_to_binary(trunc(F))
    end;
float_text(F) ->
    [Mantissa, ExpText] = string:split(lists:flatten(io_lib:format("~.13e", [F])), "e"),
    case list_to_integer(ExpText) of
        E when E >= -4, E < 14 ->
            trim_zeros(float_to_list(F, [{decimals, 13 - E}]));
        E ->
            Digits = trim_zeros(Mantissa),
            iolist_to_binary([Digits, [".0" || binary:match(Digits, <<".">>) =:= nomatch], "E", case E < 0 of true -> "-"; false -> "+" end,
                integer_to_list(abs(E))])
    end.

%% "1.2300" -> "1.23", "5.000" -> "5"
trim_zeros(Text) ->
    case lists:member($., Text) of
        true -> iolist_to_binary(string:trim(string:trim(Text, trailing, "0"), trailing, "."));
        false -> list_to_binary(Text)
    end.
