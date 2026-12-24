-module(lyn_client_emitter).

%% What can't run in a browser is a compile error here, never code that quietly does something else.
%%
%% Compiles Erlang AST expressions, statements, event handlers, hoisted helpers,
%% and reactive JSX blocks into minimal ES2020 JavaScript targeting `window.__lyn` / `__pe` / `__pe.php.*`.

-export([
    reset_flags/0,
    take_server_calls/0,
    take_nav_used/0,
    take_remote_calls/0,
    take_uses/0,
    record_rpc/3,
    emit_statements/3,
    emit_component/3,
    emit_helper/3,
    isolated/1,
    emit_render/2,
    emit_handler/3,
    async_helpers/2,
    browser_function/1,
    emit_hoisted_helper/2,
    state_slot/1
]).

-define(ASYNC_KEY, lyn_ce_async).
-define(RPC_CALLS_KEY, lyn_ce_rpc_calls).
-define(NAV_KEY, lyn_ce_nav).
-define(SEQ_KEY, lyn_ce_seq).
-define(USES_KEY, lyn_ce_uses).

-define(STD_LISTS, #{
    <<"map">> => <<"lists_map">>, <<"filter">> => <<"lists_filter">>, <<"filtermap">> => <<"lists_filtermap">>,
    <<"foldl">> => <<"lists_foldl">>, <<"foldr">> => <<"lists_foldr">>, <<"any">> => <<"lists_any">>,
    <<"all">> => <<"lists_all">>, <<"member">> => <<"lists_member">>, <<"nth">> => <<"lists_nth">>,
    <<"nthtail">> => <<"lists_nthtail">>, <<"reverse">> => <<"lists_reverse">>, <<"sort">> => <<"lists_sort">>,
    <<"usort">> => <<"lists_usort">>, <<"uniq">> => <<"lists_uniq">>, <<"flatten">> => <<"lists_flatten">>,
    <<"append">> => <<"lists_append">>, <<"flatmap">> => <<"lists_flatmap">>, <<"foreach">> => <<"lists_foreach">>,
    <<"sublist">> => <<"lists_sublist">>, <<"last">> => <<"lists_last">>, <<"droplast">> => <<"lists_droplast">>,
    <<"delete">> => <<"lists_delete">>, <<"sum">> => <<"lists_sum">>, <<"min">> => <<"lists_min">>,
    <<"max">> => <<"lists_max">>, <<"seq">> => <<"lists_seq">>, <<"join">> => <<"lists_join">>,
    <<"enumerate">> => <<"lists_enumerate">>, <<"search">> => <<"lists_search">>, <<"keyfind">> => <<"lists_keyfind">>,
    <<"partition">> => <<"lists_partition">>, <<"zip">> => <<"lists_zip">>, <<"keysort">> => <<"lists_keysort">>,
    <<"duplicate">> => <<"lists_duplicate">>, <<"concat">> => <<"lists_concat">>
}).

-define(STD_MAPS, #{
    <<"get">> => <<"maps_get">>, <<"put">> => <<"maps_put">>, <<"remove">> => <<"maps_remove">>,
    <<"merge">> => <<"maps_merge">>, <<"keys">> => <<"maps_keys">>, <<"values">> => <<"maps_values">>,
    <<"is_key">> => <<"maps_is_key">>, <<"size">> => <<"maps_size">>, <<"with">> => <<"maps_with">>,
    <<"without">> => <<"maps_without">>, <<"update_with">> => <<"maps_update_with">>,
    <<"to_list">> => <<"maps_to_list">>, <<"from_list">> => <<"maps_from_list">>,
    <<"find">> => <<"maps_find">>, <<"map">> => <<"maps_map">>, <<"filter">> => <<"maps_filter">>,
    <<"fold">> => <<"maps_fold">>, <<"new">> => <<"maps_new">>
}).

-define(STD_STRING, #{
    <<"trim">> => <<"string_trim">>, <<"uppercase">> => <<"string_uppercase">>, <<"lowercase">> => <<"string_lowercase">>,
    <<"titlecase">> => <<"string_titlecase">>, <<"length">> => <<"string_length">>, <<"find">> => <<"string_find">>,
    <<"prefix">> => <<"string_prefix">>, <<"split">> => <<"string_split">>, <<"replace">> => <<"string_replace">>,
    <<"slice">> => <<"string_slice">>, <<"reverse">> => <<"string_reverse">>, <<"pad">> => <<"string_pad">>,
    <<"equal">> => <<"string_equal">>, <<"to_integer">> => <<"string_to_integer">>, <<"to_float">> => <<"string_to_float">>,
    <<"is_empty">> => <<"string_is_empty">>
}).

-define(STD_BINARY, #{
    <<"split">> => <<"binary_split">>, <<"replace">> => <<"binary_replace">>, <<"match">> => <<"binary_match">>,
    <<"part">> => <<"binary_part">>, <<"copy">> => <<"binary_copy">>, <<"to_integer">> => <<"binary_to_integer">>,
    <<"to_float">> => <<"binary_to_float">>
}).

-define(STD_MATH, #{
    <<"sqrt">> => <<"math_sqrt">>, <<"pow">> => <<"math_pow">>, <<"log">> => <<"math_log">>,
    <<"floor">> => <<"math_floor">>, <<"ceil">> => <<"math_ceil">>
}).

-define(KERNEL_FNS, #{
    <<"length">> => <<"length">>, <<"byte_size">> => <<"byte_size">>, <<"map_size">> => <<"map_size">>,
    <<"tuple_size">> => <<"tuple_size">>, <<"element">> => <<"element">>, <<"hd">> => <<"hd">>, <<"tl">> => <<"tl">>,
    <<"abs">> => <<"abs">>, <<"round">> => <<"round">>, <<"trunc">> => <<"trunc">>, <<"floor">> => <<"floor">>,
    <<"ceil">> => <<"ceil">>, <<"min">> => <<"min">>, <<"max">> => <<"max">>, <<"rem">> => <<"rem">>, <<"div">> => <<"div">>,
    <<"is_binary">> => <<"is_binary">>, <<"is_integer">> => <<"is_integer">>, <<"is_float">> => <<"is_float">>,
    <<"is_number">> => <<"is_number">>, <<"is_boolean">> => <<"is_boolean">>, <<"is_list">> => <<"is_list">>,
    <<"is_map">> => <<"is_map">>, <<"is_tuple">> => <<"is_tuple">>, <<"is_atom">> => <<"is_atom">>,
    <<"integer_to_binary">> => <<"integer_to_binary">>, <<"integer_to_list">> => <<"integer_to_list">>,
    <<"binary_to_integer">> => <<"binary_to_integer">>, <<"list_to_integer">> => <<"list_to_integer">>,
    <<"float_to_binary">> => <<"float_to_binary">>, <<"binary_to_float">> => <<"binary_to_float">>,
    <<"atom_to_binary">> => <<"atom_to_binary">>, <<"binary_to_atom">> => <<"binary_to_atom">>,
    <<"list_to_binary">> => <<"list_to_binary">>, <<"binary_to_list">> => <<"binary_to_list">>,
    <<"iolist_to_binary">> => <<"iolist_to_binary">>, <<"to_string">> => <<"to_string">>,
    <<"classes">> => <<"classes">>, <<"trim">> => <<"trim">>, <<"strtolower">> => <<"strtolower">>,
    <<"strtoupper">> => <<"strtoupper">>, <<"strlen">> => <<"strlen">>, <<"str_contains">> => <<"str_contains">>,
    <<"str_starts_with">> => <<"str_starts_with">>, <<"str_ends_with">> => <<"str_ends_with">>,
    <<"sprintf">> => <<"sprintf">>, <<"number_format">> => <<"number_format">>,
    <<"json_encode">> => <<"json_encode">>, <<"json_decode">> => <<"json_decode">>,
    <<"rawurlencode">> => <<"rawurlencode">>, <<"escape_html">> => <<"escape_html">>,
    <<"error">> => <<"erl_error">>, <<"throw">> => <<"erl_throw">>,
    <<"slugify">> => <<"slugify">>, <<"humanize">> => <<"humanize">>,
    <<"z_index">> => <<"z_index">>, <<"z_index_next">> => <<"z_index_next">>,
    <<"z_index_current">> => <<"z_index_current">>, <<"z_index_release">> => <<"z_index_release">>,
    <<"is_allowed">> => <<"is_allowed">>, <<"can">> => <<"can">>,
    <<"e_value">> => <<"e_value">>, <<"e_checked">> => <<"e_checked">>, <<"e_key">> => <<"e_key">>,
    <<"e_prevent">> => <<"e_prevent">>, <<"e_stop">> => <<"e_stop">>
}).

-define(JS_GLOBALS, #{
    <<"window">> => true, <<"document">> => true, <<"console">> => true, <<"Math">> => true,
    <<"Date">> => true, <<"JSON">> => true, <<"Array">> => true, <<"Object">> => true,
    <<"FormData">> => true, <<"URL">> => true, <<"URLSearchParams">> => true,
    <<"localStorage">> => true, <<"sessionStorage">> => true, <<"navigator">> => true,
    <<"location">> => true, <<"history">> => true, <<"setTimeout">> => true,
    <<"clearTimeout">> => true, <<"setInterval">> => true, <<"clearInterval">> => true,
    <<"fetch">> => true, <<"parseInt">> => true, <<"parseFloat">> => true,
    <<"encodeURIComponent">> => true, <<"decodeURIComponent">> => true
}).

reset_flags() ->
    put(?RPC_CALLS_KEY, []),
    put(?NAV_KEY, false),
    put(?SEQ_KEY, 0),
    put(?USES_KEY, []),
    ok.

%% The functions called over RPC, as `module:function`
take_server_calls() ->
    lists:usort([Fqn || {Fqn, _Arity, _Line} <- calls_so_far()]).

%% The same with arity and line, for the check that they are there
take_remote_calls() ->
    Calls = lists:usort(calls_so_far()),
    put(?RPC_CALLS_KEY, []),
    Calls.

calls_so_far() ->
    case get(?RPC_CALLS_KEY) of undefined -> []; L -> L end.

%% Runs Fun with flags of its own, and puts the others back
isolated(Fun) ->
    Keys = [?RPC_CALLS_KEY, ?NAV_KEY, ?SEQ_KEY, ?USES_KEY, ?ASYNC_KEY, lyn_flow_state],
    Saved = [{K, get(K)} || K <- Keys],
    reset_flags(),
    put(?ASYNC_KEY, false),
    try Fun() after [put(K, V) || {K, V} <- Saved] end.

%% The components browser code draws, by the name it uses
take_uses() ->
    Uses = case get(?USES_KEY) of undefined -> []; U -> lists:usort(U) end,
    put(?USES_KEY, []),
    Uses.

take_nav_used() ->
    Used = get(?NAV_KEY) =:= true,
    put(?NAV_KEY, false),
    Used.

record_rpc(Fqn, Arity, Anno) ->
    put(?RPC_CALLS_KEY, [{Fqn, Arity, line(Anno)} | calls_so_far()]),
    put(?ASYNC_KEY, true),
    ok.

%% A name no other code of this module uses
fresh(Prefix) ->
    N = case get(?SEQ_KEY) of undefined -> 0; I -> I end,
    put(?SEQ_KEY, N + 1),
    <<Prefix/binary, (integer_to_binary(N))/binary>>.

line({L, _}) -> L;
line(L) when is_integer(L) -> L;
line(Anno) -> try erl_anno:line(Anno) catch _:_ -> 1 end.

column({_, C}) -> C;
column(_) -> 1.

-spec fail(map(), term(), iodata()) -> no_return().
fail(Env, Anno, Msg) ->
    lyn_compile_error:raise(iolist_to_binary(Msg), maps:get(file, Env, <<"<eval>">>), max(1, line(Anno)), column(Anno)).

%% Is this a function of Lyn's that browser code can call without a module name?
browser_function(Name) ->
    maps:is_key(Name, ?KERNEL_FNS) orelse maps:is_key(Name, ?JS_GLOBALS).

%% Emits with Fun, telling whether the code it gives waits for something
track_async(Fun) ->
    Outer = get(?ASYNC_KEY),
    put(?ASYNC_KEY, false),
    try
        Js = Fun(),
        {Js, get(?ASYNC_KEY) =:= true}
    after
        put(?ASYNC_KEY, Outer)
    end.

%% What a page shows, of an expression or JSX node: it can't wait for the server or change state
emit_render(What, Env0) ->
    Env = Env0#{mode => render},
    {Js, Async} = track_async(fun() -> case What of #{type := element} -> emit_jsx(What, Env); _ -> emit_expr(What, Env) end end),
    case Async of
        false -> Js;
        true ->
            {Fqn, _, Line} = case calls_so_far() of [C | _] -> C; [] -> {<<"a function that waits for the server">>, 0, 1} end,
            fail(Env, Line, [<<"The browser can't wait for ">>, Fqn, <<" while it draws the page. Call it in an event handler and keep its answer in state, "
                "or work the value out before the markup">>])
    end.

%% Which local funs wait for the server, also through each other
async_helpers(Hoisted, Env) ->
    async_helpers(Hoisted, Env, #{}).

async_helpers(Hoisted, Env, Known) ->
    Next = maps:filtermap(
        fun(_Name, FunAst) ->
            Saved = {get(?RPC_CALLS_KEY), get(?NAV_KEY), get(?SEQ_KEY), lyn_flow:used_hoisted()},
            try emit_hoisted_helper(FunAst, Env#{async => Known}) of
                {true, _, _} -> {true, true};
                _ -> false
            catch
                %% A fun that only server code uses may do what a browser can't
                throw:{lyn_compile_error, _} -> false
            after
                {Rpc, Nav, Seq, Used} = Saved,
                put(?RPC_CALLS_KEY, Rpc), put(?NAV_KEY, Nav), put(?SEQ_KEY, Seq),
                lyn_flow:reset_hoisted(Used)
            end
        end,
        Hoisted
    ),
    case maps:size(Next) =:= maps:size(Known) of
        true -> Next;
        false -> async_helpers(Hoisted, Env, Next)
    end.

mark_nav() ->
    put(?NAV_KEY, true),
    ok.

emit_handler(Ast, Env0, Opts) ->
    Env = Env0#{mode => handler},
    Returns = maps:get(returns, Opts, false),
    Hoisted = maps:get(hoisted, Env, #{}),
    {{EvName, BodyJs}, IsAsync} = track_async(fun() ->
        case Ast of
            {'fun', _, {clauses, [{clause, _, Ps, [], Body}]}} ->
                case plain_params(Ps) of
                    {ok, Names} ->
                        Env1 = bind_names(Names, Env),
                        Ev = case Names of [P | _] when P =/= <<"_">> -> js_var(P); _ -> <<"__e">> end,
                        {Ev, emit_stmts(Body, Env1, Returns)};
                    none ->
                        {<<"__e">>, emit_fun_clauses([<<"__e">>], element(2, element(3, Ast)), Env)}
                end;
            {'fun', L, {clauses, [{clause, _, Ps, _, _} | _] = Clauses}} ->
                length(Ps) =< 1 orelse fail(Env, L, <<"An event handler gets one argument, the event">>),
                {<<"__e">>, emit_fun_clauses([<<"__e">> || _ <- Ps], Clauses, Env)};
            {'fun', L, {function, Fn, 0}} ->
                {<<"__e">>, emit_stmts([{call, L, {atom, L, Fn}, []}], Env, Returns)};
            {var, L, V} ->
                case maps:find(atom_to_binary(V, utf8), Hoisted) of
                    %% onClick={Save}: call the local fun, with the event if it takes one
                    {ok, {'fun', _, {clauses, [{clause, _, Ps, _, _} | _]}}} ->
                        Args = case Ps of [] -> []; [_ | _] -> [{js, <<"__e">>}] end,
                        {<<"__e">>, emit_stmts([{call, L, Ast, Args}], Env, Returns)};
                    %% onClick={OnSave}, a handler the component was given
                    error ->
                        {<<"__e">>, <<"const __h = ", (emit_expr(Ast, Env))/binary, "; if (typeof __h === 'function') return __h(s, p, __e);">>}
                end;
            _ ->
                {<<"__e">>, emit_stmts([Ast], Env, Returns)}
        end
    end),
    Prefix = case IsAsync of true -> <<"async ">>; false -> <<>> end,
    <<Prefix/binary, "(s, p, ", EvName/binary, ") => { ", BodyJs/binary, " }">>.

emit_hoisted_helper({'fun', _, {clauses, Clauses}}, Env0) ->
    {{Params, BodyJs}, IsAsync} = track_async(fun() -> emit_fun_parts(Clauses, Env0#{mode => helper}) end),
    {IsAsync, iolist_to_binary(lists:join(<<", ">>, Params)), BodyJs}.

%% A local fun as a function of the island's code. It gets the state and props of the island that calls it.
emit_helper(Name, FunAst, Env) ->
    {IsAsync, ParamsJs, BodyJs} = emit_hoisted_helper(FunAst, Env),
    Pfx = case IsAsync of true -> <<"async ">>; false -> <<>> end,
    Args = case ParamsJs of <<>> -> <<"s, p">>; _ -> <<"s, p, ", ParamsJs/binary>> end,
    <<"const __lh_", Name/binary, " = ", Pfx/binary, "(", Args/binary, ") => { ", BodyJs/binary, " };">>.

%% Statements one after another; gives their code and the scope after them
emit_statements(Exprs, Env, ReturnLast) ->
    {JsList, Env1} = emit_stmts_loop(Exprs, Env, ReturnLast, []),
    {iolist_to_binary(lists:join(<<" ">>, lists:reverse(JsList))), Env1}.

%% A component without state, as statements that return its markup. Params: where its arguments come from
emit_component(Params, Clauses, Env) ->
    emit_fun_clauses(Params, Clauses, Env#{mode => render}).

%% The parameters and body (with its `return`) of a fun
emit_fun_parts([{clause, _, Ps, Guards, Body}] = Clauses, Env) ->
    case Guards =:= [] andalso plain_params(Ps) of
        {ok, Names} ->
            {[case N of <<"_">> -> fresh(<<"__u">>); _ -> js_var(N) end || N <- Names], emit_stmts(Body, bind_names(Names, Env), true)};
        _ ->
            emit_matching_parts(Clauses, Env)
    end;
emit_fun_parts(Clauses, Env) ->
    emit_matching_parts(Clauses, Env).

emit_matching_parts([{clause, _, Ps, _, _} | _] = Clauses, Env) ->
    Params = [fresh(<<"__a">>) || _ <- Ps],
    {Params, emit_fun_clauses(Params, Clauses, Env)}.

%% A fun's parameters are new variables, whatever has their name outside it
emit_fun_clauses(Params, Clauses, Env) ->
    emit_clauses(Params, [{clause, L, Ps, Gs, Body} || {clause, L, Ps, Gs, Body} <- Clauses], Env, fun(Ps) -> lyn_flow:collect_vars(Ps) end,
        <<"function_clause">>).

plain_params(Ps) ->
    Names = [atom_to_binary(V, utf8) || {var, _, V} <- Ps],
    Named = [N || N <- Names, N =/= <<"_">>],
    case length(Names) =:= length(Ps) andalso length(lists:usort(Named)) =:= length(Named) of
        true -> {ok, Names};
        false -> none
    end.

bind_names(Names, Env) ->
    Bound = lists:foldl(fun(<<"_">>, B) -> B; (N, B) -> B#{N => js_var(N)} end, maps:get(bound, Env, #{}), Names),
    Env#{bound => Bound}.

emit_stmts([], _Env, _ReturnLast) ->
    <<>>;
emit_stmts(Exprs, Env, ReturnLast) ->
    {JsList, _} = emit_stmts_loop(Exprs, Env, ReturnLast, []),
    iolist_to_binary(lists:join(<<" ">>, lists:reverse(JsList))).

emit_stmts_loop([], Env, _ReturnLast, Acc) ->
    {Acc, Env};
emit_stmts_loop([Last], Env, true, Acc) ->
    {Code, Env1} = emit_stmt(Last, Env, true),
    {[Code | Acc], Env1};
emit_stmts_loop([E | Rest], Env, ReturnLast, Acc) ->
    {Code, Env1} = emit_stmt(E, Env, false),
    emit_stmts_loop(Rest, Env1, ReturnLast, [Code | Acc]).

emit_stmt({call, L, {atom, _, set}, [{var, _, _} = Var, ValAst]}, Env, ReturnVal) ->
    emit_stmt({call, L, {atom, L, lyn_set_state}, [Var, ValAst]}, Env, ReturnVal);
emit_stmt({call, _, {atom, _, lyn_set_state}, [{var, _, _} = Var, ValAst]}, Env, ReturnVal) ->
    Assign = <<(assigned(Var, Env))/binary, " = ", (emit_expr(ValAst, Env))/binary>>,
    Stmt = case ReturnVal of
        true -> <<"return (", Assign/binary, ");">>;
        false -> <<Assign/binary, ";">>
    end,
    {Stmt, Env};
emit_stmt({match, _, {var, _, '_'}, Rhs}, Env, ReturnVal) ->
    emit_stmt(Rhs, Env, ReturnVal);
emit_stmt({match, L, Pat, Rhs}, Env, ReturnVal) ->
    Js = emit_expr(Rhs, Env),
    case Pat of
        {var, _, V} ->
            VB = atom_to_binary(V, utf8),
            case is_new(VB, Env) of
                true ->
                    JsV = js_var(VB),
                    Tail = case ReturnVal of true -> <<" return ", JsV/binary, ";">>; false -> <<>> end,
                    Env1 = bind_names([VB], Env),
                    %% A fun that waits for the server: whoever calls it waits for it
                    Async = maps:get(async, Env, #{}),
                    Env2 = case {Rhs, Js} of
                        {{'fun', _, _}, <<"async ", _/binary>>} -> Env1#{async => Async#{VB => true}};
                        _ -> Env1#{async => maps:remove(VB, Async)}
                    end,
                    {<<"const ", JsV/binary, " = ", Js/binary, ";", Tail/binary>>, Env2};
                false ->
                    emit_match(L, Pat, Js, Env, ReturnVal)
            end;
        _ ->
            emit_match(L, Pat, Js, Env, ReturnVal)
    end;
emit_stmt(Expr, Env, true) ->
    Js = emit_expr(Expr, Env),
    {<<"return ", Js/binary, ";">>, Env};
emit_stmt(Expr, Env, false) ->
    Js = emit_expr(Expr, Env),
    {<<Js/binary, ";">>, Env}.

emit_match(_L, Pat, Js, Env, ReturnVal) ->
    Tmp = fresh(<<"__t">>),
    {Cond, Bindings, Env1} = emit_patterns([{Tmp, Pat}], Env),
    Check = case Cond of
        <<"true">> -> <<>>;
        _ -> <<" if (!(", Cond/binary, ")) __pe.php.erl_no_match(\"badmatch\", ", Tmp/binary, ");">>
    end,
    Tail = case ReturnVal of true -> <<" return ", Tmp/binary, ";">>; false -> <<>> end,
    {<<"const ", Tmp/binary, " = ", Js/binary, ";", Check/binary, " ", Bindings/binary, Tail/binary>>, Env1}.

%% Where `Var := ...` goes
assigned({var, L, V}, Env) ->
    VB = atom_to_binary(V, utf8),
    maps:get(mode, Env, handler) =/= render orelse
        fail(Env, L, [VB, <<" is changed while the page is drawn. Change state in an event handler">>]),
    case maps:is_key(VB, maps:get(states, Env, #{})) of
        true -> <<"s.", (state_slot(VB))/binary>>;
        false -> fail(Env, L, [<<"`:=` changes state, and ">>, VB, <<" isn't state (">>, VB, <<" = state(...))">>])
    end.

%% Not bound yet: a match binds it. Otherwise a match compares with it.
is_new(VB, Env) ->
    not lists:any(fun(K) -> maps:is_key(VB, maps:get(K, Env, #{})) end, [bound, states, derived, locals]).

%% Expression compiler (Erlang AST -> JS expression binary)
emit_expr({js, Js}, _Env) ->
    Js;
emit_expr({integer, _, N}, _Env) ->
    integer_to_binary(N);
emit_expr({char, _, C}, _Env) ->
    integer_to_binary(C);
emit_expr({float, _, F}, _Env) ->
    float_to_binary(F, [short]);
emit_expr({atom, _, true}, _Env) -> <<"true">>;
emit_expr({atom, _, false}, _Env) -> <<"false">>;
emit_expr({atom, _, undefined}, _Env) -> <<"null">>;
emit_expr({atom, _, nil}, _Env) -> <<"null">>;
emit_expr({atom, _, null}, _Env) -> <<"null">>;
emit_expr({atom, _, _} = AtomAst, Env) ->
    case lyn_flow:jsx_id(AtomAst) of
        {ok, Id} ->
            El = maps:get(Id, maps:get(jsx_nodes, Env, #{})),
            emit_jsx(El, Env);
        none ->
            {atom, _, A} = AtomAst,
            lyn_json:encode(atom_to_binary(A, utf8))
    end;
emit_expr({string, _, S}, _Env) ->
    lyn_json:encode(unicode:characters_to_binary(S));
emit_expr({bin, _, []}, _Env) ->
    <<"\"\"">>;
emit_expr({bin, _, [{bin_element, _, {string, _, S}, default, default}]}, _Env) ->
    lyn_json:encode(unicode:characters_to_binary(S));
emit_expr({bin, _, Elems}, Env) ->
    <<"(", (iolist_to_binary(lists:join(<<" + ">>, [<<"\"\"">> | [emit_segment(E, Env) || E <- Elems]])))/binary, ")">>;
emit_expr({var, _, '_'}, _Env) ->
    <<"null">>;
emit_expr({var, VL, V}, Env) ->
    VB = atom_to_binary(V, utf8),
    Bound = maps:get(bound, Env, #{}),
    States = maps:get(states, Env, #{}),
    Derived = maps:get(derived, Env, #{}),
    Hoisted = maps:get(hoisted, Env, #{}),
    case maps:find(VB, Bound) of
        {ok, JsV} ->
            JsV;
        error ->
            case maps:is_key(VB, States) of
                true ->
                    <<"s.", (state_slot(VB))/binary>>;
                false ->
                    case maps:find(VB, Derived) of
                        {ok, DExpr} ->
                            <<"(", (emit_expr(DExpr, Env))/binary, ")">>;
                        error ->
                            case maps:is_key(VB, Hoisted) of
                                true ->
                                    lyn_flow:mark_hoisted_used(VB),
                                    <<"((...__a) => __lh_", VB/binary, "(s, p, ...__a))">>;
                                false ->
                                    maps:is_key(VB, maps:get(setters, Env, #{})) andalso
                                        fail(Env, VL, [VB, <<" sets state: call it, as ">>, VB, <<"(Value)">>]),
                                    case maps:is_key(VB, ?JS_GLOBALS) of
                                        true -> VB;
                                        false -> <<"p.", (js_prop(VB))/binary>>
                                    end
                            end
                    end
            end
    end;
emit_expr({nil, _}, _Env) ->
    <<"[]">>;
emit_expr({cons, _, _, _} = ListAst, Env) ->
    case proper_list(ListAst, []) of
        {proper, Elems} ->
            Js = [emit_expr(E, Env) || E <- Elems],
            <<"[", (iolist_to_binary(lists:join(<<", ">>, Js)))/binary, "]">>;
        {improper, HeadElems, Tail} ->
            lists:foldr(
                fun(H, TJs) ->
                    <<"__pe.php.erl_cons(", (emit_expr(H, Env))/binary, ", ", TJs/binary, ")">>
                end,
                emit_expr(Tail, Env),
                HeadElems
            )
    end;
emit_expr({tuple, _, Elems}, Env) ->
    Js = [emit_expr(E, Env) || E <- Elems],
    <<"[", (iolist_to_binary(lists:join(<<", ">>, Js)))/binary, "]">>;
emit_expr({map, _, Assocs}, Env) ->
    emit_map_literal(Assocs, Env);
emit_expr({map, _, Base, Assocs}, Env) ->
    BaseJs = emit_expr(Base, Env),
    PatchJs = emit_map_literal(Assocs, Env),
    Exact = case [map_key(K, Env) || {map_field_exact, _, K, _} <- Assocs] of
        [] -> <<>>;
        Keys -> [<<", [">>, lists:join(<<", ">>, [K || {_, K, _} <- Keys]), <<"]">>]
    end,
    iolist_to_binary([<<"__pe.php.erl_map_update(">>, BaseJs, <<", ">>, PatchJs, Exact, <<")">>]);
emit_expr({op, _, Op, E}, Env) ->
    EJs = emit_expr(E, Env),
    case Op of
        'not' -> <<"(!__pe.php.erl_truthy(", EJs/binary, "))">>;
        '-' -> <<"(-(", EJs/binary, "))">>;
        '+' -> <<"(+(", EJs/binary, "))">>;
        'bnot' -> <<"(~(", EJs/binary, "))">>;
        _ -> EJs
    end;
emit_expr({op, OpL, Op, L, R}, Env) ->
    LJs = emit_expr(L, Env),
    RJs = emit_expr(R, Env),
    case Op of
        '+' -> <<"(", LJs/binary, " + ", RJs/binary, ")">>;
        '-' -> <<"(", LJs/binary, " - ", RJs/binary, ")">>;
        '*' -> <<"(", LJs/binary, " * ", RJs/binary, ")">>;
        '/' -> <<"__pe.php.erl_divide(", LJs/binary, ", ", RJs/binary, ")">>;
        'div' -> <<"__pe.php.div(", LJs/binary, ", ", RJs/binary, ")">>;
        'rem' -> <<"__pe.php.rem(", LJs/binary, ", ", RJs/binary, ")">>;
        '++' -> <<"__pe.php.erl_list_concat(", LJs/binary, ", ", RJs/binary, ")">>;
        '--' -> <<"__pe.php.erl_list_sub(", LJs/binary, ", ", RJs/binary, ")">>;
        '=:=' -> <<"__pe.php.erl_eq(", LJs/binary, ", ", RJs/binary, ")">>;
        '=/=' -> <<"__pe.php.erl_neq(", LJs/binary, ", ", RJs/binary, ")">>;
        '==' -> <<"__pe.php.erl_eq(", LJs/binary, ", ", RJs/binary, ")">>;
        '/=' -> <<"__pe.php.erl_neq(", LJs/binary, ", ", RJs/binary, ")">>;
        '<' -> <<"__pe.php.erl_lt(", LJs/binary, ", ", RJs/binary, ")">>;
        '=<' -> <<"__pe.php.erl_le(", LJs/binary, ", ", RJs/binary, ")">>;
        '>' -> <<"__pe.php.erl_gt(", LJs/binary, ", ", RJs/binary, ")">>;
        '>=' -> <<"__pe.php.erl_ge(", LJs/binary, ", ", RJs/binary, ")">>;
        'andalso' -> <<"(__pe.php.erl_truthy(", LJs/binary, ") && ", RJs/binary, ")">>;
        'orelse' -> <<"(__pe.php.erl_truthy(", LJs/binary, ") || ", RJs/binary, ")">>;
        'and' -> <<"(__pe.php.erl_truthy(", LJs/binary, ") && __pe.php.erl_truthy(", RJs/binary, "))">>;
        'or' -> <<"(__pe.php.erl_truthy(", LJs/binary, ") || __pe.php.erl_truthy(", RJs/binary, "))">>;
        'band' -> <<"(", LJs/binary, " & ", RJs/binary, ")">>;
        'bor' -> <<"(", LJs/binary, " | ", RJs/binary, ")">>;
        'bxor' -> <<"(", LJs/binary, " ^ ", RJs/binary, ")">>;
        'bsl' -> <<"(", LJs/binary, " << ", RJs/binary, ")">>;
        'bsr' -> <<"(", LJs/binary, " >> ", RJs/binary, ")">>;
        'xor' -> <<"(__pe.php.erl_truthy(", LJs/binary, ") !== __pe.php.erl_truthy(", RJs/binary, "))">>;
        _ -> fail(Env, OpL, [<<"The operator ">>, atom_to_binary(Op, utf8), <<" can't run in the browser">>])
    end;
emit_expr({'if', _, Clauses}, Env) ->
    iife([], fun() -> emit_clauses([], Clauses, Env, fun(_) -> [] end, <<"if_clause">>) end, Env, []);
emit_expr({'case', _, Scrut, Clauses}, Env) ->
    V = fresh(<<"__sv">>),
    iife([V], fun() -> emit_clauses([V], Clauses, Env, fun(Ps) -> [N || N <- lyn_flow:collect_vars(Ps), is_new(N, Env)] end, <<"case_clause">>) end,
        Env, [emit_expr(Scrut, Env)]);
emit_expr({block, _, Exprs}, Env) ->
    iife([], fun() -> emit_stmts(Exprs, Env, true) end, Env, []);
emit_expr({'try', L, _, [_ | _], _, _}, Env) ->
    fail(Env, L, <<"`try ... of` can't run in the browser. Put a `case` inside the `try`">>);
emit_expr({'try', _, Body, [], CatchClauses, After}, Env) ->
    iife([], fun() ->
        BodyJs = emit_stmts(Body, Env, true),
        Catches = case CatchClauses of
            [] -> <<>>;
            _ -> <<" catch (__err) { ", (emit_catches(CatchClauses, Env))/binary, " }">>
        end,
        AfterJs = case After of
            [] -> <<>>;
            _ -> <<" finally { ", (emit_stmts(After, Env, false))/binary, " }">>
        end,
        <<"try { ", BodyJs/binary, " }", Catches/binary, AfterJs/binary>>
    end, Env, []);
emit_expr({'fun', L, {clauses, Clauses}}, Env) ->
    {{Params, BodyJs}, Async} = track_async(fun() ->
        case Clauses of
            [{clause, _, Ps, [], [Single]}] ->
                case plain_params(Ps) of
                    {ok, Names} when element(1, Single) =/= match ->
                        {[case N of <<"_">> -> fresh(<<"__u">>); _ -> js_var(N) end || N <- Names],
                            <<"(", (emit_expr(Single, bind_names(Names, Env)))/binary, ")">>};
                    _ -> braces(emit_fun_parts(Clauses, Env))
                end;
            _ -> braces(emit_fun_parts(Clauses, Env))
        end
    end),
    Async andalso maps:get(sync_funs, Env, false) andalso
        fail(Env, L, <<"This fun waits for the server, and the function it is given to can't wait. Use a list comprehension, "
            "or one server function for the whole list">>),
    Prefix = case Async of true -> <<"async ">>; false -> <<>> end,
    <<Prefix/binary, "(", (iolist_to_binary(lists:join(<<", ">>, Params)))/binary, ") => ", BodyJs/binary>>;
emit_expr({'fun', L, {function, Fn, Arity}}, Env) when is_atom(Fn), is_integer(Arity) ->
    Names = [{var, L, binary_to_atom(<<"A", (integer_to_binary(I))/binary>>, utf8)} || I <- lists:seq(1, Arity)],
    emit_expr({'fun', L, {clauses, [{clause, L, Names, [], [{call, L, {atom, L, Fn}, Names}]}]}}, Env);
emit_expr({'fun', L, {function, {atom, _, _} = M, {atom, _, _} = F, {integer, _, Arity}}}, Env) ->
    Names = [{var, L, binary_to_atom(<<"A", (integer_to_binary(I))/binary>>, utf8)} || I <- lists:seq(1, Arity)],
    emit_expr({'fun', L, {clauses, [{clause, L, Names, [], [{call, L, {remote, L, M, F}, Names}]}]}}, Env);
emit_expr({lc, L, Expr, Quals}, Env) ->
    emit_lc(L, Expr, Quals, Env);
%% State assignment inside expression
emit_expr({call, _, {atom, _, Set}, [{var, _, _} = Var, ValAst]}, Env) when Set =:= lyn_set_state; Set =:= set ->
    <<"(", (assigned(Var, Env))/binary, " = ", (emit_expr(ValAst, Env))/binary, ")">>;
%% Dotted property access & method call (`lyn:prop(Obj, field)`, `lyn:mcall(Obj, method, Args)`)
emit_expr({call, _, {remote, _, {atom, _, lyn}, {atom, _, prop}}, [ObjAst, {atom, _, Field}]}, Env) ->
    ObjJs = emit_object(ObjAst, Env),
    FB = atom_to_binary(Field, utf8),
    <<"(", ObjJs/binary, "?.", FB/binary, " ?? null)">>;
emit_expr({call, _, {remote, _, {atom, _, lyn}, {atom, _, mcall}}, [ObjAst, {atom, _, Method}, ArgsListAst]}, Env) ->
    ObjJs = emit_object(ObjAst, Env),
    MB = atom_to_binary(Method, utf8),
    ArgsJs = case proper_list(ArgsListAst, []) of
        {proper, Es} -> iolist_to_binary(lists:join(<<", ">>, [emit_expr(E, Env) || E <- Es]));
        _ -> <<>>
    end,
    <<"(", ObjJs/binary, "?.", MB/binary, "(", ArgsJs/binary, "))">>;
%% Calling a local setter var `SetQty(Val)`, hoisted helper `ExecuteMove(...)`, or `call()` run trigger
emit_expr({call, CallL, {var, _, V}, Args}, Env) ->
    VB = atom_to_binary(V, utf8),
    Setters = maps:get(setters, Env, #{}),
    Hoisted = maps:get(hoisted, Env, #{}),
    Calls = maps:get(calls, Env, []),
    ArgsJs = iolist_to_binary(lists:join(<<", ">>, [emit_expr(A, Env) || A <- Args])),
    case maps:find(VB, Setters) of
        {ok, StateVar} when length(Args) =:= 1 ->
            <<"(", (assigned({var, CallL, binary_to_atom(StateVar, utf8)}, Env))/binary, " = ", ArgsJs/binary, ")">>;
        {ok, _} ->
            fail(Env, CallL, [VB, <<" takes one value">>]);
        error ->
            case maps:is_key(VB, Hoisted) of
                true ->
                    lyn_flow:mark_hoisted_used(VB),
                    FullArgs = case ArgsJs of <<>> -> <<"s, p">>; _ -> <<"s, p, ", ArgsJs/binary>> end,
                    case maps:is_key(VB, maps:get(async, Env, #{})) of
                        true ->
                            put(?ASYNC_KEY, true),
                            <<"(await __lh_", VB/binary, "(", FullArgs/binary, "))">>;
                        false ->
                            <<"__lh_", VB/binary, "(", FullArgs/binary, ")">>
                    end;
                false ->
                    case find_call_run(VB, Calls) of
                        {ok, Idx} ->
                            Rest = case ArgsJs of <<>> -> <<>>; _ -> <<", ", ArgsJs/binary>> end,
                            <<"s.__call(", (integer_to_binary(Idx))/binary, Rest/binary, ")">>;
                        none ->
                            Call = <<(emit_expr({var, CallL, V}, Env))/binary, "(", ArgsJs/binary, ")">>,
                            case maps:is_key(VB, maps:get(async, Env, #{})) of
                                true -> put(?ASYNC_KEY, true), <<"(await ", Call/binary, ")">>;
                                false -> Call
                            end
                    end
            end
    end;
%% Special navigation / page / permission calls
emit_expr({call, _, {atom, _, navigate}, [UrlAst]}, Env) ->
    mark_nav(),
    <<"(window.__lyn && window.__lyn.navigate ? window.__lyn.navigate(", (emit_expr(UrlAst, Env))/binary, ") : (window.location.href = ", (emit_expr(UrlAst, Env))/binary, "))">>;
emit_expr({call, _, {remote, _, {atom, _, lyn}, {atom, _, navigate}}, [UrlAst]}, Env) ->
    emit_expr({call, 0, {atom, 0, navigate}, [UrlAst]}, Env);
emit_expr({call, _, {remote, _, {atom, _, lyn_page}, {atom, _, redirect}}, [UrlAst | _]}, Env) ->
    emit_expr({call, 0, {atom, 0, navigate}, [UrlAst]}, Env);
emit_expr({call, L, {remote, _, {atom, _, Mod}, {atom, _, Fn}}, Args}, Env) ->
    emit_remote_call(atom_to_binary(Mod, utf8), atom_to_binary(Fn, utf8), Args, L, Env);
emit_expr({call, L, {atom, _, Fn}, Args}, Env) ->
    emit_local_call(atom_to_binary(Fn, utf8), Args, L, Env);
emit_expr({call, _, {'fun', _, {clauses, _}} = F, Args}, Env) ->
    <<"(", (emit_expr(F, Env#{sync_funs => true}))/binary, ")(", (emit_args(Args, Env))/binary, ")">>;
emit_expr({match, L, _, _} = Match, Env) ->
    %% A match whose value is used; what it binds is only known inside
    emit_expr({block, L, [Match]}, Env);
emit_expr({record, L, _, _}, Env) -> no_records(L, Env);
emit_expr({record, L, _, _, _}, Env) -> no_records(L, Env);
emit_expr({record_field, L, _, _, _}, Env) -> no_records(L, Env);
emit_expr({record_index, L, _, _}, Env) -> no_records(L, Env);
emit_expr(Other, Env) when is_tuple(Other) ->
    fail(Env, element(2, Other), [<<"This Erlang can't run in the browser (">>, construct(element(1, Other)), <<"). Do it in a server function">>]).

no_records(L, Env) ->
    fail(Env, L, <<"Records stay on the server. Give the browser a map">>).

construct('receive') -> <<"`receive`">>;
construct('catch') -> <<"`catch`; `try ... catch` can">>;
construct('maybe') -> <<"`maybe`">>;
construct(mc) -> <<"a map comprehension">>;
construct(bc) -> <<"a binary comprehension">>;
construct(named_fun) -> <<"a named fun">>;
construct(Kind) -> atom_to_binary(Kind, utf8).

emit_args(Args, Env) ->
    iolist_to_binary(lists:join(<<", ">>, [emit_expr(A, Env) || A <- Args])).

%% `<<...>>`: text and binaries put together
emit_segment({bin_element, _, {string, _, S}, _, _}, _Env) ->
    lyn_json:encode(unicode:characters_to_binary(S));
emit_segment({bin_element, _, {integer, _, N}, default, Type}, _Env) when Type =:= default; Type =:= [utf8]; Type =:= [integer] ->
    lyn_json:encode(<<N/utf8>>);
emit_segment({bin_element, L, Expr, default, Type}, Env) ->
    Js = emit_expr(Expr, Env),
    Is = fun(T) -> is_list(Type) andalso lists:member(T, Type) end,
    case {Is(binary) orelse Is(bytes) orelse Is(bitstring) orelse Is(bits), Is(utf8)} of
        {true, _} -> <<"__pe.php.strval(", Js/binary, ")">>;
        {_, true} -> <<"String.fromCodePoint(", Js/binary, ")">>;
        _ ->
            case Expr of
                {bin, _, _} -> Js;
                _ -> fail(Env, L, <<"Say what this part of the binary is, such as <<Name/binary>>">>)
            end
    end;
emit_segment({bin_element, L, _, _, _}, Env) ->
    fail(Env, L, <<"Sizes in binaries can't run in the browser">>).

%% `try`: what its `catch` patterns bind is the error's message
emit_catches(Clauses, Env) ->
    emit_clauses([<<"[__pe.php.erl_class(__err), __pe.php.erl_reason(__err), []]">>], Clauses, Env,
        fun(Ps) -> [N || N <- lyn_flow:collect_vars(Ps), is_new(N, Env)] end, rethrow).

%% An expression made of statements
iife(Params, Body, _Env, Args) ->
    {BodyJs, Async} = track_async(Body),
    ParamsJs = iolist_to_binary(lists:join(<<", ">>, Params)),
    ArgsJs = iolist_to_binary(lists:join(<<", ">>, Args)),
    case Async of
        true ->
            put(?ASYNC_KEY, true),
            <<"(await (async (", ParamsJs/binary, ") => { ", BodyJs/binary, " })(", ArgsJs/binary, "))">>;
        false ->
            <<"((", ParamsJs/binary, ") => { ", BodyJs/binary, " })(", ArgsJs/binary, ")">>
    end.

braces({Params, Body}) -> {Params, <<"{ ", Body/binary, " }">>}.

%% The code of Erlang's modules the runtime has for the browser
emit_remote_call(Mod, Fn, Args, L, Env) when Mod =:= <<"lists">>; Mod =:= <<"maps">>; Mod =:= <<"string">>; Mod =:= <<"binary">>; Mod =:= <<"math">> ->
    Known = case Mod of
        <<"lists">> -> ?STD_LISTS; <<"maps">> -> ?STD_MAPS; <<"string">> -> ?STD_STRING;
        <<"binary">> -> ?STD_BINARY; <<"math">> -> ?STD_MATH
    end,
    case maps:find(Fn, Known) of
        {ok, Helper} ->
            <<"__pe.php.", Helper/binary, "(", (emit_args(Args, Env#{sync_funs => true}))/binary, ")">>;
        error ->
            fail(Env, L, [Mod, <<":">>, Fn, <<" can't run in the browser. From ">>, Mod, <<" it has ">>,
                lists:join(<<", ">>, lists:sort(maps:keys(Known))), <<". Do the rest in a server function">>])
    end;
emit_remote_call(<<"erlang">>, Fn, Args, L, Env) ->
    emit_builtin(Fn, Args, L, Env);
emit_remote_call(<<"unicode">>, <<"characters_to_binary">>, [Arg], L, Env) ->
    emit_builtin(<<"iolist_to_binary">>, [Arg], L, Env);
emit_remote_call(<<"lyn">>, <<"to_bin">>, Args, L, Env) ->
    emit_builtin(<<"to_string">>, Args, L, Env);
emit_remote_call(<<"lyn">>, <<"raw">>, Args, _L, Env) ->
    <<"__pe.php.lyn_raw(", (emit_args(Args, Env))/binary, ")">>;
emit_remote_call(Mod, Fn, Args, L, Env) when Mod =:= <<"lyn">>; Mod =:= <<"lyn_ui">> ->
    emit_builtin(Fn, Args, L, Env);
emit_remote_call(<<"lyn_html">>, <<"classes">>, Args, L, Env) ->
    emit_builtin(<<"classes">>, Args, L, Env);
emit_remote_call(<<"lyn_html">>, <<"escape">>, Args, L, Env) ->
    emit_builtin(<<"escape_html">>, Args, L, Env);
emit_remote_call(<<"lyn_json">>, <<"encode">>, Args, L, Env) ->
    emit_builtin(<<"json_encode">>, Args, L, Env);
emit_remote_call(<<"lyn_json">>, <<"decode">>, Args, L, Env) ->
    emit_builtin(<<"json_decode">>, Args, L, Env);
emit_remote_call(<<"lyn_permissions">>, <<"allowed">>, [Perm], L, Env) ->
    emit_builtin(<<"is_allowed">>, [Perm], L, Env);
emit_remote_call(<<"lyn_page">>, <<"path">>, [], _L, _Env) ->
    <<"window.location.pathname">>;
emit_remote_call(<<"lyn_page">>, <<"title">>, [T], _L, Env) ->
    <<"(document.title = __pe.php.strval(", (emit_expr(T, Env))/binary, "))">>;
emit_remote_call(Mod, Fn, Args, L, Env) ->
    case maps:is_key(Mod, ?JS_GLOBALS) of
        true ->
            <<Mod/binary, ".", Fn/binary, "(", (emit_args(Args, Env))/binary, ")">>;
        false ->
            Own = Mod =:= maps:get(module_bin, Env, <<>>),
            case Own orelse not lyn_check:is_erlang_module(binary_to_atom(Mod, utf8)) of
                true when Own -> emit_local_call(Fn, Args, L, Env);
                true -> emit_rpc_call(<<Mod/binary, ":", Fn/binary>>, Args, L, Env);
                false ->
                    fail(Env, L, [Mod, <<":">>, Fn, <<" can't run in the browser. Call it in a function marked -rpc.">>])
            end
    end.

emit_local_call(Fn, Args, L, Env) ->
    case maps:find(Fn, maps:get(server_fns, Env, #{})) of
        {ok, Fqn} ->
            lists:member(Fn, maps:get(rpc_fns, Env, [])) orelse
                fail(Env, L, [Fn, <<" runs on the server. Mark it -rpc. if any visitor may call it, or make it a fun inside the component">>]),
            emit_rpc_call(Fqn, Args, L, Env);
        error ->
            emit_builtin(Fn, Args, L, Env)
    end.

emit_builtin(Fn, Args, L, Env) ->
    case {maps:find(Fn, ?KERNEL_FNS), maps:is_key(Fn, ?JS_GLOBALS)} of
        {{ok, Helper}, _} ->
            <<"__pe.php.", Helper/binary, "(", (emit_args(Args, Env))/binary, ")">>;
        {error, true} ->
            <<Fn/binary, "(", (emit_args(Args, Env))/binary, ")">>;
        {error, false} ->
            fail(Env, L, [<<"There is no ">>, Fn, <<"/">>, integer_to_binary(length(Args)), <<" for browser code">>])
    end.

%% What stands before a dot: `window.prompt(...)` means the browser's own object, not the text "window"
emit_object({atom, L, A} = Ast, Env) ->
    Name = atom_to_binary(A, utf8),
    case {maps:is_key(Name, ?JS_GLOBALS), lyn_flow:jsx_id(Ast)} of
        {true, _} -> Name;
        {false, {ok, _}} -> emit_expr(Ast, Env);
        {false, none} -> fail(Env, L, [<<"The browser has no object ">>, Name, <<" here. Reach others through window: window.">>, Name])
    end;
emit_object(Ast, Env) ->
    emit_expr(Ast, Env).

emit_rpc_call(Fqn, Args, L, Env) ->
    ArgsJs = emit_args(Args, Env),
    record_rpc(Fqn, length(Args), L),
    <<"(await __lyn.callServer(", (lyn_json:encode(Fqn))/binary, ", [", ArgsJs/binary, "]))">>.

%% Emit JSX node into `__pe.h(tag, attrs, children, key)` / `__pe.frag(...)` / `__pe.c(...)`
emit_jsx(#{is_fragment := true, children := Children}, Env) ->
    ChJs = emit_jsx_children(Children, Env),
    <<"__pe.frag([", ChJs/binary, "])">>;
emit_jsx(#{is_component := true, tag := Tag, attrs := Attrs, children := Children}, Env) ->
    CompMap = maps:get(comp_map, Env, #{}),
    Fqn = maps:get(Tag, CompMap, Tag),
    {KeyJs, PropPairs} = lists:foldl(
        fun(#{name := <<"key">>, kind := expr, value := #{ast := E}}, {_, Ps}) ->
                {emit_expr(E, Env), Ps};
           (#{name := <<"key">>, kind := string, value := S}, {_, Ps}) ->
                {lyn_json:encode(S), Ps};
           (#{name := N, kind := bool}, {K, Ps}) ->
                {K, Ps ++ [<<(lyn_json:encode(N))/binary, ": true">>]};
           (#{name := N, kind := string, value := S}, {K, Ps}) ->
                {K, Ps ++ [<<(lyn_json:encode(N))/binary, ": ", (lyn_json:encode(S))/binary>>]};
           (#{name := N, kind := expr, value := #{ast := E}}, {K, Ps}) ->
                ValJs = case lyn_jsx_parser:is_event_attr(N) of
                    true -> emit_handler(E, Env, #{});
                    false -> emit_expr(E, Env)
                end,
                {K, Ps ++ [<<(lyn_json:encode(N))/binary, ": ", ValJs/binary>>]}
        end,
        {<<"undefined">>, []},
        Attrs
    ),
    ChJs = case Children of
        [] -> <<"undefined">>;
        _ -> <<"[", (emit_jsx_children(Children, Env))/binary, "]">>
    end,
    PropsObj = <<"{", (iolist_to_binary(lists:join(<<", ">>, PropPairs)))/binary, "}">>,
    put(?USES_KEY, [Fqn | case get(?USES_KEY) of undefined -> []; U -> U end]),
    <<"__pe.c(window.__lynC[", (lyn_json:encode(Fqn))/binary, "], ", PropsObj/binary, ", ", ChJs/binary, ", ", KeyJs/binary, ")">>;
emit_jsx(#{tag := Tag, attrs := Attrs, children := Children}, Env) ->
    {PermExpr, KeyJs, AttrPairs} = lists:foldl(
        fun(#{name := <<"permission">>, kind := string, value := S}, {_, K, As}) ->
                {lyn_json:encode(S), K, As};
           (#{name := <<"permission">>, kind := expr, value := #{ast := E}}, {_, K, As}) ->
                {emit_expr(E, Env), K, As};
           (#{name := <<"key">>, kind := string, value := S}, {Pm, _, As}) ->
                {Pm, undefined, As ++ [<<"\"key\": ", (lyn_json:encode(S))/binary>>]};
           (#{name := <<"key">>, kind := expr, value := #{ast := E}}, {Pm, _, As}) ->
                {Pm, undefined, As ++ [<<"\"key\": ", (emit_expr(E, Env))/binary>>]};
           (#{name := N, kind := bool}, {Pm, K, As}) ->
                {Pm, K, As ++ [<<(lyn_json:encode(N))/binary, ": true">>]};
           (#{name := N, kind := string, value := S}, {Pm, K, As}) ->
                {Pm, K, As ++ [<<(lyn_json:encode(N))/binary, ": ", (lyn_json:encode(S))/binary>>]};
           (#{name := N, kind := expr, value := #{ast := E}}, {Pm, K, As}) ->
                case lyn_jsx_parser:is_event_attr(N) of
                    true ->
                        EvName = lyn_jsx_parser:event_name(N),
                        HJs = emit_handler(E, Env, #{returns => (EvName =:= <<"mount">>)}),
                        {Pm, K, As ++ [<<(lyn_json:encode(<<"on", (capitalize(EvName))/binary>>))/binary, ": ", HJs/binary>>]};
                    false ->
                        {Pm, K, As ++ [<<(lyn_json:encode(N))/binary, ": ", (emit_expr(E, Env))/binary>>]}
                end
        end,
        {none, <<"undefined">>, []},
        Attrs
    ),
    AttrsJs = case AttrPairs of
        [] -> <<"null">>;
        _ -> <<"{", (iolist_to_binary(lists:join(<<", ">>, AttrPairs)))/binary, "}">>
    end,
    ChJs = case Children of
        [] -> <<"null">>;
        _ -> <<"[", (emit_jsx_children(Children, Env))/binary, "]">>
    end,
    _ = KeyJs,
    HCall = <<"__pe.h(", (lyn_json:encode(Tag))/binary, ", ", AttrsJs/binary, ", ", ChJs/binary, ")">>,
    case PermExpr of
        none -> HCall;
        PJs -> <<"(__pe.php.is_allowed(", PJs/binary, ") ? ", HCall/binary, " : null)">>
    end.

emit_jsx_children(Children, Env) ->
    Parts = lists:map(
        fun(#{type := text, value := V}) -> lyn_json:encode(V);
           (#{type := element} = El) -> emit_jsx(El, Env);
           (#{type := expr, ast := Ast}) -> emit_expr(Ast, Env)
        end,
        Children
    ),
    iolist_to_binary(lists:join(<<", ">>, Parts)).

%% `[Expr || Pat <- List, Filter, ...]`. One generator with a plain variable is a map(), which the runtime renders
%% row by row; anything else is a loop that skips what a pattern doesn't match, as Erlang does.
emit_lc(_L, BodyAst, [{generate, _, {var, _, V}, ListAst} | Filters] = Quals, Env) ->
    Name = atom_to_binary(V, utf8),
    Simple = [] =:= [x || F <- Filters, element(1, F) =:= generate],
    ListJs = emit_expr(ListAst, Env),
    Env1 = bind_names([Name], Env),
    ItemJs = case Name of <<"_">> -> fresh(<<"__u">>); _ -> js_var(Name) end,
    Seq = get(?SEQ_KEY),
    Calls = get(?RPC_CALLS_KEY),
    case Simple andalso track_async(fun() -> {[emit_expr(F, Env1) || F <- Filters], emit_expr(BodyAst, Env1)} end) of
        {{[], BodyJs}, false} ->
            <<"((", ListJs/binary, ") || []).map((", ItemJs/binary, ") => (", BodyJs/binary, "))">>;
        {{Conds, BodyJs}, false} ->
            Cond = iolist_to_binary(lists:join(<<" && ">>, [<<C/binary, " === true">> || C <- Conds])),
            <<"((", ListJs/binary, ") || []).reduce((__acc, ", ItemJs/binary, ") => { if (", Cond/binary, ") __acc.push(", BodyJs/binary,
                "); return __acc; }, [])">>;
        _ ->
            put(?SEQ_KEY, Seq),
            put(?RPC_CALLS_KEY, Calls),
            emit_loop(BodyAst, Quals, Env)
    end;
emit_lc(_L, BodyAst, Quals, Env) ->
    emit_loop(BodyAst, Quals, Env).

emit_loop(BodyAst, Quals, Env) ->
    Out = fresh(<<"__out">>),
    iife([], fun() ->
        Loop = emit_quals(Quals, BodyAst, Out, Env),
        <<"const ", Out/binary, " = []; ", Loop/binary, " return ", Out/binary, ";">>
    end, Env, []).

emit_quals([], BodyAst, Out, Env) ->
    <<Out/binary, ".push(", (emit_expr(BodyAst, Env))/binary, ");">>;
emit_quals([{generate, _, Pat, ListAst} | Rest], BodyAst, Out, Env) ->
    Item = fresh(<<"__i">>),
    ListJs = emit_expr(ListAst, Env),
    %% A generator's variables are new ones
    Clean = shadow(lyn_flow:collect_vars(Pat), Env),
    {Cond, Bindings, Env1} = emit_patterns([{Item, Pat}], Clean),
    Skip = case Cond of <<"true">> -> <<>>; _ -> <<"if (!(", Cond/binary, ")) continue; ">> end,
    <<"for (const ", Item/binary, " of ((", ListJs/binary, ") || [])) { ", Skip/binary, Bindings/binary, " ",
        (emit_quals(Rest, BodyAst, Out, Env1))/binary, " }">>;
emit_quals([Gen | _], _BodyAst, _Out, Env) when element(1, Gen) =:= b_generate; element(1, Gen) =:= m_generate; element(1, Gen) =:= zip;
        element(1, Gen) =:= generate_strict; element(1, Gen) =:= b_generate_strict; element(1, Gen) =:= m_generate_strict ->
    fail(Env, element(2, Gen), <<"In the browser a comprehension goes through lists only, with <-">>);
emit_quals([Filter | Rest], BodyAst, Out, Env) ->
    <<"if (", (emit_expr(Filter, Env))/binary, " === true) { ", (emit_quals(Rest, BodyAst, Out, Env))/binary, " }">>.

%% The names are new variables here, whatever has them outside
shadow(Names, Env) ->
    lists:foldl(fun(K, E) -> E#{K => maps:without(Names, maps:get(K, E, #{}))} end, Env, [bound, states, derived, locals, hoisted, setters]).

%% Clauses of a `case`, `if`, `fun` or `catch`, as statements that return: each tries its patterns, then its guards,
%% and the next one goes on where they don't hold. Without a match it is an error, as in Erlang.
emit_clauses(Vars, Clauses, Env, NewVars, Kind) ->
    iolist_to_binary(emit_clause_list(Vars, Clauses, Env, NewVars, Kind)).

emit_clause_list(Vars, [], _Env, _NewVars, Kind) ->
    case Kind of
        rethrow -> <<"throw __err;">>;
        _ -> [<<"return __pe.php.erl_no_match(\"">>, Kind, <<"\"">>, [[<<", ">>, V] || V <- lists:sublist(Vars, 1)], <<");">>]
    end;
emit_clause_list(Vars, [{clause, _, Pats, Guards, Body} | Rest], Env, NewVars, Kind) ->
    Env0 = shadow(NewVars(Pats), Env),
    {Cond, Bindings, Env1} = emit_patterns(lists:zip(Vars, Pats), Env0),
    GuardJs = emit_guards(Guards, Env1),
    BodyJs = emit_stmts(Body, Env1, true),
    Guarded = case GuardJs of
        <<"true">> -> BodyJs;
        _ -> <<"if (", GuardJs/binary, ") { ", BodyJs/binary, " }">>
    end,
    case {Cond, GuardJs} of
        {<<"true">>, <<"true">>} ->
            <<"{ ", Bindings/binary, " ", Guarded/binary, " }">>;
        {<<"true">>, _} ->
            [<<"{ ", Bindings/binary, " ", Guarded/binary, " } ">>, emit_clause_list(Vars, Rest, Env, NewVars, Kind)];
        _ ->
            [<<"if (", Cond/binary, ") { ", Bindings/binary, " ", Guarded/binary, " } ">>, emit_clause_list(Vars, Rest, Env, NewVars, Kind)]
    end.

%% When the values match the patterns, and the names that binds. A name that comes twice ({X, X}) is the same value.
emit_patterns(VarPats, #{bound := Before} = Env) ->
    {Conds, Env1} = lists:foldl(
        fun({V, P}, {Cs, E}) ->
            {C, E1} = emit_pattern_match(P, V, E),
            {[C | Cs], E1}
        end,
        {[], Env},
        VarPats
    ),
    New = [{N, Place} || {N, Place} <- lists:sort(maps:to_list(maps:get(bound, Env1))), not maps:is_key(N, Before)],
    Bindings = iolist_to_binary(lists:join(<<" ">>, [<<"const ", (js_var(N))/binary, " = ", Place/binary, ";">> || {N, Place} <- New])),
    {combine_conds(lists:reverse(Conds)), Bindings, bind_names([N || {N, _} <- New], Env)}.

emit_pattern_match({var, _, '_'}, _Var, Env) ->
    {<<"true">>, Env};
emit_pattern_match({var, _, V} = VarAst, Var, Env) ->
    VB = atom_to_binary(V, utf8),
    case is_new(VB, Env) of
        false ->
            {<<"__pe.php.erl_eq(", Var/binary, ", ", (emit_expr(VarAst, Env))/binary, ")">>, Env};
        true ->
            {<<"true">>, Env#{bound => (maps:get(bound, Env, #{}))#{VB => Var}}}
    end;
emit_pattern_match({match, _, A, B}, Var, Env) ->
    {C1, Env1} = emit_pattern_match(A, Var, Env),
    {C2, Env2} = emit_pattern_match(B, Var, Env1),
    {combine_conds([C1, C2]), Env2};
emit_pattern_match({char, L, C}, Var, Env) ->
    emit_pattern_match({integer, L, C}, Var, Env);
emit_pattern_match({op, _, '-', {Kind, _, N}}, Var, Env) when Kind =:= integer; Kind =:= float ->
    emit_pattern_match({Kind, 0, -N}, Var, Env);
emit_pattern_match({atom, _, true}, Var, Env) -> {<<"(", Var/binary, " === true)">>, Env};
emit_pattern_match({atom, _, false}, Var, Env) -> {<<"(", Var/binary, " === false)">>, Env};
emit_pattern_match({atom, _, A}, Var, Env) when A =:= undefined; A =:= nil; A =:= null -> {<<"(", Var/binary, " == null)">>, Env};
emit_pattern_match({atom, _, A}, Var, Env) ->
    {<<"(", Var/binary, " === ", (lyn_json:encode(atom_to_binary(A, utf8)))/binary, ")">>, Env};
emit_pattern_match({integer, _, N}, Var, Env) ->
    {<<"(", Var/binary, " === ", (integer_to_binary(N))/binary, ")">>, Env};
emit_pattern_match({float, _, F}, Var, Env) ->
    {<<"(", Var/binary, " === ", (float_to_binary(F, [short]))/binary, ")">>, Env};
emit_pattern_match({bin, _, [{bin_element, _, {string, _, S}, default, T}]}, Var, Env) when T =:= default; T =:= [utf8] ->
    {<<"(", Var/binary, " === ", (lyn_json:encode(unicode:characters_to_binary(S)))/binary, ")">>, Env};
emit_pattern_match({bin, _, []}, Var, Env) ->
    {<<"(", Var/binary, " === \"\")">>, Env};
emit_pattern_match({string, _, S}, Var, Env) ->
    {<<"(", Var/binary, " === ", (lyn_json:encode(unicode:characters_to_binary(S)))/binary, ")">>, Env};
emit_pattern_match({nil, _}, Var, Env) ->
    {<<"(Array.isArray(", Var/binary, ") && ", Var/binary, ".length === 0)">>, Env};
emit_pattern_match({cons, _, HPat, TPat}, Var, Env) ->
    {HC, Env1} = emit_pattern_match(HPat, <<Var/binary, "[0]">>, Env),
    {TC, Env2} = emit_pattern_match(TPat, <<Var/binary, ".slice(1)">>, Env1),
    Cond = combine_conds([<<"Array.isArray(", Var/binary, ") && ", Var/binary, ".length > 0">>, HC, TC]),
    {Cond, Env2};
emit_pattern_match({tuple, _, Elems}, Var, Env) ->
    LenC = <<"Array.isArray(", Var/binary, ") && ", Var/binary, ".length === ", (integer_to_binary(length(Elems)))/binary>>,
    {Conds, EnvFinal} = lists:foldl(
        fun({Idx, P}, {Cs, E}) ->
            SubVar = <<Var/binary, "[", (integer_to_binary(Idx - 1))/binary, "]">>,
            {C, E1} = emit_pattern_match(P, SubVar, E),
            {Cs ++ [C], E1}
        end,
        {[LenC], Env},
        lists:enumerate(1, Elems)
    ),
    {combine_conds(Conds), EnvFinal};
emit_pattern_match({map, _, Fields}, Var, Env) ->
    BaseC = <<"(", Var/binary, " && typeof ", Var/binary, " === 'object' && !Array.isArray(", Var/binary, "))">>,
    {Conds, EnvFinal} = lists:foldl(
        fun({map_field_exact, _, KAst, VPat}, {Cs, E}) ->
            KJs = emit_expr(KAst, E),
            SubVar = <<"__pe.php.erl_get(", Var/binary, ", ", KJs/binary, ")">>,
            HasC = <<"__pe.php.maps_is_key(", KJs/binary, ", ", Var/binary, ")">>,
            {C, E1} = emit_pattern_match(VPat, SubVar, E),
            {Cs ++ [HasC, C], E1};
           (_, Acc) -> Acc
        end,
        {[BaseC], Env},
        Fields
    ),
    {combine_conds(Conds), EnvFinal};
emit_pattern_match({bin, L, [{bin_element, _, {string, _, S}, default, T0}, {bin_element, _, Rest, default, T}]}, Var, Env)
  when T0 =:= default orelse T0 =:= [utf8], is_list(T) ->
    %% <<"prefix", Rest/binary>>
    lists:any(fun(X) -> lists:member(X, [binary, bytes, bitstring, bits]) end, T) orelse no_pattern(L, Env),
    Pre = lyn_json:encode(unicode:characters_to_binary(S)),
    {C, Env1} = emit_pattern_match(Rest, <<Var/binary, ".slice(", Pre/binary, ".length)">>, Env),
    {combine_conds([<<"typeof ", Var/binary, " === 'string' && ", Var/binary, ".startsWith(", Pre/binary, ")">>, C]), Env1};
emit_pattern_match(Pat, _Var, Env) ->
    no_pattern(element(2, Pat), Env).

no_pattern(L, Env) ->
    fail(Env, L, <<"The browser can't match this pattern">>).

combine_conds(Conds) ->
    NonTriv = [C || C <- Conds, C =/= <<"true">>, C =/= <<>>],
    case NonTriv of
        [] -> <<"true">>;
        _ -> iolist_to_binary(lists:join(<<" && ">>, NonTriv))
    end.

%% Only `true` lets a guard through, and an error in it doesn't
emit_guards([], _Env) ->
    <<"true">>;
emit_guards(Guards, Env) ->
    Ors = [begin
        Js = iolist_to_binary(lists:join(<<" && ">>, [emit_guard(G, Env) || G <- AndGroup])),
        case may_fail(AndGroup) of
            true -> <<"__pe.php.erl_guard(() => ", Js/binary, ")">>;
            false -> Js
        end
    end || AndGroup <- Guards],
    case lists:member(<<"true">>, Ors) of
        true -> <<"true">>;
        false -> iolist_to_binary(lists:join(<<" || ">>, [<<"(", O/binary, ")">> || O <- Ors]))
    end.

%% A function given something it doesn't take is an error, and with that the guard doesn't hold
may_fail({call, _, {atom, _, F}, Args}) ->
    not erl_internal:type_test(F, length(Args)) orelse may_fail(Args);
may_fail({call, _, _, _}) -> true;
may_fail({op, _, Op, _, _}) when Op =:= '/'; Op =:= 'div'; Op =:= 'rem' -> true;
may_fail(T) when is_tuple(T) -> may_fail(tuple_to_list(T));
may_fail([H | T]) -> may_fail(H) orelse may_fail(T);
may_fail(_) -> false.

emit_guard({atom, _, true}, _Env) -> <<"true">>;
emit_guard({op, _, Op, A, B}, Env) when Op =:= 'andalso'; Op =:= 'and'; Op =:= ',' ->
    <<"(", (emit_guard(A, Env))/binary, " && ", (emit_guard(B, Env))/binary, ")">>;
emit_guard({op, _, Op, A, B}, Env) when Op =:= 'orelse'; Op =:= 'or' ->
    <<"(", (emit_guard(A, Env))/binary, " || ", (emit_guard(B, Env))/binary, ")">>;
emit_guard({op, _, 'not', A}, Env) ->
    <<"(", (emit_expr(A, Env))/binary, " === false)">>;
emit_guard(G, Env) ->
    <<"(", (emit_expr(G, Env))/binary, " === true)">>.

%% The keys in the order the browser has them in all maps (runtime/erlang.js, keyCmp), when they are known here
emit_map_literal(Assocs, Env) ->
    Fields = [{map_key(K, Env), emit_expr(V, Env)} || {_, _, K, V} <- Assocs],
    Known = lists:all(fun({{Name, _, _}, _}) -> Name =/= unknown end, Fields),
    Pairs = [<<Prop/binary, ": ", V/binary>> || {{_, _, Prop}, V} <- case Known of
        true -> [{K, V} || {_, {K, V}} <- lyn_maps:to_list(maps:from_list([{element(1, K), {K, V}} || {K, V} <- Fields]))];
        false -> Fields
    end],
    Literal = <<"({", (iolist_to_binary(lists:join(<<", ">>, Pairs)))/binary, "})">>,
    case Known orelse length(Fields) =:= 1 of
        true -> Literal;
        false -> <<"__pe.php.erl_map_update({}, ", Literal/binary, ")">>
    end.

%% A key's text when it is written out, its JavaScript, and that as a property
map_key({atom, _, A}, _Env) -> known_key(atom_to_binary(A, utf8));
map_key({bin, _, [{bin_element, _, {string, _, S}, default, default}]}, _Env) -> known_key(unicode:characters_to_binary(S));
map_key({bin, _, []}, _Env) -> known_key(<<>>);
map_key({integer, _, N}, _Env) -> known_key(integer_to_binary(N));
map_key(K, Env) ->
    Js = emit_expr(K, Env),
    {unknown, Js, <<"[", Js/binary, "]">>}.

known_key(Name) ->
    Js = lyn_json:encode(Name),
    {Name, Js, Js}.

proper_list({nil, _}, Acc) -> {proper, lists:reverse(Acc)};
proper_list({cons, _, H, T}, Acc) -> proper_list(T, [H | Acc]);
proper_list(Tail, Acc) -> {improper, lists:reverse(Acc), Tail}.

find_call_run(_VB, []) -> none;
find_call_run(VB, [#{idx := Idx, slots := Slots} | Rest]) ->
    case maps:get(<<"run">>, Slots, undefined) of
        VB -> {ok, Idx};
        _ -> find_call_run(VB, Rest)
    end.

%% Lowercase first char for JS state/local slot names (`Qty` -> `qty`, `DropColId` -> `dropColId`)
state_slot(<<C, Rest/binary>>) when C >= $A, C =< $Z -> <<(C + 32), Rest/binary>>;
state_slot(B) -> B.

js_prop(B) -> state_slot(B).

%% Names that mean something to JavaScript or to the code around it
js_var(B) ->
    S = state_slot(B),
    Reserved = [<<"s">>, <<"p">>, <<"arguments">>, <<"await">>, <<"async">>, <<"break">>, <<"case">>, <<"catch">>, <<"class">>, <<"const">>,
        <<"continue">>, <<"debugger">>, <<"default">>, <<"delete">>, <<"do">>, <<"document">>, <<"else">>, <<"enum">>, <<"eval">>, <<"export">>,
        <<"extends">>, <<"false">>, <<"finally">>, <<"for">>, <<"function">>, <<"if">>, <<"implements">>, <<"import">>, <<"in">>,
        <<"instanceof">>, <<"interface">>, <<"let">>, <<"location">>, <<"new">>, <<"null">>, <<"package">>, <<"private">>, <<"protected">>,
        <<"public">>, <<"console">>, <<"navigator">>, <<"history">>, <<"fetch">>, <<"return">>, <<"static">>, <<"super">>, <<"switch">>, <<"this">>, <<"throw">>, <<"true">>, <<"try">>, <<"typeof">>,
        <<"undefined">>, <<"var">>, <<"void">>, <<"while">>, <<"window">>, <<"with">>, <<"yield">>],
    case lists:member(S, Reserved) of
        true -> <<"_v_", S/binary>>;
        false -> S
    end.

capitalize(<<C, Rest/binary>>) when C >= $a, C =< $z -> <<(C - 32), Rest/binary>>;
capitalize(B) -> B.
