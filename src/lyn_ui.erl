-module(lyn_ui).

-export([
    z_index/1, z_index/2,
    z_index_next/1,
    z_index_current/1,
    z_index_release/2,
    z_reset/0,
    classes/1,
    csrf_input/0,
    number_format/1, number_format/2, number_format/4,
    slugify/1,
    humanize/1,
    to_string/1,
    trim/1, strtolower/1, strtoupper/1, strlen/1,
    str_contains/2, str_starts_with/2, str_ends_with/2,
    sprintf/1, sprintf/2, sprintf/3, sprintf/4, sprintf/5, sprintf/6,
    json_encode/1, json_decode/1,
    rawurlencode/1, escape_html/1,
    is_allowed/1
]).

-define(LAYERS, #{
    <<"base">> => 0,
    <<"sticky">> => 100,
    <<"dropdown">> => 200,
    <<"overlay">> => 300,
    <<"drawer">> => 400,
    <<"modal">> => 500,
    <<"popover">> => 600,
    <<"toast">> => 700,
    <<"tooltip">> => 800
}).

z_index(Layer) ->
    z_index(Layer, 0).

z_index(Layer, Offset) ->
    Base = maps:get(to_bin(Layer), ?LAYERS, 0),
    Base + Offset.

z_index_next(Layer) ->
    Key = to_bin(Layer),
    Base = maps:get(Key, ?LAYERS, 0),
    Stacks = lyn_state:get_req(z_stacks, #{}),
    Stack = maps:get(Key, Stacks, []),
    Top = case Stack of [] -> Base; _ -> lists:max(Stack) end,
    Val = Top + 1,
    lyn_state:put_req(z_stacks, Stacks#{Key => Stack ++ [Val]}),
    Val.

z_index_current(Layer) ->
    Key = to_bin(Layer),
    Base = maps:get(Key, ?LAYERS, 0),
    Stacks = lyn_state:get_req(z_stacks, #{}),
    case maps:get(Key, Stacks, []) of
        [] -> Base;
        Stack -> lists:max(Stack)
    end.

z_index_release(Layer, Val) ->
    Key = to_bin(Layer),
    Stacks = lyn_state:get_req(z_stacks, #{}),
    case maps:get(Key, Stacks, []) of
        [] -> false;
        Stack ->
            case lists:member(Val, Stack) of
                true ->
                    lyn_state:put_req(z_stacks, Stacks#{Key => lists:delete(Val, Stack)}),
                    true;
                false ->
                    false
            end
    end.

z_reset() ->
    lyn_state:delete_req(z_stacks),
    ok.

classes(Arg) ->
    lyn_html:classes(Arg).

csrf_input() ->
    Tok = lyn_auth:csrf_token(),
    lyn_html:element(<<"input">>, [{<<"type">>, <<"hidden">>}, {<<"name">>, <<"_csrf">>}, {<<"value">>, Tok}], []).

number_format(Num) ->
    number_format(Num, 0, <<".">>, <<",">>).

number_format(Num, Decimals) ->
    number_format(Num, Decimals, <<".">>, <<",">>).

number_format(Num, Decimals, DecPt, ThousandsSep) ->
    N = case Num of
        I when is_integer(I) -> float(I);
        F when is_float(F) -> F;
        B when is_binary(B) ->
            try binary_to_float(B) catch _:_ ->
                try float(binary_to_integer(B)) catch _:_ -> 0.0 end
            end;
        _ -> 0.0
    end,
    D = max(0, Decimals),
    Neg = if N < 0 -> <<"-">>; true -> <<>> end,
    Abs = abs(N),
    Fmt = if
        D =:= 0 -> integer_to_binary(round(Abs));
        true -> iolist_to_binary(io_lib:format("~.*f", [D, Abs]))
    end,
    case binary:split(Fmt, <<".">>) of
        [IntPart, FracPart] ->
            <<Neg/binary, (group_thousands(IntPart, to_bin(ThousandsSep)))/binary, (to_bin(DecPt))/binary, FracPart/binary>>;
        [IntPart] ->
            <<Neg/binary, (group_thousands(IntPart, to_bin(ThousandsSep)))/binary>>
    end.

group_thousands(Bin, Sep) ->
    Rev = lists:reverse(binary_to_list(Bin)),
    Grouped = group3(Rev, []),
    iolist_to_binary(lists:join(Sep, Grouped)).

group3([], Acc) -> Acc;
group3([A, B, C | Rest], Acc) -> group3(Rest, [[C, B, A] | Acc]);
group3(Rem, Acc) -> [lists:reverse(Rem) | Acc].

slugify(S) ->
    Low = string:lowercase(to_bin(S)),
    R1 = re:replace(Low, <<"[^a-z0-9]+">>, <<"-">>, [global, {return, binary}]),
    R2 = re:replace(R1, <<"^-+|-+$">>, <<>>, [global, {return, binary}]),
    case R2 of
        <<>> -> <<"general">>;
        _ -> R2
    end.

humanize(S) ->
    B = to_bin(S),
    B1 = re:replace(B, <<"([a-z])([A-Z])">>, <<"\\1 \\2">>, [global, {return, binary}]),
    B2 = string:trim(re:replace(B1, <<"[_.-]+">>, <<" ">>, [global, {return, binary}])),
    Words = binary:split(B2, <<" ">>, [global, trim_all]),
    Cap = [capitalize_word(W) || W <- Words],
    iolist_to_binary(lists:join(<<" ">>, Cap)).

capitalize_word(<<>>) -> <<>>;
capitalize_word(<<C, Rest/binary>>) when C >= $a, C =< $z -> <<(C - 32), Rest/binary>>;
capitalize_word(W) -> W.

%% The text functions that browser code has too (runtime/erlang.js), so that a first render gives the same
to_string(V) -> lyn:to_bin(V).

trim(S) -> string:trim(lyn:to_bin(S)).
strtolower(S) -> string:lowercase(lyn:to_bin(S)).
strtoupper(S) -> string:uppercase(lyn:to_bin(S)).

%% Bytes, as in PHP; string:length/1 counts characters
strlen(S) -> byte_size(lyn:to_bin(S)).

str_contains(S, Part) ->
    Needle = lyn:to_bin(Part),
    Needle =:= <<>> orelse binary:match(lyn:to_bin(S), Needle) =/= nomatch.

str_starts_with(S, Part) -> binary:longest_common_prefix([lyn:to_bin(S), lyn:to_bin(Part)]) =:= byte_size(lyn:to_bin(Part)).
str_ends_with(S, Part) -> binary:longest_common_suffix([lyn:to_bin(S), lyn:to_bin(Part)]) =:= byte_size(lyn:to_bin(Part)).

json_encode(V) -> lyn_json:encode(V).

%% `undefined` for text that isn't JSON
json_decode(S) ->
    case lyn_json:decode_safe(lyn:to_bin(S)) of
        {ok, null} -> undefined;
        {ok, V} -> V;
        _ -> undefined
    end.

rawurlencode(S) -> uri_string:quote(lyn:to_bin(S)).
escape_html(S) -> lyn_html:escape(lyn:to_bin(S)).
is_allowed(Permission) -> lyn_permissions:allowed(Permission).

%% `%s`, `%d`, `%f`, `%x`, `%X`, `%o` and `%%`, with width, `-`, `0` and precision: sprintf(<<"%05.2f">>, 3.14159)
sprintf(F) -> format(lyn:to_bin(F), []).
sprintf(F, A) -> format(lyn:to_bin(F), [A]).
sprintf(F, A, B) -> format(lyn:to_bin(F), [A, B]).
sprintf(F, A, B, C) -> format(lyn:to_bin(F), [A, B, C]).
sprintf(F, A, B, C, D) -> format(lyn:to_bin(F), [A, B, C, D]).
sprintf(F, A, B, C, D, E) -> format(lyn:to_bin(F), [A, B, C, D, E]).

format(F, Args) ->
    case re:run(F, <<"^(.*?)%([-+ #0]*)([0-9]*)(?:\\.([0-9]+))?([dfsxXoq%])(.*)$">>, [{capture, all_but_first, binary}, unicode, dotall]) of
        nomatch -> F;
        {match, [Before, _, _, _, <<"%">>, Rest]} -> <<Before/binary, "%", (format(Rest, Args))/binary>>;
        {match, [Before, Flags, Width, Prec, Conv, Rest]} ->
            {Arg, Args1} = case Args of [A | T] -> {A, T}; [] -> {undefined, []} end,
            Text = pad(convert(Conv, Prec, Arg), Flags, Width),
            <<Before/binary, Text/binary, (format(Rest, Args1))/binary>>
    end.

convert(<<"d">>, _, V) -> integer_to_binary(trunc(number(V)));
convert(<<"f">>, <<>>, V) -> convert(<<"f">>, <<"6">>, V);
convert(<<"f">>, P, V) -> float_to_binary(float(number(V)), [{decimals, binary_to_integer(P)}]);
convert(<<"x">>, _, V) -> string:lowercase(integer_to_binary(trunc(number(V)) band 16#FFFFFFFF, 16));
convert(<<"X">>, _, V) -> integer_to_binary(trunc(number(V)) band 16#FFFFFFFF, 16);
convert(<<"o">>, _, V) -> integer_to_binary(trunc(number(V)) band 16#FFFFFFFF, 8);
convert(<<"q">>, _, V) -> lyn_json:encode(lyn:to_bin(V));
convert(<<"s">>, <<>>, V) -> lyn:to_bin(V);
convert(<<"s">>, P, V) -> string:slice(lyn:to_bin(V), 0, binary_to_integer(P)).

number(N) when is_number(N) -> N;
number(B) when is_binary(B) ->
    case string:to_float(B) of
        {F, <<>>} -> F;
        _ -> case string:to_integer(B) of {I, <<>>} -> I; _ -> 0 end
    end;
number(true) -> 1;
number(_) -> 0.

pad(Text, _, <<>>) -> Text;
pad(Text, Flags, Width) ->
    Left = binary:match(Flags, <<"-">>) =/= nomatch,
    Char = case not Left andalso binary:match(Flags, <<"0">>) =/= nomatch of true -> $0; false -> $\s end,
    Dir = case Left of true -> trailing; false -> leading end,
    unicode:characters_to_binary(string:pad(Text, binary_to_integer(Width), Dir, Char)).

to_bin(V) -> lyn:to_bin(V).
