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

%% Can Ast produce JSX markup?
is_markup(Ast, Scope) ->
    JsxNodes = maps:get(jsx_nodes, Scope, #{}),
    walk_any(Ast, fun(Node) ->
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

%% Expr, which may use what the patterns of the branches around it bind, as an expression that works outside them
outside(Expr, Scope, Default) ->
    lists:foldl(
        fun({Choice, I, Vars}, E) ->
            Used = collect_vars(E),
            case lists:any(fun(V) -> lists:member(V, Used) end, Vars) of
                true -> in_branch(Choice, I, E, Default);
                false -> E
            end
        end,
        Expr,
        maps:get(within, Scope, [])
    ).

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
    Found = [R || R <- reads(Ast, Scope, Guard, []), element(tuple_size(R), R) =/= 0],
    St = get(?FLOW_KEY),
    put(?FLOW_KEY, St#{reads => Found ++ maps:get(reads, St)}),
    ok.

%% Only the fields that are asked for are sent, not the whole map
reads({call, _, {remote, _, {atom, _, maps}, {atom, _, Fn}}, [KeyAst, {var, _, V} = Var | Rest]}, Scope, Guard, Acc)
  when Fn =:= get; Fn =:= is_key ->
    reads(Rest, Scope, Guard, field_read(KeyAst, V, Var, Scope, Guard, Acc));
reads({call, _, {remote, _, {atom, _, lyn}, {atom, _, prop}}, [{var, _, V} = Var, KeyAst]}, Scope, Guard, Acc) ->
    field_read(KeyAst, V, Var, Scope, Guard, Acc);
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
                        {{ok, DExpr}, _} -> reads(DExpr, Scope, Guard, Acc);
                        {_, {FunAst, Others}} -> reads(FunAst, Scope#{hoisted => Others}, Guard, Acc);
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
            Inner = bind(Params, Scope),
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
    {S2, Acc1} = lists:foldl(
        fun({generate, _, Pat, ListExpr}, {S, A}) -> {bind(Pat, S), reads(ListExpr, S, Guard, A)};
           (Filter, {S, A}) -> {S, reads(Filter, S, Guard, A)}
        end,
        {Scope, Acc},
        Quals
    ),
    reads(Expr, S2, Guard, Acc1);
reads({'case', _, Scrut, Clauses} = Ast, Scope, Guard, Acc) ->
    reads_branches(Ast, Clauses, Scope, Guard, scrutinee_reads(Scrut, Clauses, Scope, Guard, Acc));
reads({'if', _, Clauses} = Ast, Scope, Guard, Acc) ->
    reads_branches(Ast, Clauses, Scope, Guard, Acc);
reads({op, _, 'andalso', A, B}, Scope, Guard, Acc) ->
    Acc1 = reads(A, Scope, Guard, Acc),
    case foreseen(A, Scope) of
        true -> reads(B, Scope, both_hold(Guard, condition(A, Scope, Guard)), Acc1);
        false -> reads(B, Scope, Guard, Acc1)
    end;
reads(Tuple, Scope, Guard, Acc) when is_tuple(Tuple) ->
    reads(tuple_to_list(Tuple), Scope, Guard, Acc);
reads(List, Scope, Guard, Acc) when is_list(List) ->
    lists:foldl(fun(E, A) -> reads(E, Scope, Guard, A) end, Acc, List);
reads(_, _Scope, _Guard, Acc) ->
    Acc.

%% Branches of a choice the server decides are read only by visitors for whom it takes that branch
reads_branches(Ast, Clauses, Scope, Guard, Acc0) ->
    ByServer = foreseen_choice(Ast, Scope),
    lists:foldl(
        fun({I, {clause, _, Pats, Guards, Body}}, A) ->
            {G, Inner} = case ByServer of
                true -> {both_hold(Guard, condition({branch, Ast, I}, Scope, Guard)), bind_foreseen(Ast, I, Pats, Scope)};
                false -> {Guard, bind_new(Pats, Scope)}
            end,
            reads_body(Body, Inner, G, reads(Guards, Inner, Guard, reads(Pats, Inner, Guard, A)))
        end,
        Acc0,
        lists:enumerate(Clauses)
    ).

%% Statements: what one binds the next ones know
reads_body(Stmts, Scope0, Guard, Acc0) ->
    {_, Reads} = lists:foldl(
        fun(Stmt, {Scope, Acc}) ->
            After = case Stmt of
                {match, _, {var, _, _} = Var, Rhs} ->
                    case foreseen(Rhs, Scope) of
                        true -> bind_foreseen({block, 0, [Stmt]}, 0, [Var], Scope);
                        false -> bind_new([Var], Scope)
                    end;
                {match, _, Pat, _} -> bind_new([Pat], Scope);
                _ -> Scope
            end,
            %% (the pattern after it: a name that is already bound is compared with)
            {After, reads(case Stmt of {match, _, P, _} -> P; _ -> [] end, After, Guard,
                reads(case Stmt of {match, _, _, R} -> R; _ -> Stmt end, Scope, Guard, Acc))}
        end,
        {Scope0, Acc0},
        Stmts
    ),
    Reads.

%% `case User of #{<<"name">> := N} -> ...`: the keys of the patterns, not all of User
scrutinee_reads({var, _, V} = Var, Clauses, Scope, Guard, Acc) ->
    Keys = [pattern_keys(Pats) || {clause, _, Pats, _, _} <- Clauses],
    case Keys =/= [] andalso not lists:member(none, Keys) andalso is_server_var(atom_to_binary(V, utf8), Scope) of
        true ->
            VB = atom_to_binary(V, utf8),
            case lists:usort(lists:append(Keys)) of
                [] -> reads(Var, Scope, Guard, Acc);
                Ks -> [read(VB, [K], Scope, Guard) || K <- Ks] ++ Acc
            end;
        false ->
            reads(Var, Scope, Guard, Acc)
    end;
scrutinee_reads(Scrut, _Clauses, Scope, Guard, Acc) ->
    reads(Scrut, Scope, Guard, Acc).

pattern_keys([{var, _, '_'}]) -> [];
pattern_keys([{map, _, Fields}]) ->
    Ks = [case F of {map_field_exact, _, K, _} -> static_key(K); _ -> none end || F <- Fields],
    case lists:member(none, Ks) of true -> none; false -> [K || {ok, K} <- Ks] end;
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
            case foreseen(E, Scope) of
                true -> both_hold(Guard0, permission_condition(E, Scope, Guard0));
                false -> Guard0
            end;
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
strip_lines(L) when is_list(L) -> [strip_lines(E) || E <- L];
strip_lines(X) -> X.
