-module(lyn_validation).

%% Declarative input validation with structured field errors (`validate/2`, `validate!/2`).
%% Rules: required, nullable, string, integer, float, boolean, email, url, array,
%%        {min, N}, {max, N}, {between, A, B}, {in, List}, {not_in, List},
%%        {regex, Pattern}, confirmed, {unique, Table, Col}, {exists, Table, Col}.
%% min, max and between count the characters of a text and the items of a list, and compare the value of a number;
%% next to integer or float, a text such as <<"150">> (from a form) is a number too. A rule that isn't one is an error.
%% {ok, Clean} holds the fields that have rules, and no others.

-export([
    validate/2,
    validate_or_throw/2
]).

validate(Data, Rules) when is_map(Data), is_map(Rules) ->
    Errors = maps:fold(
        fun(Field0, FieldRules0, Acc) ->
            Field = to_bin(Field0),
            FieldRules = normalize_rules(FieldRules0),
            Val = lookup_field(Field, Data),
            case check_field(Field, Val, FieldRules, Data) of
                [] -> Acc;
                Errs -> Acc#{Field => Errs}
            end
        end,
        #{},
        Rules
    ),
    case maps:size(Errors) of
        0 ->
            Names = [to_bin(F) || F <- maps:keys(Rules)],
            {ok, maps:filter(fun(K, _) -> lists:member(to_bin(K), Names) end, Data)};
        _ -> {error, Errors}
    end.

validate_or_throw(Data, Rules) ->
    case validate(Data, Rules) of
        {ok, Clean} -> Clean;
        {error, Errors} -> lyn_rpc_error:validation(Errors)
    end.

normalize_rules(Bin) when is_binary(Bin) ->
    [parse_rule_str(string:trim(R)) || R <- binary:split(Bin, <<"|">>, [global, trim_all])];
normalize_rules(List) when is_list(List) ->
    [case R of B when is_binary(B) -> parse_rule_str(B); _ -> R end || R <- List];
normalize_rules(Rule) ->
    [Rule].

parse_rule_str(<<"required">>) -> required;
parse_rule_str(<<"nullable">>) -> nullable;
parse_rule_str(<<"string">>) -> string;
parse_rule_str(<<"integer">>) -> integer;
parse_rule_str(<<"int">>) -> integer;
parse_rule_str(<<"float">>) -> float;
parse_rule_str(<<"number">>) -> float;
parse_rule_str(<<"boolean">>) -> boolean;
parse_rule_str(<<"bool">>) -> boolean;
parse_rule_str(<<"email">>) -> email;
parse_rule_str(<<"url">>) -> url;
parse_rule_str(<<"array">>) -> array;
parse_rule_str(<<"confirmed">>) -> confirmed;
parse_rule_str(<<"min:", N/binary>>) -> {min, binary_to_integer(N)};
parse_rule_str(<<"max:", N/binary>>) -> {max, binary_to_integer(N)};
parse_rule_str(<<"in:", Rest/binary>>) -> {in, binary:split(Rest, <<",">>, [global, trim_all])};
parse_rule_str(<<"not_in:", Rest/binary>>) -> {not_in, binary:split(Rest, <<",">>, [global, trim_all])};
parse_rule_str(<<"regex:", Pat/binary>>) -> {regex, Pat};
parse_rule_str(<<"unique:", Rest/binary>>) ->
    case binary:split(Rest, <<",">>) of
        [T, C] -> {unique, T, C};
        [T] -> {unique, T, <<"id">>}
    end;
parse_rule_str(<<"exists:", Rest/binary>>) ->
    case binary:split(Rest, <<",">>) of
        [T, C] -> {exists, T, C};
        [T] -> {exists, T, <<"id">>}
    end;
parse_rule_str(Other) -> error({unknown_rule, Other}).

check_field(Field, Val, Rules, Data) ->
    IsEmpty = is_empty(Val),
    IsNullable = lists:member(nullable, Rules),
    IsReq = lists:member(required, Rules),
    if
        IsEmpty andalso IsReq ->
            [<<Field/binary, " is required">>];
        IsEmpty andalso (IsNullable orelse not IsReq) ->
            [];
        true ->
            Size = measure(Val, lists:member(integer, Rules) orelse lists:member(float, Rules)),
            lists:filtermap(
                fun(Rule) ->
                    case check_rule(Field, case is_size_rule(Rule) of true -> Size; false -> Val end, Rule, Data) of
                        ok -> false;
                        {error, Msg} -> {true, Msg}
                    end
                end,
                Rules
            )
    end.

check_rule(_F, _V, required, _) -> ok;
check_rule(_F, _V, nullable, _) -> ok;
check_rule(_F, V, string, _) when is_binary(V) -> ok;
check_rule(F, _, string, _) -> {error, <<F/binary, " must be a string">>};
check_rule(_F, V, integer, _) when is_integer(V) -> ok;
check_rule(F, V, integer, _) when is_binary(V) ->
    try _ = binary_to_integer(V), ok catch _:_ -> {error, <<F/binary, " must be an integer">>} end;
check_rule(F, _, integer, _) -> {error, <<F/binary, " must be an integer">>};
check_rule(_F, V, float, _) when is_number(V) -> ok;
check_rule(F, V, float, _) when is_binary(V) ->
    try _ = binary_to_float(V), ok catch _:_ ->
        try _ = binary_to_integer(V), ok catch _:_ -> {error, <<F/binary, " must be a number">>} end
    end;
check_rule(F, _, float, _) -> {error, <<F/binary, " must be a number">>};
check_rule(_F, V, boolean, _) when is_boolean(V) -> ok;
check_rule(F, _, boolean, _) -> {error, <<F/binary, " must be a boolean">>};
check_rule(_F, V, array, _) when is_list(V) -> ok;
check_rule(F, _, array, _) -> {error, <<F/binary, " must be a list">>};
check_rule(F, V, email, _) when is_binary(V) ->
    case re:run(V, <<"^[^@\\s]+@[^@\\s]+\\.[^@\\s]+\\z">>) of
        {match, _} -> ok;
        nomatch -> {error, <<F/binary, " must be a valid email address">>}
    end;
check_rule(F, _, email, _) -> {error, <<F/binary, " must be a valid email address">>};
check_rule(F, V, url, _) when is_binary(V) ->
    case re:run(V, <<"^https?://[^\\s]+\\z">>, [caseless]) of
        {match, _} -> ok;
        nomatch -> {error, <<F/binary, " must be a valid URL">>}
    end;
check_rule(F, _, url, _) -> {error, <<F/binary, " must be a valid URL">>};
check_rule(F, Sz, {min, N}, _) ->
    case Sz >= N of
        true -> ok;
        false -> {error, iolist_to_binary(io_lib:format("~s must be at least ~p", [F, N]))}
    end;
check_rule(F, Sz, {max, N}, _) ->
    case Sz =< N of
        true -> ok;
        false -> {error, iolist_to_binary(io_lib:format("~s must be at most ~p", [F, N]))}
    end;
check_rule(F, Sz, {between, A, B}, _) ->
    case Sz >= A andalso Sz =< B of
        true -> ok;
        false -> {error, iolist_to_binary(io_lib:format("~s must be between ~p and ~p", [F, A, B]))}
    end;
check_rule(F, V, {in, Allowed}, _) ->
    VB = to_bin(V),
    case lists:member(V, Allowed) orelse lists:member(VB, [to_bin(X) || X <- Allowed]) of
        true -> ok;
        false -> {error, <<F/binary, " has an invalid value">>}
    end;
check_rule(F, V, {not_in, Denied}, _) ->
    VB = to_bin(V),
    case lists:member(V, Denied) orelse lists:member(VB, [to_bin(X) || X <- Denied]) of
        true -> {error, <<F/binary, " is not allowed">>} ;
        false -> ok
    end;
check_rule(F, V, {regex, Pat}, _) when is_binary(V) ->
    case re:run(V, Pat) of
        {match, _} -> ok;
        nomatch -> {error, <<F/binary, " format is invalid">>}
    end;
check_rule(F, _, {regex, _}, _) -> {error, <<F/binary, " format is invalid">>};
check_rule(F, V, confirmed, Data) ->
    Conf = lookup_field(<<F/binary, "_confirmation">>, Data),
    case V =:= Conf of
        true -> ok;
        false -> {error, <<F/binary, " confirmation does not match">>}
    end;
check_rule(F, V, {unique, Table, Col}, _) ->
    Count = lyn_query:count(lyn_query:where(lyn_query:from(Table), Col, V)),
    case Count of
        0 -> ok;
        _ -> {error, <<F/binary, " has already been taken">>}
    end;
check_rule(F, V, {exists, Table, Col}, _) ->
    Count = lyn_query:count(lyn_query:where(lyn_query:from(Table), Col, V)),
    case Count > 0 of
        true -> ok;
        false -> {error, <<F/binary, " does not exist">>}
    end;
check_rule(_, _, Other, _) ->
    error({unknown_rule, Other}).

is_size_rule({R, _}) -> R =:= min orelse R =:= max;
is_size_rule({between, _, _}) -> true;
is_size_rule(_) -> false.

measure(V, true) when is_binary(V) ->
    try binary_to_integer(V) catch _:_ -> try binary_to_float(V) catch _:_ -> characters(V) end end;
measure(V, _) when is_binary(V) -> characters(V);
measure(V, _) when is_number(V) -> V;
measure(V, _) when is_list(V) -> length(V);
measure(_, _) -> 0.

%% (a form can send bytes that aren't text: each counts)
characters(V) -> try string:length(V) catch error:_ -> byte_size(V) end.

is_empty(undefined) -> true;
is_empty(nil) -> true;
is_empty(null) -> true;
is_empty(<<>>) -> true;
is_empty(B) when is_binary(B) -> lyn_bytes:trim(B) =:= <<>>;
is_empty([]) -> true;
is_empty(_) -> false.

lookup_field(FieldBin, Data) ->
    case maps:find(FieldBin, Data) of
        {ok, V} -> V;
        error ->
            try
                A = binary_to_existing_atom(FieldBin, utf8),
                maps:get(A, Data, undefined)
            catch
                _:_ -> undefined
            end
    end.

to_bin(undefined) -> <<>>;
to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(I) when is_integer(I) -> integer_to_binary(I);
to_bin(F) when is_float(F) -> float_to_binary(F, [short]);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
