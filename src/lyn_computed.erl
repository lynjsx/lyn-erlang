-module(lyn_computed).

%% A `state()` variable that the body of its component changes is computed. Erlang gives a variable one value, so each
%% value becomes a variable of its own before the rest of the compiler looks at the code:
%%
%%     Level = state(<<"low">>),                         Level__1 = <<"low">>,
%%     case Count > 2 of                                 Level = case Count > 2 of
%%         true -> Level := <<"high">>;            =>        true -> <<"high">>;
%%         false -> ok                                       false -> Level__1
%%     end,                                              end,
%%
%% The last one keeps the name, so what comes after it is as it was written. What can't be followed is an error, and so
%% is a variable that an event handler changes as well.

-export([rewrite/3]).

-define(HOOKS, [state, context, live, call]).

%% The clauses of a component and the markup of the file, rewritten
rewrite(Clauses, Jsx, File) ->
    lists:mapfoldl(fun({clause, L, Ps, Gs, Body}, Nodes) ->
        {Body1, Nodes1} = body(Body, Nodes, File),
        {{clause, L, Ps, Gs, Body1}, Nodes1}
    end, Jsx, Clauses).

body(Body, Jsx, File) ->
    Hooks = maps:from_list(lists:append([hook(S) || S <- Body])),
    Setters = #{Set => V || V := {state, Set} <- Hooks, Set =/= none},
    Ctx = #{file => File, jsx => Jsx, hooks => Hooks, setters => Setters},
    Stmts = lists:droplast(Body),
    [compared(S, Ctx) || S <- Stmts],
    case lists:usort(lists:append([assigned(S, Ctx) || S <- Stmts])) of
        [] ->
            {Body, Jsx};
        Computed ->
            [not_in_handlers(V, Body, Ctx) || V <- Computed],
            Last = maps:from_list([{V, I} || {I, S} <- lists:enumerate(Stmts), V <- assigned(S, Ctx)]),
            Taken = names(Body, Jsx),
            {Stmts1, #{jsx := Jsx1}} = lists:mapfoldl(fun({I, S}, C) ->
                statement(S, C#{final => [V || V := N <- Last, N =:= I]})
            end, Ctx#{computed => Computed, env => #{}, taken => Taken}, lists:enumerate(Stmts)),
            {lists:append(Stmts1) ++ [lists:last(Body)], Jsx1}
    end.

hook({match, _, {var, _, V}, {call, _, {atom, _, state}, [_]}}) -> [{V, {state, none}}];
hook({match, _, {tuple, _, [{var, _, V}, {var, _, Set}]}, {call, _, {atom, _, state}, [_]}}) -> [{V, {state, Set}}];
hook({match, _, Pat, {call, _, {atom, _, F}, Args}}) ->
    case lists:member(F, ?HOOKS) andalso Args =/= [] of
        true -> [{V, F} || V <- vars(Pat)];
        false -> []
    end;
hook(_) -> [].

%% `Level = ...` after `Level = state(...)`
compared({match, L, Pat, _} = S, #{hooks := Hooks, file := File}) when Hooks =/= #{} ->
    case hook(S) =:= [] andalso [V || V <- vars(Pat), is_map_key(V, Hooks)] of
        [V | _] ->
            Hint = case maps:get(V, Hooks) of
                {state, _} -> ["Write `", name(V), " := ...` to compute it in the component's body"];
                _ -> "Give the computed value a name of its own"
            end,
            fail(File, L, [name(V), " has a value, and `=` only compares with it. ", Hint]);
        _ -> ok
    end;
compared(_, _) -> ok.

%% ---------------------------------------------------------------------------------------------
%% What a statement changes

%% {the variable, its new value}, when Ast is `V := Value`, `set(V, Value)` or `SetV(Value)`
change({call, L, {atom, _, F}, [{var, _, V}, Value]}, _) when F =:= lyn_set_state; F =:= set -> {V, Value, L};
change({call, L, {var, _, Set}, [Value]}, #{setters := Setters}) when is_map_key(Set, Setters) -> {maps:get(Set, Setters), Value, L};
change(_, _) -> none.

%% The variables that a statement of the body gives a value, itself or in a branch
assigned(S, Ctx) ->
    case change(S, Ctx) of
        {V, Value, L} ->
            is_state(V, L, Ctx),
            no_change_in(Value, Ctx),
            [V];
        none ->
            case S of
                {'case', _, Of, Clauses} -> no_change_in(Of, Ctx), branches(Clauses, Ctx);
                {'if', _, Clauses} -> branches(Clauses, Ctx);
                _ -> no_change_in(S, Ctx), []
            end
    end.

branches(Clauses, Ctx) ->
    lists:usort(lists:append([assigned(S, Ctx) || {clause, _, _, _, Body} <- Clauses, S <- Body])).

is_state(V, L, #{hooks := Hooks, file := File}) ->
    case Hooks of
        #{V := {state, _}} -> ok;
        #{V := _} -> fail(File, L, [name(V), " is changed while the page is drawn. Change state in an event handler"]);
        _ -> fail(File, L, ["`:=` changes state, and ", name(V), " isn't state (", name(V), " = state(...))"])
    end.

%% (a fun runs later, or it is an error where it is called)
no_change_in(Ast, #{file := File} = Ctx) ->
    case first_change(Ast, Ctx, fun({'fun', _, _}) -> true; (_) -> false end) of
        none -> ok;
        {V, L} ->
            fail(File, L, [name(V), " can't be computed here. In a component's body `", name(V),
                " := ...` is a statement of its own, or one in a branch of a `case` or an `if` that is"])
    end.

first_change(Ast, Ctx, Skip) ->
    case Skip(Ast) of
        true -> none;
        false ->
            case change(Ast, Ctx) of
                {V, _, L} -> {V, L};
                none when is_tuple(Ast) -> first_change(tuple_to_list(Ast), Ctx, Skip);
                none when is_list(Ast), Ast =/= [] ->
                    case first_change(hd(Ast), Ctx, Skip) of
                        none -> first_change(tl(Ast), Ctx, Skip);
                        Found -> Found
                    end;
                none -> none
            end
    end.

%% In funs of the body, and anywhere in the markup
not_in_handlers(V, Body, #{jsx := Jsx, file := File} = Ctx) ->
    Nodes = used_jsx(Body, Jsx),
    Places = funs(Body) ++ lists:append([exprs(maps:get(Id, Jsx)) || Id <- Nodes]),
    Setters = [Set || Set := Of <- maps:get(setters, Ctx), Of =:= V],
    Changes = lists:any(fun(P) -> changes(P, V, Ctx) orelse lists:any(fun(Set) -> lists:member(Set, vars(P)) end, Setters) end, Places),
    Changes andalso
        fail(File, hd([L || S <- Body, {_, L} <- [first_of(V, S, Ctx)]]),
            ["state variable \"", name(V), "\" is computed in the component body and also changed in an event handler. "
             "Change it in one place: compute it in the body, or let handlers change it and compute a second variable from it"]).

changes(Ast, V, Ctx) ->
    first_of(V, Ast, Ctx#{anywhere => true}) =/= none.

first_of(V, Ast, Ctx) ->
    Own = Ctx#{setters => #{S => O || S := O <- maps:get(setters, Ctx), O =:= V}},
    Skip = fun({'fun', _, _}) -> not maps:get(anywhere, Ctx, false); (_) -> false end,
    first_of(V, Ast, Own, Skip).

first_of(V, Ast, Ctx, Skip) ->
    case Skip(Ast) of
        true -> none;
        false ->
            case change(Ast, Ctx) of
                {V, _, L} -> {V, L};
                _ when is_tuple(Ast) -> first_of(V, tuple_to_list(Ast), Ctx, Skip);
                _ when is_list(Ast), Ast =/= [] ->
                    case first_of(V, hd(Ast), Ctx, Skip) of
                        none -> first_of(V, tl(Ast), Ctx, Skip);
                        Found -> Found
                    end;
                _ -> none
            end
    end.

funs({'fun', _, _} = F) -> [F];
funs(T) when is_tuple(T) -> funs(tuple_to_list(T));
funs([H | T]) -> funs(H) ++ funs(T);
funs(_) -> [].

%% ---------------------------------------------------------------------------------------------
%% One value, one variable. `env`: the name of the value that a variable has here

statement({match, L, Pat, {call, _, {atom, _, state}, [Init]}} = S, #{computed := Computed} = C) ->
    [{V, _}] = hook(S),
    case lists:member(V, Computed) of
        true ->
            {Init1, C1} = rename(Init, C),
            {Name, C2} = new_name(V, C1),
            %% (as an expression, so that state(context(...)) isn't taken for context())
            Value = case Init1 of {call, IL, {atom, _, F}, _} when F =:= state; F =:= context; F =:= live; F =:= call -> {block, IL, [Init1]}; _ -> Init1 end,
            {[{match, L, {var, L, Name}, Value}], C2};
        false ->
            {Init1, C1} = rename(Init, C),
            {[{match, L, Pat, setelement(4, element(4, S), [Init1])}], C1}
    end;
statement(S, C) ->
    case change(S, C) of
        {V, Value, L} ->
            {Value1, C1} = rename(Value, C),
            {Name, C2} = new_name(V, C1),
            {[{match, L, {var, L, Name}, Value1}], C2};
        none ->
            case assigned(S, C) of
                [] ->
                    {S1, C1} = rename(S, C),
                    {[S1], C1};
                Vs ->
                    L = element(2, S),
                    {S1, C1} = choice(S, Vs, C),
                    {Names, C2} = lists:mapfoldl(fun new_name/2, C1, Vs),
                    {[{match, L, together(L, [{var, L, N} || N <- Names]), S1}], C2}
            end
    end.

%% A `case` or `if` that gives the values that Vs have after it
choice({'case', L, Of, Clauses}, Vs, C) ->
    {Of1, C1} = rename(Of, C),
    {Clauses1, C2} = lists:mapfoldl(fun(Cl, A) -> branch(Cl, Vs, A) end, C1, Clauses),
    {{'case', L, Of1, Clauses1}, C2};
choice({'if', L, Clauses}, Vs, C) ->
    {Clauses1, C1} = lists:mapfoldl(fun(Cl, A) -> branch(Cl, Vs, A) end, C, Clauses),
    {{'if', L, Clauses1}, C1}.

branch({clause, L, Ps, Gs, Body}, Vs, #{env := Env} = C0) ->
    {[Ps1, Gs1], C1} = rename([Ps, Gs], C0#{final => []}),
    {Body1, C2} = branch_body(Body, Vs, C1),
    {{clause, L, Ps1, Gs1, Body1}, C2#{env => Env, final => maps:get(final, C0)}}.

branch_body([Last], [V] = Vs, C) ->
    case change(Last, C) of
        {V, Value, _} ->
            {Value1, C1} = rename(Value, C),
            {[Value1], C1};
        _ ->
            branch_last(Last, Vs, C)
    end;
branch_body([Last], Vs, C) ->
    branch_last(Last, Vs, C);
branch_body([S | Rest], Vs, C) ->
    {Stmts, C1} = statement(S, C),
    {Rest1, C2} = branch_body(Rest, Vs, C1),
    {Stmts ++ Rest1, C2}.

%% (`false -> ok`: the value of the branch is for nobody)
branch_last({atom, L, _} = Last, Vs, #{jsx := Jsx} = C) ->
    case lyn_flow:jsx_id(Last) of
        {ok, Id} when is_map_key(Id, Jsx) -> {[Last, values(L, Vs, C)], C};
        _ -> {[values(L, Vs, C)], C}
    end;
branch_last(Last, Vs, C) ->
    {Stmts, C1} = statement(Last, C),
    {Stmts ++ [values(element(2, Last), Vs, C1)], C1}.

values(L, Vs, #{env := Env}) ->
    together(L, [{var, L, maps:get(V, Env, V)} || V <- Vs]).

together(_, [One]) -> One;
together(L, Several) -> {tuple, L, Several}.

new_name(V, #{env := Env, final := Final, taken := Taken} = C) ->
    Name = case lists:member(V, Final) of
        true -> V;
        false -> hd([N || I <- lists:seq(1, length(Taken) + 1), N <- [list_to_atom(atom_to_list(V) ++ "__" ++ integer_to_list(I))], not lists:member(N, Taken)])
    end,
    {Name, C#{env => Env#{V => Name}, taken => [Name | Taken]}}.

%% Ast with the variables under the names that they have here, also in its markup
rename(Ast, #{env := Env, jsx := Jsx} = C) ->
    case [V || V := N <- Env, N =/= V] of
        [] ->
            {Ast, C};
        _ ->
            To = fun(A) -> renamed(A, Env) end,
            Jsx1 = lists:foldl(fun(Id, Nodes) -> maps:update_with(Id, fun(El) -> element_with(To, El) end, Nodes) end, Jsx, used_jsx(Ast, Jsx)),
            {To(Ast), C#{jsx => Jsx1}}
    end.

renamed({var, L, V}, Env) -> {var, L, maps:get(V, Env, V)};
renamed(T, Env) when is_tuple(T) -> list_to_tuple(renamed(tuple_to_list(T), Env));
renamed([H | T], Env) -> [renamed(H, Env) | renamed(T, Env)];
renamed(Other, _) -> Other.

%% ---------------------------------------------------------------------------------------------
%% Markup: an atom in the code stands for an element, whose own code may have markup again

used_jsx(Ast, Jsx) ->
    used_jsx([Ast], Jsx, []).

used_jsx([], _, Seen) -> Seen;
used_jsx([Ast | Rest], Jsx, Seen) ->
    case Ast of
        {atom, _, _} ->
            case lyn_flow:jsx_id(Ast) of
                {ok, Id} when is_map_key(Id, Jsx) ->
                    case lists:member(Id, Seen) of
                        true -> used_jsx(Rest, Jsx, Seen);
                        false -> used_jsx(exprs(maps:get(Id, Jsx)) ++ Rest, Jsx, [Id | Seen])
                    end;
                _ -> used_jsx(Rest, Jsx, Seen)
            end;
        _ when is_tuple(Ast) -> used_jsx(tuple_to_list(Ast) ++ Rest, Jsx, Seen);
        [H | T] -> used_jsx([H, T | Rest], Jsx, Seen);
        _ -> used_jsx(Rest, Jsx, Seen)
    end.

exprs(#{attrs := Attrs, children := Children}) ->
    [E || #{kind := expr, value := #{ast := E}} <- Attrs] ++
        lists:append([case C of #{type := element} -> exprs(C); #{type := expr, ast := E} -> [E]; _ -> [] end || C <- Children]).

element_with(To, #{attrs := Attrs, children := Children} = El) ->
    El#{
        attrs => [case A of #{kind := expr, value := #{ast := E} = V} -> A#{value => V#{ast => To(E)}}; _ -> A end || A <- Attrs],
        children => [case C of #{type := element} -> element_with(To, C); #{type := expr, ast := E} -> C#{ast => To(E)}; _ -> C end || C <- Children]
    }.

%% ---------------------------------------------------------------------------------------------

names(Body, Jsx) ->
    vars(Body) ++ lists:append([vars(exprs(maps:get(Id, Jsx))) || Id <- used_jsx(Body, Jsx)]).

vars(Ast) ->
    [binary_to_atom(V, utf8) || V <- lyn_flow:collect_vars(Ast)].

name(V) -> atom_to_binary(V, utf8).

fail(File, Loc, Msg) ->
    {Line, Col} = case Loc of {L, C} -> {L, C}; _ -> {erl_anno:line(Loc), 1} end,
    lyn_compile_error:raise(iolist_to_binary(Msg), File, Line, Col).
