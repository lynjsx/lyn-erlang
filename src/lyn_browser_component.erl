-module(lyn_browser_component).

%% The form in which the browser draws a component by itself: `<Pill label={Label} />` in markup that changes with
%% state. Pages get it only for the components their browser code draws (see lyn_component_registry:page_js/1).
%%   #{name, render: (state, props) => markup}              without state: part of the markup around it
%%   #{name, init: (props) => state, render, context}       with state: an instance of its own
%% (see runtime/components.js). A component that needs the server (it reads the database) has none: the reason is
%% kept, and it is an error only where the browser has to draw it.

-export([compile/3]).

compile(Fqn, Clauses, #{file := File, source := Source} = Env) ->
    Entry = fun() ->
        Js = entry(Fqn, Clauses, Env),
        Url = <<"lyn:///", Fqn/binary, ".drawn.js">>,
        Code = iolist_to_binary([<<"window.__lynC = window.__lynC || {}; window.__lynC[">>, lyn_json:encode(Fqn), <<"] = ">>, Js, <<";">>]),
        #{fqn => Fqn, js => lyn_source_map:strip(Js), debug_js => lyn_source_map:debug_code(Code, Url, Source, File), uses => lyn_client_emitter:take_uses(), remote_calls => lyn_client_emitter:take_remote_calls()}
    end,
    try {ok, lyn_client_emitter:isolated(Entry)}
    catch throw:{lyn_compile_error, Err} -> {error, Err}
    end.

entry(Fqn, [{clause, L, Ps, Guards, Body} | _] = Clauses, #{jsx_nodes := Jsx, server_fns := Fns, comp_map := Comps, file := File} = Env0) ->
    #{scope := Scope, stmts := Stmts, return_expr := Return} = lyn_flow:analyze_component(Body, lyn_flow:collect_vars(Ps), Jsx, Fns, Comps),
    Name = [<<"name: ">>, lyn_json:encode(Fqn)],
    case maps:size(maps:get(states, Scope)) of
        0 ->
            iolist_to_binary([<<"{ ">>, Name, <<", render: (s, p) => { ">>, lyn_client_emitter:emit_component(params(Ps), Clauses, Env0), <<" } }">>]);
        _ ->
            (maps:get(lives, Scope) =:= #{} andalso maps:get(calls, Scope) =:= []) orelse
                fail(File, L, <<"it has live() or call(), which only a component on the page itself can have">>),
            (length(Clauses) =:= 1 andalso Guards =:= []) orelse fail(File, L, <<"it has state and more than one clause">>),
            stateful(Name, Ps, Stmts, Return, Scope, Env0)
    end.

stateful(Name, Ps, Stmts, Return, Scope, Env0) ->
    Env1 = maps:merge(Env0, maps:with([states, setters, derived, hoisted], Scope)),
    Env2 = Env1#{async => lyn_client_emitter:async_helpers(maps:get(hoisted, Scope), Env1), mode => render},
    {ParamsJs, Env} = lyn_client_emitter:emit_statements([{match, 1, P, {js, From}} || {P, From} <- lists:zip(Ps, params(Ps))], Env2, false),
    {LocalsJs, EnvBody} = lyn_client_emitter:emit_statements(locals(Stmts, Scope), Env, false),
    RenderJs = lyn_client_emitter:emit_render(Return, EnvBody),
    InitJs = init(Stmts, Scope, Env),
    Helpers = helpers([], maps:get(hoisted, Scope), EnvBody),
    Contexts = maps:fold(fun(V, #{key := K}, Acc) -> Acc#{lyn_client_emitter:state_slot(V) => K} end, #{}, maps:get(contexts, Scope)),
    iolist_to_binary([
        <<"{ ">>, Name,
        [[<<", context: ">>, lyn_json:encode(Contexts)] || maps:size(Contexts) > 0],
        <<", init: (p) => { const s = {}; ">>, ParamsJs, <<" ">>, Helpers, InitJs, <<" return s; }">>,
        <<", render: (s, p) => { ">>, ParamsJs, <<" ">>, Helpers, LocalsJs, <<" return ">>, RenderJs, <<"; } }">>
    ]).

%% The statements besides state, its own funs and what is worked out from state (that is written where it is used)
locals(Stmts, _Scope) ->
    lists:flatmap(
        fun({local, _, _, Stmt}) -> [Stmt];
           ({stmt, {match, _, {var, _, _}, {'fun', _, _}}}) -> [];
           ({stmt, Stmt}) -> [Stmt];
           (_) -> []
        end, Stmts).

init(Stmts, Scope, Env0) ->
    {Js, _} = lists:mapfoldl(
        fun(Stmt, Env) ->
            case Stmt of
                {state, Var, _, Init, _} -> {set(Var, Init, Env), Env};
                {context, Var, _, Default, _} -> {set(Var, Default, Env), Env};
                _ -> lyn_client_emitter:emit_statements(locals([Stmt], Scope), Env, false)
            end
        end, Env0, Stmts),
    lists:join(<<" ">>, Js).

set(Var, Init, Env) ->
    <<"s.", (lyn_client_emitter:state_slot(Var))/binary, " = ", (lyn_client_emitter:emit_render(Init, Env))/binary, ";">>.

helpers(Done, Hoisted, Env) ->
    case [N || N <- lyn_flow:used_hoisted(), not lists:member(N, Done), maps:is_key(N, Hoisted)] of
        [] -> [];
        [Name | _] -> [lyn_client_emitter:emit_helper(Name, maps:get(Name, Hoisted), Env), <<" ">> | helpers([Name | Done], Hoisted, Env)]
    end.

%% Where the arguments are in the props: by name, and a component with one argument gets all props when there is none
%% of that name (as on the server, see lyn_file_compiler)
params([{var, _, V}]) when V =/= '_' ->
    [<<"__pe.php.lyn_param(p, ", (key(V))/binary, ")">>];
params([_]) ->
    [<<"p">>];
params(Ps) ->
    [case P of {var, _, V} when V =/= '_' -> <<"__pe.php.erl_get(p, ", (key(V))/binary, ")">>; _ -> <<"null">> end || P <- Ps].

key(V) ->
    lyn_json:encode(lyn_client_emitter:state_slot(atom_to_binary(V, utf8))).

-spec fail(term(), term(), binary()) -> no_return().
fail(File, {L, C}, Msg) -> lyn_compile_error:raise(Msg, File, L, C);
fail(File, L, Msg) -> lyn_compile_error:raise(Msg, File, L, 1).
