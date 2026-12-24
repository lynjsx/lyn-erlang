-module(lyn_lines).

%% Lines of a `.lyne` file through the compiler: it writes a new module, whose own lines say nothing to anyone. Each
%% expression that comes from the source is written as `lyn@line(12, Expression)`, and when the module is read back,
%% place/3 takes the marks away and puts the lines on what was in them, so errors and stacks name the source.

-export([mark/1, at/2, place/3, settle/2]).

-define(MARK, 'lyn@line').

%% The expression with marks, its own line and that of every part that stands on another one
-spec mark(erl_parse:abstract_expr()) -> erl_parse:abstract_expr().
mark(Ast) -> mark(Ast, 0).

%% ...for code that is text already
-spec at(term(), iodata()) -> binary().
at(Line, Code) -> iolist_to_binary([atom_to_list(?MARK), "(", integer_to_list(line(Line)), ", ", Code, ")"]).

%% (code that has been through here before)
mark({call, _, {atom, _, ?MARK}, _} = Marked, _) -> Marked;
%% What binds and what compares can't hold a call
mark({match, L, Pattern, E}, At) -> marked(L, At, fun(N) -> {match, L, Pattern, mark(E, N)} end);
mark({maybe_match, L, Pattern, E}, At) -> {maybe_match, L, Pattern, mark(E, At)};
mark({clause, L, Patterns, Guards, Body}, At) -> {clause, L, Patterns, Guards, [mark(E, At) || E <- Body]};
mark({generate, L, Pattern, E}, At) -> {generate, L, Pattern, mark(E, At)};
mark({generate_strict, L, Pattern, E}, At) -> {generate_strict, L, Pattern, mark(E, At)};
mark({b_generate, L, Pattern, E}, At) -> {b_generate, L, Pattern, mark(E, At)};
mark({b_generate_strict, L, Pattern, E}, At) -> {b_generate_strict, L, Pattern, mark(E, At)};
mark({m_generate, L, Pattern, E}, At) -> {m_generate, L, Pattern, mark(E, At)};
mark({m_generate_strict, L, Pattern, E}, At) -> {m_generate_strict, L, Pattern, mark(E, At)};
mark({'fun', _, {function, _, _}} = Fun, _) -> Fun;
mark({'fun', _, {function, _, _, _}} = Fun, _) -> Fun;
mark({call, L, {remote, L1, M, F}, Args}, At) ->
    marked(L, At, fun(N) -> {call, L, {remote, L1, mark(M, N), mark(F, N)}, mark(Args, N)} end);
mark({Kind, L, _, _} = E, At) when Kind =:= call; Kind =:= op; Kind =:= 'case'; Kind =:= lc; Kind =:= bc; Kind =:= mc; Kind =:= map ->
    marked(L, At, fun(N) -> parts(E, N) end);
mark({Kind, L, _} = E, At) when Kind =:= 'if'; Kind =:= map; Kind =:= bin; Kind =:= 'fun' -> marked(L, At, fun(N) -> parts(E, N) end);
mark({op, L, _, _, _} = E, At) -> marked(L, At, fun(N) -> parts(E, N) end);
mark({'try', L, _, _, _, _} = E, At) -> marked(L, At, fun(N) -> parts(E, N) end);
mark(E, At) when is_tuple(E) -> parts(E, At);
mark(List, At) when is_list(List), List =/= [], is_tuple(hd(List)) -> [mark(E, At) || E <- List];
mark(Other, _) -> Other.

parts(E, At) -> list_to_tuple([mark(P, At) || P <- tuple_to_list(E)]).

%% (a line below 2 is one that the compiler made up, or the first: a mark around it says no more than none)
marked(L, At, Fun) ->
    case line(L) of
        N when N > 1, N =/= At -> {call, N, {atom, N, ?MARK}, [{integer, N, N}, Fun(N)]};
        _ -> Fun(At)
    end.

%% Everything outside of a mark stands on this line: markup that was read from text the compiler wrote
-spec settle(term(), term()) -> term().
settle({call, L, {atom, L1, ?MARK}, Args}, _) -> {call, line(L), {atom, line(L1), ?MARK}, Args};
settle(Ast, Line) -> positions(Ast, line(Line), fun settle/2).

%% The forms of the module that was written, each on the line that it has in the source. `Line` gives that of a function.
-spec place([tuple()], string(), fun((atom(), arity()) -> pos_integer())) -> [tuple()].
place(Forms, File, Line) ->
    [{attribute, 1, file, {File, 1}} | [form(F, Line) || F <- Forms]].

form({function, _, Name, Arity, Clauses}, Line) ->
    N = Line(Name, Arity),
    {function, N, Name, Arity, placed(Clauses, N)};
form(Form, _) -> placed(Form, 1).

placed({call, _, {atom, _, ?MARK}, [{integer, _, N}, E]}, _) -> placed(E, N);
placed(Ast, N) -> positions(Ast, N, fun placed/2).

%% (the second place of each node is where it stands; {remote, L, ...} and the like are nodes, {function, F, A} isn't)
positions(Ast, N, Fun) when is_tuple(Ast), tuple_size(Ast) >= 2 ->
    case tuple_to_list(Ast) of
        [function, F, A] when is_atom(F), is_integer(A) -> Ast;
        [clauses, Clauses] -> {clauses, Fun(Clauses, N)};
        [bin_element, _, E, Size, Types] -> {bin_element, N, Fun(E, N), Fun(Size, N), Types};
        [function, _, _, _] when not is_integer(element(2, Ast)) -> list_to_tuple([function | [Fun(P, N) || P <- tl(tuple_to_list(Ast))]]);
        [Kind, L | Rest] when is_atom(Kind) ->
            case is_position(L) of
                true -> list_to_tuple([Kind, N | value(Kind, Rest, N, Fun)]);
                false -> Ast
            end;
        _ -> Ast
    end;
positions(List, N, Fun) when is_list(List) -> [Fun(E, N) || E <- List];
positions(Other, _, _) -> Other.

%% (what a literal or an attribute holds is no code)
value(Kind, Rest, _, _) when Kind =:= atom; Kind =:= integer; Kind =:= float; Kind =:= char; Kind =:= string; Kind =:= var; Kind =:= attribute -> Rest;
value(_, Rest, N, Fun) -> [Fun(P, N) || P <- Rest].

is_position(L) when is_integer(L) -> true;
is_position({L, C}) -> is_integer(L) andalso is_integer(C);
is_position(L) -> erl_anno:is_anno(L).

line({L, _}) -> L;
line(L) when is_integer(L) -> L;
line(L) -> erl_anno:line(L).
