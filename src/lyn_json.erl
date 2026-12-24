-module(lyn_json).

-include("lyn.hrl").

-export([encode/1, encode_pretty/1, encode_safe_script/1, exact/1, decode/1, decode_safe/1, within_depth/2, normalize/1, sanitize_utf8/1]).

%% Encode Erlang term to UTF-8 JSON binary.
%% Uses OTP 27+ built-in `json` module with safe normalization for undefined/nil/atoms/records/tuples.
-spec encode(term()) -> binary().
encode(Term) ->
    iolist_to_binary(json:encode(normalize(Term), fun value/2)).

%% (maps in the order the browser's json_encode has)
value(M, Encode) when is_map(M) -> json:encode_key_value_list(lyn_maps:to_list(M), Encode);
value(V, Encode) -> json:encode_value(V, Encode).

-spec encode_pretty(term()) -> binary().
encode_pretty(Term) ->
    iolist_to_binary(json:format(normalize(Term), #{indent => 2})).

%% H-27: Safe JSON encoding for embedded <script> tags:
%% Escapes <, >, &, ', U+2028, U+2029 and invalid UTF-8 bytes so state never causes XSS or HTTP 500.
-spec encode_safe_script(term()) -> binary().
encode_safe_script(Term) ->
    Bin = encode(Term),
    B1 = binary:replace(Bin, <<"<">>, <<"\\u003c">>, [global]),
    B2 = binary:replace(B1, <<">">>, <<"\\u003e">>, [global]),
    B3 = binary:replace(B2, <<"&">>, <<"\\u0026">>, [global]),
    B4 = binary:replace(B3, <<"'">>, <<"\\u0027">>, [global]),
    B5 = binary:replace(B4, <<16#E2, 16#80, 16#A8>>, <<"\\u2028">>, [global]),
    binary:replace(B5, <<16#E2, 16#80, 16#A9>>, <<"\\u2029">>, [global]).

-define(MAX_NUMBER, 9007199254740991).

%% The same with the whole numbers that JavaScript would round (past 9007199254740991, either way) as texts: rows with
%% large ids, for example. SQLite finds a row by such a text too.
-spec exact(term()) -> term().
exact(N) when is_integer(N), N > ?MAX_NUMBER orelse N < -?MAX_NUMBER -> integer_to_binary(N);
exact(L) when is_list(L) -> [exact(V) || V <- L];
exact(M) when is_map(M) -> maps:map(fun(_, V) -> exact(V) end, M);
exact(V) -> V.

-spec decode(binary() | string()) -> term().
decode(Bin) when is_binary(Bin) ->
    %% (a key that stands twice has its last value, as in browsers and in every other Lyn port)
    Last = #{object_finish => fun(Pairs, Around) -> {maps:from_list(lists:reverse(Pairs)), Around} end},
    {Value, ok, Rest} = json:decode(Bin, ok, Last),
    case lyn_bytes:trim(Rest) of
        <<>> -> Value;
        <<C, _/binary>> -> error({invalid_byte, C})
    end;
decode(List) when is_list(List) ->
    decode(unicode:characters_to_binary(List)).

-spec decode_safe(binary() | string()) -> {ok, term()} | {error, term()}.
decode_safe(Data) ->
    try
        {ok, decode(Data)}
    catch
        _:Reason -> {error, Reason}
    end.

%% Is the text nested at most `Max` deep? Only counts brackets outside strings; the decoder checks the rest.
-spec within_depth(binary(), pos_integer()) -> boolean().
within_depth(Bin, Max) -> depth(Bin, 0, Max).

depth(_, D, Max) when D > Max -> false;
depth(<<>>, _, _) -> true;
depth(<<$", R/binary>>, D, Max) -> in_string(R, D, Max);
depth(<<C, R/binary>>, D, Max) when C =:= $[; C =:= ${ -> depth(R, D + 1, Max);
depth(<<C, R/binary>>, D, Max) when C =:= $]; C =:= $} -> depth(R, D - 1, Max);
depth(<<_, R/binary>>, D, Max) -> depth(R, D, Max).

in_string(<<$\\, _, R/binary>>, D, Max) -> in_string(R, D, Max);
in_string(<<$", R/binary>>, D, Max) -> depth(R, D, Max);
in_string(<<_, R/binary>>, D, Max) -> in_string(R, D, Max);
in_string(<<>>, _, _) -> true.

normalize(undefined) -> null;
normalize(nil) -> null;
normalize(null) -> null;
normalize(true) -> true;
normalize(false) -> false;
normalize(N) when is_integer(N) -> N;
normalize(F) when is_float(F) -> F;
normalize(B) when is_binary(B) -> sanitize_utf8(B);
normalize(A) when is_atom(A) -> atom_to_binary(A, utf8);
normalize(#lyn_raw{html = H}) -> sanitize_utf8(H);
normalize(Map) when is_map(Map) ->
    maps:fold(
        fun(K, V, Acc) ->
            KeyBin = key_to_bin(K),
            Acc#{KeyBin => normalize(V)}
        end,
        #{},
        Map
    );
normalize(List) when is_list(List) ->
    [normalize(E) || E <- List];
normalize(Tuple) when is_tuple(Tuple) ->
    [normalize(E) || E <- tuple_to_list(Tuple)];
normalize(Other) ->
    iolist_to_binary(io_lib:format("~p", [Other])).

key_to_bin(K) when is_binary(K) -> sanitize_utf8(K);
key_to_bin(K) when is_atom(K) -> atom_to_binary(K, utf8);
key_to_bin(K) when is_integer(K) -> integer_to_binary(K);
key_to_bin(K) when is_list(K) -> unicode:characters_to_binary(K);
key_to_bin(K) -> iolist_to_binary(io_lib:format("~p", [K])).

%% Bytes that aren't UTF-8 are replaced, each by the replacement character
sanitize_utf8(Bin) ->
    case unicode:characters_to_binary(Bin) of
        Bin -> Bin;
        _ -> iolist_to_binary(utf8_parts(Bin, Bin, 0, 0))
    end.

%% (in one walk: unicode:characters_to_binary/1 copies the rest at every bad byte, which takes minutes for a megabyte of them)
utf8_parts(<<C/utf8, Rest/binary>>, Bin, From, Length) ->
    utf8_parts(Rest, Bin, From, Length + if C < 16#80 -> 1; C < 16#800 -> 2; C < 16#10000 -> 3; true -> 4 end);
utf8_parts(<<>>, Bin, From, Length) -> [binary:part(Bin, From, Length)];
utf8_parts(<<_, Rest/binary>> = Bad, Bin, From, Length) ->
    Good = binary:part(Bin, From, Length),
    case byte_size(Bad) < 4 andalso unicode:characters_to_binary(Bad) of
        %% (a character that is cut off at the end is one)
        {incomplete, <<>>, _} -> [Good, <<16#EF, 16#BF, 16#BD>>];
        _ -> [Good, <<16#EF, 16#BF, 16#BD>> | utf8_parts(Rest, Bin, From + Length + 1, 0)]
    end.
