-module(lyn_flow).

%% Flow, reactivity, BDD security branch pruning, and server-read projection analyzer for `.lyne`.
%% Guarantees:
%%   1. Zero-state components emit 0 bytes of JS.
%%   2. Server-ruled-out branches (`case`/`if`/`can(...)`) never serialize secret data to browser JSON.
%%   3. Only map fields actually read by browser code are projected and sent (`send_reads`).

-export([
    analyze_component/5,
    is_browser/2,
    is_markup/2,
    jsx_id/1,
    condition/3,
    permission_condition/3,
    both_hold/2,
    fails/2,
    record_read/3,
    server_choice/2,
    enter/4,
    mark_hoisted_used/1,
    used_hoisted/0,
    reset_hoisted/1,
    build_sends/1,
    collect_vars/1
]).

-define(FLOW_KEY, lyn_flow_state).
-define(NAMES_KEY, lyn_flow_names).
-define(NODES_KEY, lyn_flow_nodes).

analyze_component(BodyExprs, ParamVars, JsxNodes, ServerFns, CompMap) ->
    lyn_bdd:reset(),
    %% Split BodyExprs into preamble statements and final return expression
    {Stmts, RetExpr} = split_body(BodyExprs),
    InitAcc = #{
        states => #{},        %% VarName(bin) => #{init => Ast, setter => SetterName | undefined}
        setters => #{},       %% SetterVarName(bin) => StateVarName(bin)
        contexts => #{},      %% VarName(bin) => #{key => KeyBin, default => Ast}
        lives => #{},         %% VarName(bin) => #{kind => channel | auto, channel => Ast, loader => Ast, rpc => ..., args => ...}
        calls => [],          %% [#{idx => I, slots => #{...}, target => Ast, lazy => Bool, ...}]
        hoisted => #{},       %% VarName(bin) => FunAst
        derived => #{},       %% VarName(bin) => ExprAst
        locals => #{},        %% VarName(bin) => true (server-computed locals & params)
        page_effects => [],   %% [#{kind => <<"title">> | ..., expr => Ast}]
        ordered_stmts => []   %% Classified statements for server emitter
    },
    Acc0 = lists:foldl(
        fun(V, A) -> A#{locals => maps:put(V, true, maps:get(locals, A))} end,
        InitAcc,
        ParamVars
    ),
    Acc1 = lists:foldl(fun(S, A) -> classify_stmt(S, JsxNodes, A) end, Acc0, Stmts),
    Interactive =
        maps:size(maps:get(states, Acc1)) > 0 orelse
        maps:size(maps:get(contexts, Acc1)) > 0 orelse
        maps:size(maps:get(lives, Acc1)) > 0 orelse
        maps:get(calls, Acc1) =/= [] orelse
        has_event_handlers(RetExpr, JsxNodes),
    Scope = #{
        states => maps:get(states, Acc1),
        setters => maps:get(setters, Acc1),
        contexts => maps:get(contexts, Acc1),
        lives => maps:get(lives, Acc1),
        calls => lists:reverse(maps:get(calls, Acc1)),
        hoisted => maps:get(hoisted, Acc1),
        derived => maps:get(derived, Acc1),
        locals => maps:get(locals, Acc1),
        jsx_nodes => JsxNodes,
        server_fns => ServerFns,
        comp_map => CompMap,
        bound => #{},
        within => []          %% The branches of server-decided `case`/`if`/`begin` this is in, innermost first
    },
    put(?FLOW_KEY, #{
        next_dec => 0,
        decisions => #{},     %% DecId => ExprAst
        dec_by_ast => #{},    %% NormalizedAst => DecId
        reads => [],          %% [{local, Var, Path, Guard} | {decision, DecId, Guard}]
        used_hoisted => #{}
    }),
    #{
        interactive => Interactive,
        stmts => lists:reverse(maps:get(ordered_stmts, Acc1)),
        return_expr => RetExpr,
        scope => Scope,
        states => maps:get(states, Acc1),
        contexts => maps:get(contexts, Acc1),
        lives => maps:get(lives, Acc1),
        calls => lists:reverse(maps:get(calls, Acc1)),
        page_effects => lists:reverse(maps:get(page_effects, Acc1))
    }.

split_body([]) -> {[], {atom, 1, undefined}};
split_body([Only]) -> {[], Only};
split_body(List) ->
    {lists:droplast(List), lists:last(List)}.

%% Classify top-level statements inside a component body
classify_stmt({match, L, {var, _, Var}, {call, _, {atom, _, state}, [InitAst]}} = Stmt, _Jsx, Acc) ->
    V = atom_to_binary(Var, utf8),
    Acc#{
        states => maps:put(V, #{init => InitAst, setter => undefined, line => L}, maps:get(states, Acc)),
        ordered_stmts => [{state, V, undefined, InitAst, Stmt} | maps:get(ordered_stmts, Acc)]
    };
classify_stmt({match, L, {tuple, _, [{var, _, Var}, {var, _, SetVar}]}, {call, _, {atom, _, state}, [InitAst]}} = Stmt, _Jsx, Acc) ->
    V = atom_to_binary(Var, utf8),
    SV = atom_to_binary(SetVar, utf8),
    Acc#{
        states => maps:put(V, #{init => InitAst, setter => SV, line => L}, maps:get(states, Acc)),
        setters => maps:put(SV, V, maps:get(setters, Acc)),
        ordered_stmts => [{state, V, SV, InitAst, Stmt} | maps:get(ordered_stmts, Acc)]
    };
classify_stmt({match, L, {var, _, Var}, {call, _, {atom, _, context}, [KeyAst, DefAst]}} = Stmt, _Jsx, Acc) ->
    V = atom_to_binary(Var, utf8),
    KeyBin = extract_static_str(KeyAst, V),
    Acc#{
        contexts => maps:put(V, #{key => KeyBin, default => DefAst, line => L}, maps:get(contexts, Acc)),
        states => maps:put(V, #{init => DefAst, setter => undefined, line => L, is_context => true}, maps:get(states, Acc)),
        ordered_stmts => [{context, V, KeyBin, DefAst, Stmt} | maps:get(ordered_stmts, Acc)]
    };
classify_stmt({match, L, {var, _, Var}, {call, _, {atom, _, live}, Args}} = Stmt, _Jsx, Acc) when length(Args) >= 1, length(Args) =< 3 ->
    V = atom_to_binary(Var, utf8),
    Spec = case Args of
        [LoaderAst] -> #{kind => auto, loader => LoaderAst, line => L};
        [ChanAst, InitAst] -> #{kind => channel, channel => ChanAst, init => InitAst, line => L};
        [ChanAst, InitAst, OptsAst] -> #{kind => channel, channel => ChanAst, init => InitAst, opts => OptsAst, line => L}
    end,
    Acc#{
        lives => maps:put(V, Spec, maps:get(lives, Acc)),
        states => maps:put(V, #{init => maps:get(init, Spec, maps:get(loader, Spec, {atom, L, undefined})), setter => undefined, line => L, is_live => true}, maps:get(states, Acc)),
        ordered_stmts => [{live, V, Spec, Stmt} | maps:get(ordered_stmts, Acc)]
    };
classify_stmt({match, L, Pat, {call, _, {atom, _, call}, Args}} = Stmt, _Jsx, Acc) when length(Args) >= 1 ->
    Idx = length(maps:get(calls, Acc)),
    {Slots, StateVars} = extract_call_slots(Pat, Idx),
    [TargetAst | OptArgs] = Args,
    OptsMap = case OptArgs of
        [M] -> extract_static_map(M);
        _ -> #{}
    end,
    InitAst = maps:get(<<"initial">>, OptsMap, maps:get(<<"default">>, OptsMap, {atom, L, undefined})),
    Lazy = maps:get(<<"lazy">>, OptsMap, false) =:= true,
    Method = maps:get(<<"method">>, OptsMap, undefined),
    IsFn = case TargetAst of {'fun', _, _} -> true; _ -> false end,
    CallSpec = #{
        idx => Idx,
        slots => Slots,
        target => TargetAst,
        init => InitAst,
        lazy => Lazy,
        method => Method,
        is_fn => IsFn,
        line => L
    },
    States1 = lists:foldl(
        fun({SV, DefA}, SMap) -> maps:put(SV, #{init => DefA, setter => undefined, line => L, is_call => true}, SMap) end,
        maps:get(states, Acc),
        StateVars
    ),
    Acc#{
        states => States1,
        calls => [CallSpec | maps:get(calls, Acc)],
        ordered_stmts => [{call_hook, CallSpec, Stmt} | maps:get(ordered_stmts, Acc)]
    };
classify_stmt({match, L, Var, {'fun', FL, {function, M, F, {integer, _, N}}}} = Stmt, Jsx, Acc) ->
    Args = [{var, FL, binary_to_atom(<<"A", (integer_to_binary(I))/binary, "__f">>, utf8)} || I <- lists:seq(1, N)],
    Acc1 = classify_stmt({match, L, Var, {'fun', FL, {clauses, [{clause, FL, Args, [], [{call, FL, {remote, FL, M, F}, Args}]}]}}}, Jsx, Acc),
    Acc1#{ordered_stmts => [{stmt, Stmt} | maps:get(ordered_stmts, Acc)]};
classify_stmt({match, L, Var, {'fun', FL, {function, F, N}}} = Stmt, Jsx, Acc) when is_atom(F) ->
    Args = [{var, FL, binary_to_atom(<<"A", (integer_to_binary(I))/binary, "__f">>, utf8)} || I <- lists:seq(1, N)],
    Acc1 = classify_stmt({match, L, Var, {'fun', FL, {clauses, [{clause, FL, Args, [], [{call, FL, {atom, FL, F}, Args}]}]}}}, Jsx, Acc),
    Acc1#{ordered_stmts => [{stmt, Stmt} | maps:get(ordered_stmts, Acc)]};
classify_stmt({match, _L, {var, _, Var}, {'fun', _, {clauses, _}} = FunAst} = Stmt, _Jsx, Acc) ->
    V = atom_to_binary(Var, utf8),
    Acc#{
        hoisted => maps:put(V, FunAst, maps:get(hoisted, Acc)),
        locals => maps:put(V, true, maps:get(locals, Acc)),
        ordered_stmts => [{stmt, Stmt} | maps:get(ordered_stmts, Acc)]
    };
classify_stmt({match, _L, {var, _, Var}, Rhs} = Stmt, JsxNodes, Acc) ->
    V = atom_to_binary(Var, utf8),
    TempScope = scope_so_far(Acc, JsxNodes),
    case is_browser(Rhs, TempScope) of
        true ->
            Acc#{
                derived => maps:put(V, Rhs, maps:get(derived, Acc)),
                ordered_stmts => [{derived, V, Rhs, Stmt} | maps:get(ordered_stmts, Acc)]
            };
        false ->
            Acc#{
                locals => maps:put(V, true, maps:get(locals, Acc)),
                ordered_stmts => [{local, V, Rhs, Stmt} | maps:get(ordered_stmts, Acc)]
            }
    end;
classify_stmt({call, _L, {remote, _, {atom, _, Mod}, {atom, _, Fn}}, [Arg]} = Stmt, JsxNodes, Acc)
  when (Mod =:= lyn_page orelse Mod =:= lyn), (Fn =:= title orelse Fn =:= head orelse Fn =:= redirect) ->
    TempScope = scope_so_far(Acc, JsxNodes),
    Acc1 = case is_browser(Arg, TempScope) of
        true ->
            Eff = #{kind => atom_to_binary(Fn, utf8), expr => Arg},
            Acc#{page_effects => [Eff | maps:get(page_effects, Acc)]};
        false ->
            Acc
    end,
    Acc1#{ordered_stmts => [{stmt, Stmt} | maps:get(ordered_stmts, Acc1)]};
%% `{A, B} = f(State)`: each variable is worked out in the browser too, by matching the pattern there
classify_stmt({match, L, Pat, Rhs} = Stmt, JsxNodes, Acc) ->
    case is_browser(Rhs, scope_so_far(Acc, JsxNodes)) of
        true ->
            Derived = lists:foldl(
                fun(V, D) -> D#{V => {'case', L, Rhs, [{clause, L, [in_pattern(Pat)], [], [{var, L, in_pattern(V)}]}]}} end,
                maps:get(derived, Acc),
                [V || V <- collect_vars(Pat), not maps:is_key(V, maps:get(locals, Acc)), not maps:is_key(V, maps:get(states, Acc))]
            ),
            Acc#{derived => Derived, ordered_stmts => [{stmt, Stmt} | maps:get(ordered_stmts, Acc)]};
        false ->
            classify_other(Stmt, Acc)
    end;
classify_stmt(Stmt, _Jsx, Acc) ->
    classify_other(Stmt, Acc).

%% (the pattern's variables under other names, as they are what is being worked out)
in_pattern({var, L, V}) when V =/= '_' -> {var, L, in_pattern(atom_to_binary(V, utf8))};
in_pattern(V) when is_binary(V) -> binary_to_atom(<<V/binary, "__m">>, utf8);
in_pattern(T) when is_tuple(T) -> list_to_tuple(in_pattern(tuple_to_list(T)));
in_pattern(L) when is_list(L) -> [in_pattern(E) || E <- L];
in_pattern(Other) -> Other.

scope_so_far(Acc, JsxNodes) ->
    maps:merge(maps:with([states, derived, contexts, lives, hoisted], Acc), #{jsx_nodes => JsxNodes, bound => #{}}).

classify_other(Stmt, Acc) ->
    %% Collect any matched variables inside complex patterns as server locals
    NewLocals = lists:foldl(
        fun(V, M) -> maps:put(V, true, M) end,
        maps:get(locals, Acc),
        extract_match_vars(Stmt)
    ),
    Acc#{
        locals => NewLocals,
        ordered_stmts => [{stmt, Stmt} | maps:get(ordered_stmts, Acc)]
    }.

extract_match_vars({match, _, Pat, _}) -> collect_vars(Pat);
extract_match_vars(_) -> [].

extract_call_slots({var, L, DataVar}, _Idx) ->
    D = atom_to_binary(DataVar, utf8),
    {#{<<"data">> => D}, [{D, {atom, L, undefined}}]};
extract_call_slots({tuple, L, Elems}, _Idx) ->
    Names = [<<"data">>, <<"loading">>, <<"error">>, <<"run">>, <<"status">>, <<"progress">>, <<"errorData">>, <<"code">>],
    Zipped = lists:zip(lists:sublist(Names, length(Elems)), lists:sublist(Elems, length(Names))),
    lists:foldl(
        fun({Slot, {var, _, V}}, {SM, SV}) when V =/= '_' ->
            VB = atom_to_binary(V, utf8),
            Def = case Slot of
                <<"loading">> -> {atom, L, false};
                <<"status">> -> {bin, L, [{bin_element, L, {string, L, "idle"}, default, default}]};
                <<"progress">> -> {integer, L, 0};
                <<"code">> -> {integer, L, 0};
                _ -> {atom, L, undefined}
            end,
            SV1 = case Slot of <<"run">> -> SV; _ -> [{VB, Def} | SV] end,
            {SM#{Slot => VB}, SV1};
           (_, Acc) -> Acc
        end,
        {#{}, []},
        Zipped
    );
extract_call_slots(_, _Idx) ->
    {#{}, []}.

extract_static_str({bin, _, [{bin_element, _, {string, _, S}, default, default}]}, _) ->
    unicode:characters_to_binary(S);
extract_static_str({string, _, S}, _) ->
    unicode:characters_to_binary(S);
extract_static_str({atom, _, A}, _) ->
    atom_to_binary(A, utf8);
extract_static_str(_, Default) ->
    Default.

extract_static_map({map, _, Assocs}) ->
    lists:foldl(
        fun({map_field_assoc, _, K, V}, M) ->
            KB = extract_static_str(K, <<>>),
            Val = case V of
                {atom, _, true} -> true;
                {atom, _, false} -> false;
                {bin, _, [{bin_element, _, {string, _, S}, default, default}]} -> unicode:characters_to_binary(S);
                {string, _, S} -> unicode:characters_to_binary(S);
                _ -> V
            end,
            M#{KB => Val};
           (_, M) -> M
        end,
        #{},
        Assocs
    );
extract_static_map(_) -> #{}.

jsx_id({atom, _, A}) ->
    case atom_to_binary(A, utf8) of
        <<"__lyn_jsx_", Rest/binary>> ->
            case binary:split(Rest, <<"__">>) of
                [NumBin, <<>>] ->
                    try {ok, binary_to_integer(NumBin)} catch _:_ -> none end;
                _ -> none
            end;
        _ -> none
    end;
jsx_id(_) -> none.

has_event_handlers(Ast, JsxNodes) ->
    case jsx_id(Ast) of
        {ok, Id} ->
            El = maps:get(Id, JsxNodes),
            el_has_events(El, JsxNodes);
        none ->
            walk_any(Ast, fun(N) ->
                case jsx_id(N) of
                    {ok, Id} -> el_has_events(maps:get(Id, JsxNodes), JsxNodes);
                    none -> false
                end
            end)
    end.

el_has_events(#{attrs := Attrs, children := Children}, JsxNodes) ->
    lists:any(fun(#{name := N}) -> lyn_jsx_parser:is_event_attr(N) end, Attrs) orelse
    lists:any(
        fun(#{type := element} = C) -> el_has_events(C, JsxNodes);
           (#{type := expr, ast := E}) -> has_event_handlers(E, JsxNodes);
           (_) -> false
        end,
        Children
    ).

%% Does Ast read any reactive state, derived var, context, live, or call slot? (Also through a local fun that does.)
is_browser(Ast, Scope) ->
    States = maps:get(states, Scope, #{}),
    Derived = maps:get(derived, Scope, #{}),
    Hoisted = maps:get(hoisted, Scope, #{}),
    Bound = maps:get(bound, Scope, #{}),
    JsxNodes = maps:get(jsx_nodes, Scope, #{}),
    walk_any(Ast, fun(Node) ->
        case Node of
            {var, _, V} when V =/= '_' ->
                VB = atom_to_binary(V, utf8),
                (not maps:is_key(VB, Bound)) andalso
                (maps:is_key(VB, States) orelse maps:is_key(VB, Derived) orelse
                 case maps:take(VB, Hoisted) of
                     {FunAst, Others} -> is_browser(FunAst, Scope#{hoisted => Others});
                     error -> false
                 end);
            {atom, _, _} ->
                case jsx_id(Node) of
                    {ok, Id} -> el_is_browser(maps:get(Id, JsxNodes), Scope);
                    none -> false
                end;
            _ -> false
        end
    end).

el_is_browser(#{attrs := Attrs, children := Children}, Scope) ->
    lists:any(
        fun(#{name := N, kind := expr, value := #{ast := E}}) ->
            lyn_jsx_parser:is_event_attr(N) orelse is_browser(E, Scope);
           (_) -> false
        end,
        Attrs
    ) orelse
    lists:any(
        fun(#{type := element} = C) -> el_is_browser(C, Scope);
           (#{type := expr, ast := E}) -> is_browser(E, Scope);
           (_) -> false
        end,
        Children
    ).

%% Can Ast produce JSX markup? (Also through a local fun that makes it, or a name for it.)
is_markup(Ast, Scope) ->
    JsxNodes = maps:get(jsx_nodes, Scope, #{}),
    walk_any(Ast, fun
        ({var, _, V}) when V =/= '_' ->
            Bound = maps:is_key(name(V), maps:get(bound, Scope, #{})),
            not Bound andalso lists:any(fun(Kind) ->
                case maps:take(name(V), maps:get(Kind, Scope, #{})) of
                    {Made, Others} -> is_markup(Made, Scope#{Kind => Others});
                    error -> false
                end
            end, [derived, hoisted]);
        (Node) ->
            case jsx_id(Node) of
                {ok, Id} -> maps:is_key(Id, JsxNodes);
                none -> false
            end
    end).

%% A `case`/`if` (or `A andalso B`) that the server alone decides: nothing the browser can change is in its
%% condition, patterns or guards. The branches it rules out stay on the server, with what they read.
server_choice({'case', _, Scrut, Clauses} = Ast, Scope) ->
    server_only(Scrut, Scope) andalso heads_server_only(Clauses, Scope) andalso {ok, Ast, Clauses};
server_choice({'if', _, Clauses} = Ast, Scope) ->
    heads_server_only(Clauses, Scope) andalso {ok, Ast, Clauses};
server_choice(_, _) ->
    false.

server_only(Ast, Scope) ->
    Bound = maps:get(bound, Scope, #{}),
    not is_browser(Ast, Scope) andalso not is_markup(Ast, Scope)
        andalso not lists:any(fun(V) -> maps:get(V, Bound, server) =/= server end, collect_vars(Ast)).

%% The same in code that runs in the browser: the server may work it out beforehand if it only computes. A call of a
%% server function or of `window` there happens when the browser gets to it.
foreseen(Ast, Scope) ->
    server_only(Ast, Scope) andalso only_computes(Ast).

only_computes(Ast) ->
    not walk_any(Ast, fun
        ({call, _, {remote, _, {atom, _, lyn}, {atom, _, prop}}, [{var, _, _} | _]}) -> false;
        ({call, _, {remote, _, {atom, _, lyn}, {atom, _, to_bin}}, _}) -> false;
        ({call, _, {remote, _, {atom, _, erlang}, {atom, _, F}}, Args}) -> not erl_internal:guard_bif(F, length(Args));
        ({call, _, {remote, _, {atom, _, M}, _}, _}) -> not lists:member(M, [lists, maps, string, binary, math, unicode, lyn_permissions]);
        ({call, _, {atom, _, F}, Args}) ->
            not (erl_internal:guard_bif(F, length(Args)) orelse lists:member(F, [integer_to_binary, binary_to_integer, iolist_to_binary, can, is_allowed]));
        ({call, _, _, _}) -> true;
        (_) -> false
    end).

foreseen_choice({'case', _, Scrut, Clauses} = Ast, Scope) ->
    server_choice(Ast, Scope) =/= false andalso only_computes([Scrut, [[P, G] || {clause, _, P, G, _} <- Clauses]]);
foreseen_choice({'if', _, _} = Ast, Scope) ->
    server_choice(Ast, Scope) =/= false.

heads_server_only(Clauses, Scope) ->
    lists:all(fun({clause, _, Pats, Guards, _}) -> server_only([Pats, Guards], Scope) end, Clauses).

%% The scope inside branch `I` of a server-decided choice, or after the statements of a block
enter(Choice, I, Pats, Scope) ->
    New = [V || V <- collect_vars(Pats), not maps:is_key(V, maps:get(locals, Scope))],
    Scope#{
        locals => lists:foldl(fun(V, M) -> M#{V => branch} end, maps:get(locals, Scope), New),
        within => [{Choice, I, New} | maps:get(within, Scope, [])]
    }.

%% Expr, which may use what the patterns of the branches around it bind, as an expression that works outside them. What
%% a row of a list decides stays about that row, up to where the list is left (see leave_rows/4).
outside(Expr, Scope, Default) ->
    outside_of(maps:get(within, Scope, []), Expr, Default).

outside_of([], Expr, _Default) ->
    Expr;
outside_of([Around | Rest], Expr, Default) ->
    Vars = element(tuple_size(Around), Around),
    case {uses_any(Expr, Vars), Around} of
        {false, _} -> outside_of(Rest, Expr, Default);
        {true, {rows, _}} -> Expr;
        {true, {Choice, I, _}} -> outside_of(Rest, in_branch(Choice, I, Expr, Default), Default)
    end.

uses_any(Expr, Vars) ->
    Used = collect_vars(Expr),
    lists:any(fun(V) -> lists:member(V, Used) end, Vars).

in_branch({block, L, Stmts}, _I, Expr, _Default) ->
    {block, L, Stmts ++ [Expr]};
in_branch({'case', L, Scrut, Clauses}, I, Expr, Default) ->
    {'case', L, Scrut, branches(Clauses, I, Expr, Default) ++ [{clause, L, [{var, L, '_'}], [], [{atom, L, Default}]}]};
in_branch({'if', L, Clauses}, I, Expr, Default) ->
    {'if', L, branches(Clauses, I, Expr, Default) ++ [{clause, L, [], [[{atom, L, true}]], [{atom, L, Default}]}]}.

branches([{clause, L, Pats, Guards, _} | _], 1, Expr, _Default) ->
    [{clause, L, Pats, Guards, [Expr]}];
branches([{clause, L, Pats, Guards, _} | Rest], I, Expr, Default) ->
    [{clause, L, Pats, Guards, [{atom, L, Default}]} | branches(Rest, I - 1, Expr, Default)].

%% BDD Condition Helpers. The condition is a test the server answers with true or false:
%% an expression of its own, or `{branch, Choice, I}`: is it branch I that `case`/`if` takes?
condition({branch, Choice, I}, Scope, Guard) ->
    condition(in_branch(Choice, I, {atom, 0, true}, false), Scope, Guard);
condition(TestAst0, Scope, _Guard) ->
    TestAst = outside(TestAst0, Scope, false),
    St = get(?FLOW_KEY),
    DecByAst = maps:get(dec_by_ast, St),
    Norm = strip_lines(TestAst),
    {Id, St2} = case maps:find(Norm, DecByAst) of
        {ok, ExistingId} ->
            {ExistingId, St};
        error ->
            Next = maps:get(next_dec, St),
            S1 = St#{
                next_dec => Next + 1,
                decisions => maps:put(Next, TestAst, maps:get(decisions, St)),
                dec_by_ast => maps:put(Norm, Next, DecByAst)
            },
            {Next, S1}
    end,
    put(?FLOW_KEY, St2),
    lyn_bdd:var(Id).

permission_condition(PermAst, Scope, Guard) ->
    TestAst = {call, 1, {remote, 1, {atom, 1, lyn_permissions}, {atom, 1, allowed}}, [PermAst]},
    condition(TestAst, Scope, Guard).

both_hold(A, B) -> lyn_bdd:f_and(A, B).
fails(A, B) -> lyn_bdd:f_and(A, lyn_bdd:f_not(B)).

%% Record what browser code in Ast reads of the server's variables, for visitors for whom Guard holds
record_read(_Ast, _Scope, 0) ->
    ok;
record_read(Ast, Scope, Guard) ->
    Found = [R || R <- all_reads(Ast, Scope, Guard), element(tuple_size(R), R) =/= 0],
    St = get(?FLOW_KEY),
    put(?FLOW_KEY, St#{reads => Found ++ maps:get(reads, St)}),
    ok.

all_reads(Ast, Scope, Guard) ->
    put(?NAMES_KEY, 0),
    [setelement(5, R, whatever_state(element(5, R))) || R <- reads(Ast, Scope, Guard, [])].

%% A test that only the browser can answer. While the page is drawn the same test has the same answer; a handler can
%% change state in between.
browser_test(_Test, #{later := true}) ->
    1;
browser_test(Test, _Scope) ->
    St = #{next_dec := Next, dec_by_ast := Known, decisions := All} = get(?FLOW_KEY),
    Key = {browser, strip_lines(Test)},
    case Known of
        #{Key := Id} -> lyn_bdd:var(Id);
        _ ->
            put(?FLOW_KEY, St#{next_dec => Next + 1, dec_by_ast => Known#{Key => Next}, decisions => All#{Next => browser}}),
            lyn_bdd:var(Next)
    end.

%% A condition as far as the server's answers go: is there any state for which it holds?
whatever_state(Condition) ->
    #{decisions := All} = get(?FLOW_KEY),
    lyn_bdd:exists(Condition, fun(Id) -> maps:get(Id, All) =:= browser end).

%% Only the fields that are asked for are sent, not the whole map
reads({call, _, {remote, _, {atom, _, maps}, {atom, _, Fn}}, [KeyAst, {var, _, V} = Var | Rest]}, Scope, Guard, Acc)
  when Fn =:= get; Fn =:= is_key ->
    reads(Rest, Scope, Guard, field_read(KeyAst, V, Var, Scope, Guard, Acc));
reads({call, _, {remote, _, {atom, _, lyn}, {atom, _, prop}}, [{var, _, V} = Var, KeyAst]}, Scope, Guard, Acc) ->
    field_read(KeyAst, V, Var, Scope, Guard, Acc);
%% `lists:map(fun(Row) -> ... end, Rows)`: like the comprehension
reads({call, _, {remote, _, {atom, _, lists}, {atom, _, Fn}}, [Fun | Args]} = Call, Scope, Guard, Acc)
  when Args =/= [], (Fn =:= map orelse Fn =:= flatmap orelse Fn =:= filtermap orelse Fn =:= foreach orelse Fn =:= filter orelse Fn =:= any
       orelse Fn =:= all orelse Fn =:= partition orelse Fn =:= search orelse Fn =:= foldl orelse Fn =:= foldr) ->
    Row = {var, 0, fresh_name(<<"LynRow">>)},
    Given = {var, 0, fresh_name(<<"LynGiven">>)},
    Params = [Row | [Given || _ <- tl(Args)]],
    case {sources(Row, lists:last(Args), Scope), called(Fun, Params, Scope)} of
        {none, _} -> reads_each(Call, Scope, Guard, Acc);
        {_, none} -> reads_each(Call, Scope, Guard, Acc);
        {Sources, {Choice, In}} ->
            Inside = in_rows(Row, In#{bound => maps:merge(maps:get(bound, In, #{}), #{name(Given) => true})}),
            leave_rows(reads(Choice, Inside, 1, []), Row, Sources, Guard, reads(Args, Scope, Guard, Acc))
    end;
%% A local fun reads what it reads with what it is called with
reads({call, _, {var, _, F} = Fun, Args} = Call, Scope, Guard, Acc) when F =/= '_' ->
    case called(Fun, Args, Scope) of
        none -> reads_each(Call, Scope, Guard, Acc);
        {{'case', _, Scrut, Clauses} = Choice, In} -> reads_branches(Choice, In, Guard, scrutinee_reads(Scrut, Clauses, Scope, Guard, Acc));
        {Body, In} -> reads(Body, In, Guard, Acc)
    end;
reads({var, _, V}, Scope, Guard, Acc) when V =/= '_' ->
    VB = atom_to_binary(V, utf8),
    Derived = maps:get(derived, Scope, #{}),
    Hoisted = maps:get(hoisted, Scope, #{}),
    case is_server_var(VB, Scope) of
        true ->
            [read(VB, [], Scope, Guard) | Acc];
        false ->
            case maps:is_key(VB, maps:get(bound, Scope, #{})) of
                true -> Acc;
                false ->
                    case {maps:find(VB, Derived), maps:take(VB, Hoisted)} of
                        {{ok, DExpr}, _} -> reads(DExpr, Scope#{bound => #{}}, Guard, Acc);
                        {_, {FunAst, Others}} -> reads(FunAst, Scope#{hoisted => Others, bound => #{}}, Guard, Acc);
                        _ -> Acc
                    end
            end
    end;
reads({atom, _, _} = Node, Scope, Guard, Acc) ->
    case jsx_id(Node) of
        {ok, Id} ->
            case maps:find(Id, maps:get(jsx_nodes, Scope, #{})) of
                {ok, El} -> reads_el(El, Scope, Guard, Acc);
                error -> Acc
            end;
        none -> Acc
    end;
reads({'fun', _, {clauses, Clauses}}, Scope, Guard, Acc) ->
    lists:foldl(
        fun({clause, _, Params, Guards, Body}, A) ->
            Inner = (bind(Params, Scope))#{later => true},
            reads_body(Body, Inner, Guard, reads(Guards, Inner, Guard, A))
        end,
        Acc,
        Clauses
    );
reads({block, _, Stmts}, Scope, Guard, Acc) ->
    reads_body(Stmts, Scope, Guard, Acc);
reads({'try', _, Body, Clauses, Catches, After}, Scope, Guard, Acc) ->
    reads_body(After, Scope, Guard, reads([Clauses, Catches], Scope, Guard, reads_body(Body, Scope, Guard, Acc)));
reads({clause, _, Pats, Guards, Body}, Scope, Guard, Acc) ->
    Inner = bind_new(Pats, Scope),
    reads_body(Body, Inner, Guard, reads([Pats, Guards], Inner, Guard, Acc));
reads({lc, _, Expr, Quals}, Scope, Guard, Acc) ->
    reads_rows(Quals, Expr, Scope, Guard, Acc);
reads({'case', _, Scrut, Clauses} = Ast, Scope, Guard, Acc) ->
    reads_branches(Ast, Scope, Guard, scrutinee_reads(Scrut, Clauses, Scope, Guard, Acc));
reads({'if', _, _} = Ast, Scope, Guard, Acc) ->
    reads_branches(Ast, Scope, Guard, Acc);
reads({op, _, 'andalso', A, B}, Scope, Guard, Acc) ->
    reads(B, Scope, both_hold(Guard, may(A, truthy, Scope)), reads(A, Scope, Guard, Acc));
reads({op, _, 'orelse', A, B}, Scope, Guard, Acc) ->
    reads(B, Scope, both_hold(Guard, may(A, false, Scope)), reads(A, Scope, Guard, Acc));
reads(Tuple, Scope, Guard, Acc) when is_tuple(Tuple) ->
    reads(tuple_to_list(Tuple), Scope, Guard, Acc);
reads(List, Scope, Guard, Acc) when is_list(List) ->
    lists:foldl(fun(E, A) -> reads(E, Scope, Guard, A) end, Acc, List);
reads(_, _Scope, _Guard, Acc) ->
    Acc.

reads_each(Tuple, Scope, Guard, Acc) ->
    reads(tuple_to_list(Tuple), Scope, Guard, Acc).

%% What a branch reads goes to visitors for whom the choice can take that branch
reads_branches(Choice, Scope, Guard, Acc0) ->
    lists:foldl(
        fun({{clause, _, Pats, Guards, Body}, Reached, Matched, Taken, Inner}, Acc) ->
            Acc1 = reads(Pats, Inner, both_hold(Guard, Reached), Acc),
            Acc2 = reads_guards(Guards, Inner, both_hold(Guard, Matched), Acc1),
            reads_body(Body, Inner, both_hold(Guard, Taken), Acc2)
        end,
        Acc0,
        branches_of(Choice, Scope)
    ).

%% A guard is asked for only when those before it don't settle it
reads_guards(Groups, Scope, Guard, Acc) ->
    {_, Reads} = lists:foldl(
        fun(Group, {Open, A}) ->
            {_, A1} = lists:foldl(
                fun(G, {Held, A2}) -> {both_hold(Held, may(G, true, Scope)), reads(G, Scope, Held, A2)} end,
                {Open, A}, Group),
            {both_hold(Open, element(2, guards_hold([Group], Scope))), A1}
        end,
        {Guard, Acc}, Groups),
    Reads.

%% The branches of a choice: [{Clause, Reached, Matched, Taken, ScopeInside}]. State can change any time, so what
%% depends on it counts as possible; what the server knows by itself (a prop, a permission, the case of a value) doesn't
%% change with state, and rules a branch out for good: `May andalso N < 5` can't be true when May isn't.
branches_of(Choice, Scope) ->
    Clauses = element(tuple_size(Choice), Choice),
    case {foreseen_choice(Choice, Scope), Clauses, Choice} of
        {_, [{clause, _, Pats, [], _} = Only], {'case', _, Scrut, _}} ->
            [{Only, 1, 1, 1, bind_matched(hd(Pats), Scrut, Scope)}];
        {true, _, _} ->
            [{C, 1, 1, condition({branch, Choice, I}, Scope, 1), bind_foreseen(Choice, I, Pats, Scope)}
             || {I, {clause, _, Pats, _, _} = C} <- lists:enumerate(Clauses)];
        {false, _, _} ->
            Values = case Choice of {'case', _, Of, _} -> leaves(Of, Scope); _ -> [] end,
            {Branches, _} = lists:mapfoldl(
                fun({clause, _, Pats, Guards, _} = C, Before) ->
                    {{Fits, Misses}, Inner} = case {Choice, Pats} of
                        {{'case', _, S, _}, [Pat]} -> {matches(Values, Pat, Scope), bind_matched(Pat, S, Scope)};
                        _ -> {{1, 0}, Scope}
                    end,
                    {Holds, Fails} = guards_hold(Guards, Inner),
                    Matched = both_hold(Before, Fits),
                    {{C, Before, Matched, both_hold(Matched, Holds), Inner}, both_hold(Before, either(Misses, Fails))}
                end,
                1, Clauses),
            Branches
    end.

%% {may hold, may not hold}
guards_hold([], _Scope) ->
    {1, 0};
guards_hold(Groups, Scope) ->
    {any_of([all_of([may(G, true, Scope) || G <- Group]) || Group <- Groups]),
     all_of([any_of([may(G, not_true, Scope) || G <- Group]) || Group <- Groups])}.

either(A, B) -> lyn_bdd:f_or(A, B).
any_of(Conditions) -> lists:foldl(fun lyn_bdd:f_or/2, 0, Conditions).
all_of(Conditions) -> lists:foldl(fun lyn_bdd:f_and/2, 1, Conditions).

%% {may match, may not match} for the values an expression can have
matches(Values, Pat, Scope) ->
    Each = [{G, match_one(A, Pat, S, Scope)} || {G, A, S} <- Values],
    Vars = [V || V <- all_vars(Pat)],
    Misses = case length(Vars) =:= length(lists:usort(Vars)) of
        true -> any_of([both_hold(G, No) || {G, {_, No}} <- Each]);
        false -> 1
    end,
    {any_of([both_hold(G, Yes) || {G, {Yes, _}} <- Each]), Misses}.

match_one(_, {var, _, '_'}, _, _) ->
    {1, 0};
match_one(Ast, {match, _, P1, P2}, S, Scope) ->
    {Y1, N1} = match_one(Ast, P1, S, Scope),
    {Y2, N2} = match_one(Ast, P2, S, Scope),
    {both_hold(Y1, Y2), either(N1, N2)};
match_one(Ast, {atom, _, B}, S, _) when is_boolean(B) ->
    {may(Ast, B, S), may(Ast, case B of true -> not_true; false -> not_false end, S)};
match_one(Ast, Pat, S, Scope) ->
    New = case Pat of {var, _, _} -> unknown([Pat], Scope) =/= []; _ -> false end,
    case New orelse (foreseen(Ast, S) andalso server_only(Pat, Scope)) of
        true when New ->
            {1, 0};
        true ->
            %% (of the two places in the code, the one further in knows the names of both)
            At = case length(maps:get(within, S, [])) > length(maps:get(within, Scope, [])) of true -> S; false -> Scope end,
            Yes = condition({'case', 0, Ast, [{clause, 0, [Pat], [], [{atom, 0, true}]}, {clause, 0, [{var, 0, '_'}], [], [{atom, 0, false}]}]}, At, 1),
            {Yes, lyn_bdd:f_not(Yes)};
        false ->
            match_parts(Ast, Pat, S, Scope)
    end.

match_parts({tuple, _, As}, {tuple, _, Ps}, S, Scope) when length(As) =:= length(Ps) ->
    Parts = [matches(leaves(A, S), P, Scope) || {A, P} <- lists:zip(As, Ps)],
    {all_of([Y || {Y, _} <- Parts]), any_of([N || {_, N} <- Parts])};
match_parts({tuple, _, _}, {tuple, _, _}, _, _) ->
    {0, 1};
match_parts({cons, L, A, As}, {cons, _, P, Ps}, S, Scope) ->
    match_parts({tuple, L, [A, As]}, {tuple, L, [P, Ps]}, S, Scope);
match_parts(Ast, Pat, S, _) ->
    case browser_test({Pat, Ast}, S) of
        1 -> {1, 1};
        Test -> {Test, lyn_bdd:f_not(Test)}
    end.

%% The scope after `Pat = Ast`, or in a branch with that pattern: what is known of the names in it
bind_matched({var, _, '_'}, _Ast, Scope) ->
    Scope;
bind_matched({match, _, P1, P2}, Ast, Scope) ->
    bind_matched(P2, Ast, bind_matched(P1, Ast, Scope));
bind_matched({tuple, _, Ps}, {tuple, _, As}, Scope) when length(Ps) =:= length(As) ->
    lists:foldl(fun({P, A}, S) -> bind_matched(P, A, S) end, Scope, lists:zip(Ps, As));
bind_matched(Pat, Ast, Scope) ->
    case {unknown([Pat], Scope), foreseen(Ast, Scope) andalso server_only(Pat, Scope), Pat} of
        {[], _, _} -> Scope;
        {_, true, _} -> bind_foreseen({'case', 0, Ast, [{clause, 0, [Pat], [], [{atom, 0, true}]}]}, 1, [Pat], Scope);
        {[V], false, {var, _, _}} -> bind_all([V], {expr, Ast, Scope}, Scope);
        {New, false, _} -> bind_all(New, Scope)
    end.

%% The expressions whose value Ast can have, and when: [{Condition, Ast, Scope}]
leaves(Ast, Scope) ->
    case foreseen(Ast, Scope) of
        true -> [{1, Ast, Scope}];
        false -> open_leaves(Ast, Scope)
    end.

open_leaves({var, _, V} = Var, Scope) ->
    VB = name(V),
    case {maps:get(VB, maps:get(bound, Scope, #{}), none), maps:get(VB, maps:get(derived, Scope, #{}), none)} of
        {{expr, Ast, At}, _} -> leaves(Ast, At);
        {none, Ast} when Ast =/= none -> leaves(Ast, Scope#{bound => #{}});
        _ -> [{1, Var, Scope}]
    end;
open_leaves(Choice, Scope) when element(1, Choice) =:= 'case'; element(1, Choice) =:= 'if' ->
    [{both_hold(Taken, G), A, S}
     || {{clause, _, _, _, Body}, _, _, Taken, Inner} <- branches_of(Choice, Scope), Taken =/= 0,
        {G, A, S} <- open_leaves({block, 0, Body}, Inner)];
open_leaves({block, _, Stmts}, Scope) ->
    leaves(lists:last(Stmts), lists:foldl(fun after_statement/2, Scope, lists:droplast(Stmts)));
open_leaves({match, _, _, Rhs}, Scope) ->
    leaves(Rhs, Scope);
open_leaves({call, _, Fun, Args} = Call, Scope) when element(1, Fun) =:= var; element(1, Fun) =:= 'fun' ->
    case called(Fun, Args, Scope) of
        none -> [{1, Call, Scope}];
        {Body, In} -> leaves(Body, In)
    end;
open_leaves(Ast, Scope) ->
    [{1, Ast, Scope}].

after_statement({match, _, Pat, Rhs}, Scope) -> bind_matched(Pat, Rhs, Scope);
after_statement(_, Scope) -> Scope.

%% May the browser find Ast to be true (or false, or anything but true, ...), as far as the server knows? An error counts
%% as `not_true` and `not_false`: a guard with one doesn't hold.
may(Ast, Is, Scope) ->
    any_of([both_hold(G, may_be(A, Is, S)) || {G, A, S} <- leaves(Ast, Scope)]).

may_be({atom, _, B}, Is, _) when is_boolean(B) ->
    case Is of
        true when B -> 1;
        truthy when B -> 1;
        false when not B -> 1;
        not_true when not B -> 1;
        not_false when B -> 1;
        _ -> 0
    end;
may_be(Ast, Is, Scope) ->
    case foreseen(Ast, Scope) of
        true when Is =:= truthy -> condition(Ast, Scope, 1);
        true when Is =:= not_true -> lyn_bdd:f_not(may_be(Ast, true, Scope));
        true when Is =:= not_false -> lyn_bdd:f_not(may_be(Ast, false, Scope));
        true -> condition({op, 0, '=:=', Ast, {atom, 0, Is}}, Scope, 1);
        false -> may_come(Ast, Is, Scope)
    end.

may_come({op, _, 'not', A}, Is, S) ->
    may(A, case Is of true -> false; truthy -> false; false -> true; not_true -> not_false; not_false -> not_true end, S);
may_come({op, _, 'andalso', A, B}, Is, S) ->
    case Is of
        true -> both_hold(may(A, true, S), may(B, true, S));
        truthy -> both_hold(may(A, truthy, S), may(B, truthy, S));
        false -> either(may(A, false, S), both_hold(may(A, true, S), may(B, false, S)));
        not_true -> either(may(A, not_true, S), may(B, not_true, S));
        not_false -> either(both_hold(may(A, true, S), may(B, not_false, S)), may_fail(A, S))
    end;
may_come({op, _, 'orelse', A, B}, Is, S) ->
    case Is of
        false -> both_hold(may(A, false, S), may(B, false, S));
        not_true -> either(both_hold(may(A, false, S), may(B, not_true, S)), may_fail(A, S));
        not_false -> either(may(A, not_false, S), may(B, not_false, S));
        _ -> either(may(A, Is, S), both_hold(may(A, false, S), may(B, Is, S)))
    end;
may_come({op, _, 'and', A, B}, Is, S) ->
    case Is of
        false -> either(may(A, false, S), may(B, false, S));
        not_true -> either(may(A, not_true, S), may(B, not_true, S));
        not_false -> any_of([both_hold(may(A, not_false, S), may(B, not_false, S)), may_fail(A, S), may_fail(B, S)]);
        _ -> both_hold(may(A, true, S), may(B, true, S))
    end;
may_come({op, _, 'or', A, B}, Is, S) ->
    case Is of
        false -> both_hold(may(A, false, S), may(B, false, S));
        not_true -> any_of([both_hold(may(A, not_true, S), may(B, not_true, S)), may_fail(A, S), may_fail(B, S)]);
        not_false -> either(may(A, not_false, S), may(B, not_false, S));
        _ -> either(may(A, true, S), may(B, true, S))
    end;
may_come({op, L, Op, {atom, _, B} = Known, A}, Is, S) when is_boolean(B), element(1, A) =/= atom ->
    may_come({op, L, Op, A, Known}, Is, S);
may_come({op, _, Op, A, {atom, _, B}}, Is, S) when is_boolean(B), (Op =:= '=:=' orelse Op =:= '==') ->
    Other = case B of true -> not_true; false -> not_false end,
    may(A, case Is of true -> B; truthy -> B; not_false -> case B of true -> not_false; false -> not_true end; _ -> Other end, S);
may_come({op, L, Op, A, {atom, _, B} = Known}, Is, S) when is_boolean(B), (Op =:= '=/=' orelse Op =:= '/=') ->
    may_come({op, L, 'not', {op, L, '=:=', A, Known}}, Is, S);
may_come(Ast, Is, S) ->
    Test = browser_test(Ast, S),
    case {Is, may_fail(Ast, S)} of
        _ when Test =:= 1 -> 1;
        {true, _} -> Test;
        {_, _} when Is =:= false; Is =:= not_true -> lyn_bdd:f_not(Test);
        {_, 0} -> Test;
        _ -> 1
    end.

%% May it end in an error, or give neither true nor false?
may_fail({op, _, Op, A, B}, _) when Op =:= '<'; Op =:= '>'; Op =:= '=<'; Op =:= '>='; Op =:= '=='; Op =:= '=:='; Op =:= '/='; Op =:= '=/=' ->
    case lists:all(fun(E) -> lists:member(element(1, E), [var, atom, integer, float, char, bin, string, nil]) end, [A, B]) of true -> 0; false -> 1 end;
may_fail({op, _, Op, A, B}, S) when Op =:= 'andalso'; Op =:= 'orelse'; Op =:= 'and'; Op =:= 'or' ->
    either(may_fail(A, S), may_fail(B, S));
may_fail({op, _, 'not', A}, S) ->
    may_fail(A, S);
may_fail(A, S) ->
    case foreseen(A, S) of
        true -> both_hold(may(A, not_true, S), may(A, not_false, S));
        false -> 1
    end.

%% Statements: what one binds the next ones know
reads_body(Stmts, Scope0, Guard, Acc0) ->
    {_, Reads} = lists:foldl(
        fun(Stmt, {Scope, Acc}) ->
            After = after_statement(Stmt, Scope),
            %% (the pattern after it: a name that is already bound is compared with)
            {After, reads(case Stmt of {match, _, P, _} -> P; _ -> [] end, After, Guard,
                reads(case Stmt of {match, _, _, R} -> R; _ -> Stmt end, Scope, Guard, Acc))}
        end,
        {Scope0, Acc0},
        Stmts
    ),
    Reads.

%% ---- Calls of a fun that is in sight: its body, with what it is called with in place of its parameters

%% none | {Ast, Scope}. Plain arguments go where the parameter was, so they are read where the fun reads them.
called(Fun, Args, Scope) ->
    case in_sight(Fun, Scope) of
        {Clauses, In, Internal} ->
            case lists:all(fun({clause, _, Ps, _, _}) -> length(Ps) =:= length(Args) end, Clauses) of
                true ->
                    put(?NODES_KEY, maps:get(jsx_nodes, In, #{})),
                    Renamed = [put_in(C, Args, Internal) || C <- Clauses],
                    In1 = In#{jsx_nodes => erase(?NODES_KEY)},
                    {as_choice(Renamed, Args), In1};
                false ->
                    none
            end;
        none ->
            none
    end.

in_sight({'fun', _, {clauses, Clauses}}, Scope) ->
    {Clauses, Scope, fun(Ps, _) -> [V || V <- collect_vars(Ps), is_known(V, Scope)] end};
in_sight({var, _, F}, Scope) ->
    Bound = maps:get(bound, Scope, #{}),
    case maps:is_key(name(F), Bound) of
        true -> none;
        false ->
            case maps:take(name(F), maps:get(hoisted, Scope, #{})) of
                {{'fun', _, {clauses, Clauses}}, Others} ->
                    Outer = fun(V) -> is_known(V, Scope#{bound => #{}}) andalso maps:get(V, maps:get(locals, Scope, #{}), true) =/= branch end,
                    Internal = fun(Ps, Body) -> lists:usort(collect_vars(Ps) ++ [V || V <- deep_vars(Body, Scope), not Outer(V)]) end,
                    Free = [V || {clause, _, Ps, Gs, Body} <- Clauses, V <- deep_vars([Gs, Body], Scope), not lists:member(V, collect_vars(Ps)), Outer(V)],
                    %% (a name that means something else where it is called)
                    case lists:any(fun(V) -> maps:is_key(V, Bound) end, Free) of
                        true -> none;
                        false -> {Clauses, Scope#{hoisted => Others}, Internal}
                    end;
                _ -> none
            end
    end;
in_sight(_, _) ->
    none.

is_known(V, Scope) ->
    lists:any(fun(K) -> maps:is_key(V, maps:get(K, Scope, #{})) end, [locals, states, derived, hoisted, setters, bound]).

put_in({clause, L, Ps, Gs, Body}, Args, Internal) ->
    Names = maps:from_list([{V, {var, 0, fresh_name(<<V/binary, "__">>)}} || V <- Internal(Ps, [Gs, Body])]),
    {Pats, Given} = lists:mapfoldl(
        fun({{var, _, V} = P, A}, M) when V =/= '_' ->
                case is_plain(A) andalso not is_shadowed(name(V), Body) of
                    true -> {{var, 0, '_'}, M#{name(V) => A}};
                    false -> {P, M}
                end;
           ({P, _}, M) -> {P, M}
        end,
        Names, lists:zip(Ps, Args)),
    {clause, L, rename(Pats, Names), rename(Gs, Given), rename(Body, Given)}.

%% Is the name bound once more further in, by a fun or a comprehension?
is_shadowed(V, Body) ->
    walk_any(Body, fun
        ({'fun', _, {clauses, Clauses}}) -> lists:any(fun({clause, _, Ps, _, _}) -> lists:member(V, collect_vars(Ps)) end, Clauses);
        ({generate, _, Pat, _}) -> lists:member(V, collect_vars(Pat));
        ({atom, _, _} = Node) ->
            case jsx_id(Node) of {ok, Id} -> is_shadowed(V, maps:to_list(maps:get(Id, get(?NODES_KEY)))); none -> false end;
        (M) when is_map(M) -> is_shadowed(V, maps:values(M));
        (_) -> false
    end).

is_plain({var, _, V}) -> V =/= '_';
is_plain({bin, _, [{bin_element, _, {string, _, _}, default, default}]}) -> true;
is_plain(Ast) -> lists:member(element(1, Ast), [atom, integer, float, char, nil]).

as_choice([{clause, _, Pats, [], Body}] = Clauses, Args) ->
    case kept(Clauses, Args) of
        [] -> {block, 0, Body};
        Columns -> {'case', 0, columns(Columns, Args), [{clause, 0, [columns(Columns, Pats)], [], Body}]}
    end;
as_choice(Clauses, Args) ->
    Columns = kept(Clauses, Args),
    {'case', 0, columns(Columns, Args), [{clause, L, [columns(Columns, Pats)], Gs, Body} || {clause, L, Pats, Gs, Body} <- Clauses]}.

%% The arguments that a pattern looks at, or that take work
kept(Clauses, Args) ->
    [I || {I, A} <- lists:enumerate(Args),
          not (is_plain(A) andalso lists:all(fun({clause, _, Ps, _, _}) -> element(3, lists:nth(I, Ps)) =:= '_' end, Clauses))].

columns([], _) -> {atom, 0, ok};
columns([I], List) -> lists:nth(I, List);
columns(Is, List) -> {tuple, 0, [lists:nth(I, List) || I <- Is]}.

rename({var, _, V} = Var, Names) ->
    maps:get(name(V), Names, Var);
rename({atom, L, _} = Node, Names) ->
    case jsx_id(Node) of
        {ok, Id} ->
            El = rename(maps:get(Id, get(?NODES_KEY)), Names),
            New = 1000000 + fresh_number(),
            put(?NODES_KEY, (get(?NODES_KEY))#{New => El}),
            {atom, L, binary_to_atom(<<"__lyn_jsx_", (integer_to_binary(New))/binary, "__">>, utf8)};
        none -> Node
    end;
rename(T, Names) when is_tuple(T) -> list_to_tuple(rename(tuple_to_list(T), Names));
rename([H | T], Names) -> [rename(H, Names) | rename(T, Names)];
rename(M, Names) when is_map(M) -> maps:map(fun(_, V) -> rename(V, Names) end, M);
rename(Other, _) -> Other.

%% The names in Ast, in its markup too
deep_vars(Ast, Scope) ->
    lists:usort(all_vars(Ast) ++ lists:append(collect(Ast, fun(Node) ->
        case jsx_id(Node) of
            {ok, Id} -> [deep_vars(el_code(maps:get(Id, maps:get(jsx_nodes, Scope, #{}))), Scope)];
            none -> []
        end
    end))).

el_code(#{attrs := Attrs, children := Children}) ->
    [E || #{kind := expr, value := #{ast := E}} <- Attrs] ++
        lists:append([case C of #{type := element} -> el_code(C); #{type := expr, ast := E} -> [E]; _ -> [] end || C <- Children]).

all_vars(Ast) ->
    collect(Ast, fun({var, _, V}) when V =/= '_' -> [name(V)]; (_) -> [] end).

fresh_name(Base) ->
    binary_to_atom(<<Base/binary, (integer_to_binary(fresh_number()))/binary>>, utf8).

fresh_number() ->
    N = get(?NAMES_KEY) + 1,
    put(?NAMES_KEY, N),
    N.

name({var, _, V}) -> name(V);
name(V) -> atom_to_binary(V, utf8).

%% ---- Lists: what stands behind a condition about a row goes to visitors who have such a row

reads_rows([], Expr, Scope, Guard, Acc) ->
    reads(Expr, Scope, Guard, Acc);
reads_rows([{generate, L, Pat0, List} | Rest0], Expr0, Scope, Guard, Acc0) ->
    Acc = reads(List, Scope, Guard, Acc0),
    %% (a generator's names are new ones)
    {Pat, Rest, Expr, In} = case [V || V <- collect_vars(Pat0), is_known(V, Scope)] of
        [] -> {Pat0, Rest0, Expr0, Scope};
        Known ->
            put(?NODES_KEY, maps:get(jsx_nodes, Scope, #{})),
            {P, R, E} = rename({Pat0, Rest0, Expr0}, maps:from_list([{V, {var, 0, fresh_name(<<V/binary, "__">>)}} || V <- Known])),
            {P, R, E, Scope#{jsx_nodes => erase(?NODES_KEY)}}
    end,
    Row = case Pat of {var, _, V1} when V1 =/= '_' -> Pat; _ -> {var, 0, fresh_name(<<"LynRow">>)} end,
    case {sources(Row, List, In), Pat, leaves(List, In)} of
        {none, {tuple, _, [Number, Item]}, [{1, {call, _, {remote, _, {atom, _, lists}, {atom, _, enumerate}}, Of}, At}]} ->
            Numbered = At#{bound => maps:merge(maps:get(bound, At, #{}), maps:get(bound, bind([Number], In), #{})), jsx_nodes => maps:get(jsx_nodes, In)},
            reads_rows([{generate, L, Item, lists:last(Of)} | Rest], Expr, Numbered, Guard, Acc);
        {none, _, _} ->
            reads_rows(Rest, Expr, bind([Pat], In), Guard, Acc);
        {Sources, _, _} ->
            Inside = in_rows(Row, In),
            {Fits, _} = case Pat of Row -> {1, 0}; _ -> matches([{1, Row, Inside}], Pat, Inside) end,
            leave_rows(reads_rows(Rest, Expr, bind_matched(Pat, Row, Inside), Fits, []), Row, Sources, Guard, Acc)
    end;
reads_rows([Filter | Rest], Expr, Scope, Guard, Acc) ->
    reads_rows(Rest, Expr, Scope, both_hold(Guard, may(Filter, true, Scope)), reads(Filter, Scope, Guard, Acc)).

in_rows(Row, Scope) ->
    Vars = [name(Row)],
    S = bind_all(Vars, server, Scope),
    S#{within => [{rows, Vars} | maps:get(within, Scope, [])]}.

%% Where the rows come from, if the server has them all: [{Condition, List, Scope, What a row must be to be there}], or
%% `none`. The browser may leave some out, turn them round or cut them off.
sources(Row, List, Scope) ->
    lists:foldl(
        fun(_, none) -> none;
           ({G, Ast, S}, Acc) ->
            case source(Row, Ast, S) of
                none -> none;
                Found -> [{both_hold(G, G1), L, S1, Conds} || {G1, L, S1, Conds} <- Found] ++ Acc
            end
        end,
        [], leaves(List, Scope)).

source(_Row, {nil, _}, _S) ->
    [];
source(Row, {op, _, '++', A, B}, S) ->
    case {sources(Row, A, S), sources(Row, B, S)} of
        {none, _} -> none;
        {_, none} -> none;
        {X, Y} -> X ++ Y
    end;
source(Row, {op, _, '--', A, _}, S) ->
    sources(Row, A, S);
source(Row, {call, _, {remote, _, {atom, _, lists}, {atom, _, Fn}}, Args} = Call, S) ->
    Of = case {Fn, Args} of
        {filter, [F, L]} -> {L, [{call, 0, F, [Row]}]};
        {_, [_, L]} when Fn =:= takewhile; Fn =:= dropwhile; Fn =:= sort; Fn =:= usort; Fn =:= keysort; Fn =:= nthtail -> {L, []};
        {_, [L]} when Fn =:= reverse; Fn =:= sort; Fn =:= usort; Fn =:= droplast; Fn =:= uniq -> {L, []};
        {sublist, [L | _]} -> {L, []};
        _ -> none
    end,
    case Of of
        none -> known_rows(Call, S);
        {From, Conds} ->
            case sources(Row, From, S) of
                none -> none;
                Found -> [{G, L1, S1, [{C, S} || C <- Conds] ++ Cs} || {G, L1, S1, Cs} <- Found]
            end
    end;
source(Row, {lc, _, {var, _, X} = Item, [{generate, _, Pat, L} | Quals]} = List, S) ->
    Whole = case Pat of {var, _, X} -> true; {match, _, {var, _, X}, _} -> true; {match, _, _, {var, _, X}} -> true; _ -> false end,
    case foreseen(List, S) orelse not Whole of
        true -> known_rows(List, S);
        false ->
            case sources(Row, L, S) of
                none -> none;
                Found ->
                    Filters = lists:takewhile(fun(Q) -> element(1, Q) =/= generate end, Quals),
                    Test = lists:foldr(fun(Q, T) -> {op, 0, 'andalso', Q, T} end, {atom, 0, true}, Filters),
                    Cond = {call, 0, {'fun', 0, {clauses, [{clause, 0, [Pat], [], [Test]}, {clause, 0, [{var, 0, '_'}], [], [{atom, 0, false}]}]}}, [Row]},
                    _ = Item,
                    [{G, L1, S1, [{Cond, S} | Cs]} || {G, L1, S1, Cs} <- Found]
            end
    end;
source(_Row, List, S) ->
    known_rows(List, S).

known_rows(List, S) ->
    case foreseen(List, S) of true -> [{1, List, S, []}]; false -> none end.

%% What was read for a row, as reads of the whole list: for visitors with a row for which that condition holds
leave_rows(Found, Row, Sources, Guard, Acc) ->
    From = [{G, List, S, all_of([may(C, true, in_rows(Row, CS)) || {C, CS} <- Conds])} || {G, List, S, Conds} <- Sources],
    {Reads, _} = lists:mapfoldl(
        fun({local, V, Path, Value, G}, Known) ->
            Outside = case Known of
                #{G := O} -> O;
                _ -> any_of([both_hold(SG, some_row(whatever_state(both_hold(G, C)), Row, List, S)) || {SG, List, S, C} <- From])
            end,
            {{local, V, Path, Value, both_hold(Guard, Outside)}, Known#{G => Outside}}
        end,
        #{}, Found),
    [R || R <- Reads, element(5, R) =/= 0] ++ Acc.

some_row(Holds, Row, List, Scope) ->
    #{decisions := All} = get(?FLOW_KEY),
    Ids = lyn_bdd:support(Holds),
    case lists:any(fun(Id) -> uses_any(maps:get(Id, All), [name(Row)]) end, Ids) of
        false ->
            Holds;
        true ->
            Nodes = erl_parse:abstract(maps:from_list(lyn_bdd:reachable(Holds)), 0),
            Tests = {map, 0, [{map_field_assoc, 0, {integer, 0, Id}, {'fun', 0, {clauses, [{clause, 0, [], [], [maps:get(Id, All)]}]}}} || Id <- Ids]},
            Test = {call, 0, {remote, 0, {atom, 0, lyn_component_context}, {atom, 0, holds}}, [{integer, 0, Holds}, Nodes, Tests]},
            condition({call, 0, {remote, 0, {atom, 0, lists}, {atom, 0, any}}, [{'fun', 0, {clauses, [{clause, 0, [Row], [], [Test]}]}}, List]}, Scope, 1)
    end.

%% `case User of #{<<"name">> := N} -> ...`: the keys of the patterns, not all of User. What a pattern only gives a name
%% goes to visitors for whom that pattern matches.
scrutinee_reads({var, _, V} = Var, Clauses, Scope, Guard, Acc) ->
    Keys = [pattern_keys(Pats) || {clause, _, Pats, _, _} <- Clauses],
    case Keys =/= [] andalso not lists:member(none, Keys) andalso is_server_var(name(V), Scope) of
        true ->
            case lists:append(Keys) of
                [] -> reads(Var, Scope, Guard, Acc);
                _ -> lists:append([keys_read(Var, Pat, Ks, Scope, Guard) || {{clause, _, [Pat], _, _}, Ks} <- lists:zip(Clauses, Keys), Ks =/= []]) ++ Acc
            end;
        false ->
            reads(Var, Scope, Guard, Acc)
    end;
scrutinee_reads(Scrut, _Clauses, Scope, Guard, Acc) ->
    reads(Scrut, Scope, Guard, Acc).

keys_read({var, _, V} = Var, Pat, Keys, Scope, Guard) ->
    {Fits, _} = matches([{1, Var, Scope}], Pat, Scope),
    [read(name(V), [K], Scope, case New andalso unknown([Of], Scope) =/= [] of true -> both_hold(Guard, Fits); false -> Guard end)
     || {K, Of} <- Keys, New <- [element(1, Of) =:= var]].

%% [{Key, Pattern of its value}] | none
pattern_keys([{var, _, '_'}]) -> [];
pattern_keys([{map, _, Fields}]) ->
    Ks = [case F of {map_field_exact, _, K, Of} -> {static_key(K), Of}; _ -> none end || F <- Fields],
    case [x || K <- Ks, K =:= none orelse element(1, K) =:= none] of [] -> [{K, Of} || {{ok, K}, Of} <- Ks]; _ -> none end;
pattern_keys(_) -> none.

field_read(KeyAst, V, Var, Scope, Guard, Acc) ->
    VB = atom_to_binary(V, utf8),
    case is_server_var(VB, Scope) of
        true ->
            case static_key(KeyAst) of
                {ok, K} -> [read(VB, [K], Scope, Guard) | Acc];
                none -> reads(KeyAst, Scope, Guard, [read(VB, [], Scope, Guard) | Acc])
            end;
        false ->
            reads(KeyAst, Scope, Guard, reads(Var, Scope, Guard, Acc))
    end.

%% What is bound by the patterns of a branch around it can only be read as that branch reads it
read(VB, Path, Scope, Guard) ->
    Value = case maps:get(VB, maps:get(locals, Scope)) of
        branch -> strip_lines(outside({var, 0, binary_to_atom(VB, utf8)}, Scope, undefined));
        _ -> var
    end,
    {local, VB, Path, Value, Guard}.

reads_el(#{attrs := Attrs, children := Children}, Scope, Guard0, Acc) ->
    Guard = case [A || #{name := <<"permission">>} = A <- Attrs] of
        [#{kind := string, value := P} | _] ->
            Perm = {bin, 0, [{bin_element, 0, {string, 0, unicode:characters_to_list(P)}, default, default}]},
            both_hold(Guard0, permission_condition(Perm, Scope, Guard0));
        [#{kind := expr, value := #{ast := E}} | _] ->
            Held = [case foreseen(P, S) of true -> both_hold(G, permission_condition(P, S, G)); false -> G end || {G, P, S} <- leaves(E, Scope)],
            both_hold(Guard0, any_of(Held));
        _ -> Guard0
    end,
    Acc1 = lists:foldl(
        fun(#{name := <<"permission">>, kind := expr, value := #{ast := E}}, A) -> reads(E, Scope, Guard0, A);
           (#{kind := expr, value := #{ast := E}}, A) -> reads(E, Scope, Guard, A);
           (_, A) -> A
        end,
        Acc,
        Attrs
    ),
    lists:foldl(
        fun(#{type := element} = C, A) -> reads_el(C, Scope, Guard, A);
           (#{type := expr, ast := E}, A) -> reads(E, Scope, Guard, A);
           (_, A) -> A
        end,
        Acc1,
        Children
    ).

is_server_var(VB, Scope) ->
    maps:is_key(VB, maps:get(locals, Scope, #{})) andalso
    not lists:any(fun(K) -> maps:is_key(VB, maps:get(K, Scope, #{})) end, [states, derived, bound, hoisted]).

static_key({bin, _, [{bin_element, _, {string, _, S}, default, default}]}) -> {ok, unicode:characters_to_binary(S)};
static_key({atom, _, A}) -> {ok, atom_to_binary(A, utf8)};
static_key({string, _, S}) -> {ok, unicode:characters_to_binary(S)};
static_key(_) -> none.

%% A fun's parameters and a generator's pattern bind all their variables
bind(Pats, Scope) ->
    bind_all(collect_vars(Pats), Scope).

%% The patterns of a `case` compare with variables that are already bound, and bind the others
bind_new(Pats, Scope) ->
    bind_all(unknown(Pats, Scope), Scope).

unknown(Pats, Scope) ->
    Known = fun(V) -> lists:any(fun(K) -> maps:is_key(V, maps:get(K, Scope, #{})) end, [locals, states, derived, bound]) end,
    [V || V <- collect_vars(Pats), not Known(V)].

bind_all(Vars, Scope) ->
    bind_all(Vars, true, Scope).

bind_all(Vars, As, Scope) ->
    Bound = lists:foldl(fun(V, B) -> B#{V => As} end, maps:get(bound, Scope, #{}), Vars),
    Scope#{bound => Bound}.

%% The browser works these out itself, and the server can too, to see which branch it will be
bind_foreseen(Choice, I, Pats, Scope) ->
    New = unknown(Pats, Scope),
    S = bind_all(New, server, Scope),
    S#{within => [{Choice, I, New} | maps:get(within, Scope, [])]}.

mark_hoisted_used(NameBin) ->
    St = get(?FLOW_KEY),
    put(?FLOW_KEY, St#{used_hoisted => maps:put(NameBin, true, maps:get(used_hoisted, St))}),
    ok.

used_hoisted() ->
    maps:keys(maps:get(used_hoisted, get(?FLOW_KEY))).

reset_hoisted(Names) ->
    put(?FLOW_KEY, (get(?FLOW_KEY))#{used_hoisted => maps:from_keys(Names, true)}),
    ok.

%% Build Erlang source expressions for `lyn_component_context:send_reads(LynPe, Nodes, Decisions, Reads)`
build_sends(FormatExprFun) ->
    St = get(?FLOW_KEY),
    Reads = lists:reverse(maps:get(reads, St)),
    Decisions = maps:get(decisions, St),
    UsedNodes = lists:foldl(
        fun(Read, Acc) ->
            Guard = element(tuple_size(Read), Read),
            lists:foldl(fun({Id, N}, M) -> M#{Id => N} end, Acc, lyn_bdd:reachable(Guard))
        end,
        #{},
        Reads
    ),
    UsedDecIds = lists:usort([element(1, N) || {_, N} <- maps:to_list(UsedNodes)]),
    NodesCode = code([
        <<"#{">>,
        lists:join(<<", ">>, [
            io_lib:format("~p => {~p, ~p, ~p}", [Id, V, Hi, Lo])
            || {Id, {V, Hi, Lo}} <- lists:sort(maps:to_list(UsedNodes))
        ]),
        <<"}">>
    ]),
    DecsCode = code([
        <<"#{">>,
        lists:join(<<", ">>, [
            io_lib:format("~p => fun() -> ~ts end", [Id, FormatExprFun(maps:get(Id, Decisions))])
            || Id <- UsedDecIds
        ]),
        <<"}">>
    ]),
    ReadsCode = code([
        <<"[">>,
        lists:join(<<", ">>, [
            io_lib:format("{local, ~p, ~p, ~ts, ~p}", [lyn_client_emitter:state_slot(VarBin), Path, read_code(VarBin, Value, FormatExprFun), Guard])
            || {local, VarBin, Path, Value, Guard} <- dedup_reads(Reads)
        ]),
        <<"]">>
    ]),
    #{nodes => NodesCode, decisions => DecsCode, reads => ReadsCode}.

%% Bytes in binaries written with ~p are characters of their own, as in all generated code
code(Parts) ->
    unicode:characters_to_binary(Parts).

read_code(VarBin, var, _Format) -> VarBin;
read_code(_VarBin, Ast, Format) -> [<<"{lyn_lazy, fun() -> ">>, Format(Ast), <<" end}">>].

dedup_reads(Reads) ->
    lists:usort(Reads).

collect_vars(Ast) ->
    lists:usort(collect_vars_acc(Ast, [])).

collect_vars_acc({var, _, V}, Acc) when V =/= '_' ->
    [atom_to_binary(V, utf8) | Acc];
collect_vars_acc(T, Acc) when is_tuple(T) ->
    lists:foldl(fun collect_vars_acc/2, Acc, tuple_to_list(T));
collect_vars_acc(L, Acc) when is_list(L) ->
    lists:foldl(fun collect_vars_acc/2, Acc, L);
collect_vars_acc(_, Acc) ->
    Acc.

walk_any(Node, Pred) ->
    case Pred(Node) of
        true -> true;
        false ->
            if
                is_tuple(Node) -> lists:any(fun(E) -> walk_any(E, Pred) end, tuple_to_list(Node));
                is_list(Node) -> lists:any(fun(E) -> walk_any(E, Pred) end, Node);
                true -> false
            end
    end.

strip_lines({function, _, _} = F) -> F;
strip_lines({T, _L, A}) -> {T, 0, strip_lines(A)};
strip_lines({T, _L, A, B}) -> {T, 0, strip_lines(A), strip_lines(B)};
strip_lines({T, _L, A, B, C}) -> {T, 0, strip_lines(A), strip_lines(B), strip_lines(C)};
strip_lines({T, _L, A, B, C, D}) -> {T, 0, strip_lines(A), strip_lines(B), strip_lines(C), strip_lines(D)};
strip_lines({clauses, Clauses}) -> {clauses, strip_lines(Clauses)};
strip_lines(L) when is_list(L) -> [strip_lines(E) || E <- L];
strip_lines(X) -> X.

collect(Ast, F) ->
    F(Ast) ++ case Ast of
        _ when is_tuple(Ast) -> collect(tuple_to_list(Ast), F);
        [H | T] -> collect(H, F) ++ collect(T, F);
        _ -> []
    end.
