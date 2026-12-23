-module(lyn_token_rewrite).

%% Token-level preprocessor for `.lyne` files using OTP's `erl_scan`:
%% 1. Rewrites standalone state assignments `Var := Expr` (outside `#{...}` map literals/updates)
%%    into `lyn_set_state(Var, Expr)` so `erl_parse` yields clean standard Erlang AST.
%% 2. Rewrites dotted property/method accesses `Expr.prop` and `Expr.method(Args)` (where
%%    `erl_scan` emits `{'.', L}` rather than `{dot, L}`) into `lyn:prop(Expr, prop)` and
%%    `lyn:mcall(Expr, method, [Args])`.
%% 3. Rewrites JS arrow shorthands `() => Expr`, `(E) => Expr`, `E => Expr` inside JSX `{...}`
%%    expression strings into `fun() -> Expr end`, `fun(E) -> Expr end`.
%% 4. Splits a scanned token list into Erlang forms cleanly and parses expressions/forms.

-export([
    parse_forms/2,
    parse_expr/3,
    rewrite_tokens/1
]).

parse_forms(CodeBin, File) ->
    Str = unicode:characters_to_list(CodeBin, utf8),
    case erl_scan:string(Str, {1, 1}) of
        {ok, Tokens, _EndLoc} ->
            Rewritten = rewrite_tokens(Tokens),
            FormToks = split_forms(Rewritten),
            parse_all_forms(FormToks, File, []);
        {error, {Loc, Mod, Err}, _} ->
            {Line, Col} = loc_to_lc(Loc),
            Msg = iolist_to_binary(Mod:format_error(Err)),
            lyn_compile_error:raise(Msg, File, Line, Col)
    end.

parse_expr(CodeBin0, File, BaseLine) ->
    Trimmed = string:trim(CodeBin0, leading),
    CodeBin = preprocess_arrows(string:trim(Trimmed, trailing)),
    Str = unicode:characters_to_list(CodeBin, utf8) ++ ".",
    %% (the expression may start on a later line than its `{`)
    Skipped = length(binary:matches(binary:part(CodeBin0, 0, byte_size(CodeBin0) - byte_size(Trimmed)), <<"\n">>)),
    StartLoc = case BaseLine of
        {L0, C0} when is_integer(L0), is_integer(C0) -> {L0 + Skipped, C0};
        L0 when is_integer(L0) -> {L0 + Skipped, 1};
        _ -> {1, 1}
    end,
    case erl_scan:string(Str, StartLoc) of
        {ok, Tokens, _} ->
            Rewritten = rewrite_tokens(Tokens),
            case erl_parse:parse_exprs(Rewritten) of
                {ok, [Single]} ->
                    Single;
                {ok, Exprs} when is_list(Exprs), Exprs =/= [] ->
                    {block, StartLoc, Exprs};
                {error, {Loc, Mod, Err}} ->
                    {Line, Col} = loc_to_lc(Loc),
                    Msg = iolist_to_binary(Mod:format_error(Err)),
                    lyn_compile_error:raise(Msg, File, Line, Col)
            end;
        {error, {Loc, Mod, Err}, _} ->
            {Line, Col} = loc_to_lc(Loc),
            Msg = iolist_to_binary(Mod:format_error(Err)),
            lyn_compile_error:raise(Msg, File, Line, Col)
    end.

%% Convert optional JS-style arrows inside JSX attributes into Erlang `fun(...) -> ... end`
preprocess_arrows(Code) ->
    case re:run(Code, <<"^\\(\\s*\\)\\s*=>\\s*\\{([\\s\\S]*)\\}$">>, [{capture, [1], binary}]) of
        {match, [Body]} -> <<"fun() -> ", Body/binary, " end">>;
        nomatch ->
            case re:run(Code, <<"^\\(\\s*([A-Z_][A-Za-z0-9_,\\s]*)\\s*\\)\\s*=>\\s*\\{([\\s\\S]*)\\}$">>, [{capture, [1, 2], binary}]) of
                {match, [Params, Body]} -> <<"fun(", Params/binary, ") -> ", Body/binary, " end">>;
                nomatch ->
                    case re:run(Code, <<"^\\(\\s*\\)\\s*=>\\s*([\\s\\S]+)$">>, [{capture, [1], binary}]) of
                        {match, [Body]} -> <<"fun() -> ", Body/binary, " end">>;
                        nomatch ->
                            case re:run(Code, <<"^\\(\\s*([A-Z_][A-Za-z0-9_,\\s]*)\\s*\\)\\s*=>\\s*([\\s\\S]+)$">>, [{capture, [1, 2], binary}]) of
                                {match, [Params, Body]} -> <<"fun(", Params/binary, ") -> ", Body/binary, " end">>;
                                nomatch -> Code
                            end
                    end
            end
    end.

parse_all_forms([], _File, Acc) ->
    lists:reverse(Acc);
parse_all_forms([Toks | Rest], File, Acc) ->
    case erl_parse:parse_form(Toks) of
        {ok, Form} ->
            parse_all_forms(Rest, File, [Form | Acc]);
        {error, {Loc, Mod, Err}} ->
            {Line, Col} = loc_to_lc(Loc),
            Msg = iolist_to_binary(Mod:format_error(Err)),
            lyn_compile_error:raise(Msg, File, Line, Col)
    end.

split_forms(Tokens) ->
    split_forms(Tokens, [], []).

split_forms([], [], Acc) ->
    lists:reverse(Acc);
split_forms([], Cur, Acc) ->
    lists:reverse([lists:reverse(Cur) | Acc]);
split_forms([{dot, _} = D | Rest], Cur, Acc) ->
    split_forms(Rest, [], [lists:reverse([D | Cur]) | Acc]);
split_forms([T | Rest], Cur, Acc) ->
    split_forms(Rest, [T | Cur], Acc).

rewrite_tokens(Tokens0) ->
    Tokens = text_as_utf8(Tokens0, [], []),
    T0 = rewrite_zero_arg_attrs(Tokens, []),
    T1 = rewrite_dots(T0, []),
    rewrite_state_assigns(T1, [], []).

%% <<"°C">> is UTF-8, as the page is and as the browser's copy of the code takes it. In a module of plain Erlang it would
%% be the byte 176, which is no text, and <<"…">> would lose half of its character. With a type (/utf8) it stays as it is.
text_as_utf8([], _Stack, Acc) ->
    lists:reverse(Acc);
text_as_utf8([{string, L, Text} = S, Next | Rest], ['<<' | _] = Stack, [Prev | _] = Acc) when
      (element(1, Prev) =:= '<<' orelse element(1, Prev) =:= ','), (element(1, Next) =:= ',' orelse element(1, Next) =:= '>>') ->
    Typed = case lists:any(fun(C) -> C > 127 end, Text) of
        true -> [{atom, L, utf8}, {'/', L}, S | Acc];
        false -> [S | Acc]
    end,
    text_as_utf8([Next | Rest], Stack, Typed);
text_as_utf8([T | Rest], Stack, Acc) ->
    Kind = element(1, T),
    NewStack = case Kind of
        _ when Kind =:= '<<'; Kind =:= '('; Kind =:= '['; Kind =:= '{' -> [Kind | Stack];
        _ when (Kind =:= '>>' orelse Kind =:= ')' orelse Kind =:= ']' orelse Kind =:= '}'), Stack =/= [] -> tl(Stack);
        _ -> Stack
    end,
    text_as_utf8(Rest, NewStack, [T | Acc]).

%% Rewrite zero-arg Lyn attributes `-layout.` / `-not_found.` / `-rpc.` / `-server.` / `-component.` / `-auth.` / `-admin.`
rewrite_zero_arg_attrs([], Acc) ->
    lists:reverse(Acc);
rewrite_zero_arg_attrs([{'-', L1}, {atom, L2, Attr}, {dot, L3} | Rest], Acc)
  when Attr =:= layout; Attr =:= not_found; Attr =:= rpc; Attr =:= server;
       Attr =:= component; Attr =:= auth; Attr =:= admin ->
    Expanded = [{'-', L1}, {atom, L2, Attr}, {'(', L2}, {atom, L2, true}, {')', L2}, {dot, L3}],
    rewrite_zero_arg_attrs(Rest, lists:reverse(Expanded) ++ Acc);
rewrite_zero_arg_attrs([T | Rest], Acc) ->
    rewrite_zero_arg_attrs(Rest, [T | Acc]).

%% Pass 1: Rewrite `Target . field ( Args )` -> `lyn:mcall(Target, field, [Args])`
%%         and `Target . field` -> `lyn:prop(Target, field)`
%% Careful: skip record syntax `#rec.field` (preceded by `#` + atom)!
rewrite_dots([], Acc) ->
    lists:reverse(Acc);
rewrite_dots([{'.', L}, {atom, L2, Field}, {'(', L3} | Rest], Acc) ->
    case is_record_dot(Acc) of
        true ->
            rewrite_dots([{'(', L3} | Rest], [{atom, L2, Field}, {'.', L} | Acc]);
        false ->
            {Target, AccRest} = pop_dot_target(Acc),
            {ArgToks, AfterParen} = take_balanced_parens(Rest, 1, []),
            RewrittenArgs = rewrite_dots(ArgToks, []),
            Call = [
                {atom, L, lyn}, {':', L}, {atom, L, mcall}, {'(', L}
            ] ++ Target ++ [
                {',', L}, {atom, L2, Field}, {',', L}, {'[', L}
            ] ++ RewrittenArgs ++ [
                {']', L}, {')', L}
            ],
            rewrite_dots(AfterParen, lists:reverse(Call) ++ AccRest)
    end;
rewrite_dots([{'.', L}, {atom, L2, Field} | Rest], Acc) ->
    case is_record_dot(Acc) of
        true ->
            rewrite_dots(Rest, [{atom, L2, Field}, {'.', L} | Acc]);
        false ->
            {Target, AccRest} = pop_dot_target(Acc),
            Call = [
                {atom, L, lyn}, {':', L}, {atom, L, prop}, {'(', L}
            ] ++ Target ++ [
                {',', L}, {atom, L2, Field}, {')', L}
            ],
            rewrite_dots(Rest, lists:reverse(Call) ++ AccRest)
    end;
rewrite_dots([T | Rest], Acc) ->
    rewrite_dots(Rest, [T | Acc]).

is_record_dot([{atom, _, _}, {'#', _} | _]) -> true;
is_record_dot(_) -> false.

pop_dot_target([{')', _} = Close | Rest]) ->
    {Group, After} = pop_balanced_rev(Rest, ')', '(', 1, [Close]),
    %% Group is in forward order: `(... )`. Prepend callee if present in After (reversed)!
    case After of
        [{atom, _, _} = F, {':', _} = C, {atom, _, _} = M | R2] ->
            {[M, C, F | Group], R2};
        [{atom, _, _} = F | R2] ->
            {[F | Group], R2};
        [{var, _, _} = V | R2] ->
            {[V | Group], R2};
        _ ->
            {Group, After}
    end;
pop_dot_target([{var, _, _} = V | Rest]) ->
    {[V], Rest};
pop_dot_target([{atom, _, _} = A | Rest]) ->
    {[A], Rest};
pop_dot_target(Acc) ->
    {[], Acc}.

pop_balanced_rev([], _Close, _Open, _Depth, Taken) ->
    {Taken, []};
pop_balanced_rev([T | Rest], Close, Open, Depth, Taken) ->
    Tag = element(1, T),
    if
        Tag =:= Close ->
            pop_balanced_rev(Rest, Close, Open, Depth + 1, [T | Taken]);
        Tag =:= Open andalso Depth =:= 1 ->
            {[T | Taken], Rest};
        Tag =:= Open ->
            pop_balanced_rev(Rest, Close, Open, Depth - 1, [T | Taken]);
        true ->
            pop_balanced_rev(Rest, Close, Open, Depth, [T | Taken])
    end.

take_balanced_parens([], _Depth, Acc) ->
    {lists:reverse(Acc), []};
take_balanced_parens([{')', _} | Rest], 1, Acc) ->
    {lists:reverse(Acc), Rest};
take_balanced_parens([{')', _} = T | Rest], Depth, Acc) ->
    take_balanced_parens(Rest, Depth - 1, [T | Acc]);
take_balanced_parens([{'(', _} = T | Rest], Depth, Acc) ->
    take_balanced_parens(Rest, Depth + 1, [T | Acc]);
take_balanced_parens([T | Rest], Depth, Acc) ->
    take_balanced_parens(Rest, Depth, [T | Acc]).

%% Pass 2: Rewrite `Var := Expr` outside `#{...}` map contexts into `lyn_set_state(Var, Expr)`
rewrite_state_assigns([], _Stack, Acc) ->
    lists:reverse(Acc);
rewrite_state_assigns([{'#', _} = H, {'{', _} = B | Rest], Stack, Acc) ->
    rewrite_state_assigns(Rest, [map | Stack], [B, H | Acc]);
rewrite_state_assigns([{'{', _} = B | Rest], Stack, Acc) ->
    rewrite_state_assigns(Rest, [tuple | Stack], [B | Acc]);
rewrite_state_assigns([{'}', _} = B | Rest], [_ | Stack], Acc) ->
    rewrite_state_assigns(Rest, Stack, [B | Acc]);
rewrite_state_assigns([{'fun', _} = F, {atom, _, _} = A, {'/', _} = S | Rest], Stack, Acc) ->
    rewrite_state_assigns(Rest, Stack, [S, A, F | Acc]);
rewrite_state_assigns([{'fun', _} = F, {atom, _, _} = M, {':', _} = C, {atom, _, _} = A, {'/', _} = S | Rest], Stack, Acc) ->
    rewrite_state_assigns(Rest, Stack, [S, A, C, M, F | Acc]);
rewrite_state_assigns([T | Rest], Stack, Acc) when
      element(1, T) =:= 'fun';
      element(1, T) =:= 'case';
      element(1, T) =:= 'if';
      element(1, T) =:= 'begin';
      element(1, T) =:= 'try';
      element(1, T) =:= 'receive' ->
    rewrite_state_assigns(Rest, [block | Stack], [T | Acc]);
rewrite_state_assigns([{'end', _} = E | Rest], [block | Stack], Acc) ->
    rewrite_state_assigns(Rest, Stack, [E | Acc]);
rewrite_state_assigns([{var, L1, Var}, {':=', L2} | Rest], Stack, Acc) ->
    InMap = case Stack of [map | _] -> true; _ -> false end,
    case InMap of
        true ->
            rewrite_state_assigns(Rest, Stack, [{':=', L2}, {var, L1, Var} | Acc]);
        false ->
            {ExprToks, After} = take_expr_until_delim(Rest, 0, []),
            RewrittenExpr = rewrite_state_assigns(ExprToks, Stack, []),
            Call = [
                {atom, L2, lyn_set_state}, {'(', L2},
                {var, L1, Var}, {',', L2}
            ] ++ RewrittenExpr ++ [{')', L2}],
            rewrite_state_assigns(After, Stack, lists:reverse(Call) ++ Acc)
    end;
rewrite_state_assigns([T | Rest], Stack, Acc) ->
    rewrite_state_assigns(Rest, Stack, [T | Acc]).

take_expr_until_delim([], _Depth, Acc) ->
    {lists:reverse(Acc), []};
take_expr_until_delim([T | Rest], 0, Acc) when
      element(1, T) =:= ',';
      element(1, T) =:= ';';
      element(1, T) =:= 'end';
      element(1, T) =:= ')';
      element(1, T) =:= ']';
      element(1, T) =:= '}';
      element(1, T) =:= 'of';
      element(1, T) =:= 'after';
      element(1, T) =:= dot ->
    {lists:reverse(Acc), [T | Rest]};
%% the `catch` of `try ... catch`, not `X := catch f()`
take_expr_until_delim([{'catch', _} | _] = Toks, 0, [Last | _] = Acc) when element(1, Last) =/= '=' ->
    {lists:reverse(Acc), Toks};
take_expr_until_delim([{'fun', _} = F, {atom, _, _} = A, {'/', _} = S | Rest], Depth, Acc) ->
    take_expr_until_delim(Rest, Depth, [S, A, F | Acc]);
take_expr_until_delim([{'fun', _} = F, {atom, _, _} = M, {':', _} = C, {atom, _, _} = A, {'/', _} = S | Rest], Depth, Acc) ->
    take_expr_until_delim(Rest, Depth, [S, A, C, M, F | Acc]);
take_expr_until_delim([T | Rest], Depth, Acc) ->
    Tag = element(1, T),
    NextDepth = case Tag of
        '(' -> Depth + 1;
        '[' -> Depth + 1;
        '{' -> Depth + 1;
        'fun' -> Depth + 1;
        'case' -> Depth + 1;
        'if' -> Depth + 1;
        'begin' -> Depth + 1;
        'try' -> Depth + 1;
        'receive' -> Depth + 1;
        ')' -> max(0, Depth - 1);
        ']' -> max(0, Depth - 1);
        '}' -> max(0, Depth - 1);
        'end' -> max(0, Depth - 1);
        _ -> Depth
    end,
    take_expr_until_delim(Rest, NextDepth, [T | Acc]).

loc_to_lc({Line, Col}) -> {Line, Col};
loc_to_lc(Line) when is_integer(Line) -> {Line, 1};
loc_to_lc(_) -> {1, 1}.
