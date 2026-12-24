-module(lyn_file_compiler).

%% Compiles `.lyne` source files into:
%% 1. Valid Erlang module source (`.erl`) + `.beam` bytecode loaded into the BEAM VM
%%    (with SSR HTML rendering, reactive slots, BDD-pruned server reads, RPC & route endpoints,
%%    auth/permission/rate-limit/middleware/admin/service metadata via `__lyn_meta__/0`).
%% 2. Minimal browser JavaScript (`window.__lyn && window.__lyn.register(...)`) with
%%    0 bytes emitted for static components and inline V3 source maps for dev mode.

-export([
    compile_source/2,
    parse_source/2,
    compile_file/2,
    compile_and_load/2,
    load_compiled/1,
    beam/1,
    forms/1,
    erlang_code/1,
    derive_module_name/2
]).

compile_file(FilePath, Opts) ->
    case file:read_file(FilePath) of
        {ok, Source} ->
            compile_source(Source, Opts#{file => to_bin(FilePath)});
        {error, Reason} ->
            lyn_compile_error:raise(
                iolist_to_binary(io_lib:format("Could not read ~ts: ~p", [FilePath, Reason])),
                FilePath, 1, 1
            )
    end.

compile_and_load(Source, Opts) ->
    Compiled = compile_source(Source, Opts),
    load_compiled(Compiled),
    Compiled.

compile_source(Source, Opts) when is_binary(Source) ->
    #{file := File, module := ModName, module_bin := ModBin, preamble := PreambleForms, functions := AnnotatedFns,
      jsx_nodes := JsxNodes, comp_map := CompMap, server_fns := ServerFnMap} = parse_source(Source, Opts),

    %% 5. Erlang's own check of names and variables, on what was written
    lyn_check:lint(ModName, PreambleForms, AnnotatedFns, JsxNodes, File),

    %% 6. Compile each function
    lyn_client_emitter:reset_flags(),
    RpcFns = [N || #{name_bin := N, annotations := #{rpc := true}} <- AnnotatedFns],
    CompiledFns = [
        compile_fn(FnSpec, ModBin, JsxNodes, CompMap, {ServerFnMap, RpcFns}, Source, File)
        || FnSpec <- AnnotatedFns
    ],

    Components = [C || #{kind := component} = C <- CompiledFns],
    Functions = [F || #{kind := function} = F <- CompiledFns],

    JsParts = [maps:get(js, C) || C <- Components, maps:get(js, C) =/= <<>>],
    JsCode = iolist_to_binary(lists:join(<<"\n">>, JsParts)),
    DebugJsParts = [maps:get(debug_js, C) || C <- Components, maps:get(debug_js, C) =/= <<>>],
    DebugJs = iolist_to_binary(lists:join(<<"\n">>, DebugJsParts)),
    RemoteCalls = lists:usort(lists:append([maps:get(rpc_calls, C, []) || C <- Components])),
    RpcCalls = lists:usort([Fqn || {Fqn, _, _} <- RemoteCalls]),
    Uses = lists:usort(lists:append([maps:get(uses, C, []) || C <- Components])),

    Meta = #{
        file => File,
        module => ModName,
        module_bin => ModBin,
        components => [maps:get(meta, C) || C <- Components],
        pages => [maps:get(meta, C) || C <- Components, maps:get(page, maps:get(meta, C), undefined) =/= undefined],
        layouts => [maps:get(meta, C) || C <- Components, maps:get(layout, maps:get(meta, C), false) =:= true],
        not_found => [maps:get(meta, C) || C <- Components, maps:get(not_found, maps:get(meta, C), false) =:= true],
        server_functions => [maps:get(meta, F) || F <- Functions],
        endpoints => [maps:get(meta, F) || F <- Functions, maps:get(route, maps:get(meta, F), undefined) =/= undefined],
        admin_actions => [maps:get(meta, X) || X <- CompiledFns, maps:get(admin, maps:get(meta, X), undefined) =/= undefined],
        rpc_calls => RpcCalls,
        remote_calls => RemoteCalls,
        uses => Uses,
        tags => lyn_check:tags(JsxNodes),
        remotes => lyn_check:remotes(AnnotatedFns, JsxNodes),
        functions => [{N, A} || #{name := N, arity := A} <- AnnotatedFns],
        js_code => JsCode,
        debug_js => DebugJs
    },

    ErlCode = emit_erlang_module(ModName, PreambleForms, CompiledFns, Meta),
    #{
        file => File,
        source => source_name(to_bin(maps:get(root, Opts, <<".">>)), File),
        module => ModName,
        %% (with the marks of lyn_lines in it; erlang_code/1 gives it without)
        erl_code => ErlCode,
        js_code => JsCode,
        debug_js => DebugJs,
        meta => Meta
    }.

%% Steps 1 to 4 of compiling a file: what it declares, as the compiler reads it (Lyn Studio's component graph
%% reads files this way too)
parse_source(Source, Opts) when is_binary(Source) ->
    File = to_bin(maps:get(file, Opts, <<"<eval>.lyne">>)),
    Root = to_bin(maps:get(root, Opts, <<".">>)),
    DefaultMod = maps:get(module, Opts, derive_module_name(Root, File)),

    %% (a file saved in another encoding: say so, with the line)
    case unicode:characters_to_binary(Source) of
        Source -> ok;
        {_, Read, _} ->
            lyn_compile_error:raise(<<"The file isn't UTF-8 text: save it as UTF-8">>, File, 1 + length(binary:matches(Read, <<"\n">>)), 1)
    end,

    %% 1. Extract JSX trees into `'__lyn_jsx_N__'` placeholders preserving line numbers
    {Template, JsxNodes0} = lyn_jsx_parser:extract(Source, File),
    JsxNodes = parse_jsx_expressions(JsxNodes0, File),

    %% 2. Token-rewrite (`Var := Expr`, `Obj.field`, `Obj.method(...)`) and parse Erlang forms
    Forms = lyn_token_rewrite:parse_forms(Template, File),

    %% 3. Separate module attributes, records/exports, and annotated functions
    {ModName, PreambleForms, AnnotatedFns} = collect_forms(Forms, DefaultMod, File),
    ModBin = atom_to_binary(ModName, utf8),

    %% 4. Identify components vs server functions
    {CompMap0, ServerFnMap} = classify_functions(AnnotatedFns, ModBin, JsxNodes),
    CompMap = CompMap0#{functions => [{N, A} || #{name := N, arity := A} <- AnnotatedFns]},
    #{file => File, module => ModName, module_bin => ModBin, preamble => PreambleForms, functions => AnnotatedFns,
      jsx_nodes => JsxNodes, comp_map => CompMap, server_fns => ServerFnMap}.

load_compiled(#{file := File} = Compiled) ->
    {Mod, Bin} = beam(Compiled),
    load_beam(Mod, File, Bin).

%% The compiled file as Erlang bytecode
beam(#{file := File} = Compiled) ->
    case compile:forms(forms(Compiled), [return_errors, return_warnings, nowarn_unused_vars, nowarn_unused_function, nowarn_shadow_vars]) of
        {ok, Mod, Bin} ->
            {Mod, Bin};
        {ok, Mod, Bin, _Warns} ->
            {Mod, Bin};
        {error, Errors, _Warns} ->
            Lines = [case L of {N, _} -> N; N when is_integer(N) -> N; _ -> 1 end || {_, Es} <- Errors, {L, _, _} <- Es],
            lyn_compile_error:raise(format_compile_errors(Errors), File, hd(Lines ++ [1]), 1)
    end.

%% How errors name a file: from the app's folder on
source_name(Root, File) ->
    case string:prefix(File, <<(string:trim(Root, trailing, "/"))/binary, "/">>) of
        nomatch -> File;
        Rel -> Rel
    end.

%% The module in Erlang, to read (.lyn-cache/erl)
erlang_code(Compiled) ->
    unicode:characters_to_binary([erl_pp:form(F, [{encoding, unicode}]) || F <- forms(Compiled)]).

%% The compiled file as Erlang's abstract code, each expression on its line of the .lyne file
forms(#{file := File, meta := #{components := Components, server_functions := Functions}} = Compiled) ->
    Lines = maps:from_list(lists:append([[{{N, A}, L}, {{render_name(Name), 1}, L}] || #{fun_atom := N, name := Name, arity := A, line := L} <- Components])
                           ++ [{{N, A}, L} || #{fun_atom := N, arity := A, line := L} <- Functions]),
    lyn_lines:place(lyn_maps:in_browser_order(written(Compiled)), unicode:characters_to_list(maps:get(source, Compiled, File)), fun(N, A) -> maps:get({N, A}, Lines, 1) end).

render_name(NameBin) -> binary_to_atom(<<"__lyn_render_", NameBin/binary>>, utf8).

%% The module as it was written, with the marks
written(#{erl_code := ErlCode, file := File}) ->
    Str = unicode:characters_to_list(ErlCode, utf8),
    case erl_scan:string(Str, 1) of
        {ok, Tokens, _} ->
            [parse_generated_form(FT, File, ErlCode) || FT <- split_forms(Tokens)];
        {error, {Loc, Mod, Err}, _} ->
            lyn_compile_error:raise(
                iolist_to_binary(io_lib:format("Generated Erlang scan error (~p): ~s", [Loc, Mod:format_error(Err)])),
                File, 1, 1
            )
    end.

load_beam(Mod, File, Bin) ->
    _ = code:purge(Mod),
    case code:load_binary(Mod, unicode:characters_to_list(File), Bin) of
        {module, Mod} ->
            lyn_component_registry:register_module(Mod),
            lyn_server_registry:register_module(Mod),
            {ok, Mod};
        {error, Reason} ->
            lyn_compile_error:raise(
                iolist_to_binary(io_lib:format("Failed to load module ~p: ~p", [Mod, Reason])),
                File, 1, 1
            )
    end.

parse_generated_form(Toks, File, _ErlCode) ->
    case erl_parse:parse_form(Toks) of
        {ok, Form} -> Form;
        {error, {Line, Mod, Err}} ->
            lyn_compile_error:raise(
                iolist_to_binary(io_lib:format("Generated Erlang parse error line ~p: ~s", [Line, Mod:format_error(Err)])),
                File, Line, 1
            )
    end.

split_forms(Tokens) ->
    split_forms(Tokens, [], []).
split_forms([], [], Acc) -> lists:reverse(Acc);
split_forms([], Cur, Acc) -> lists:reverse([lists:reverse(Cur) | Acc]);
split_forms([{dot, _} = D | Rest], Cur, Acc) -> split_forms(Rest, [], [lists:reverse([D | Cur]) | Acc]);
split_forms([T | Rest], Cur, Acc) -> split_forms(Rest, [T | Cur], Acc).

format_compile_errors(Errors) ->
    Lines = lists:flatmap(
        fun({_File, ErrList}) ->
            [io_lib:format("line ~p: ~s", [L, M:format_error(E)]) || {L, M, E} <- ErrList]
        end,
        Errors
    ),
    iolist_to_binary(lists:join(<<"; ">>, Lines)).

%% Parse every JSX `{expr}` string into Erlang AST
parse_jsx_expressions(JsxNodes, File) ->
    maps:map(fun(_Id, El) -> parse_el_exprs(El, File) end, JsxNodes).

parse_el_exprs(#{type := element, attrs := Attrs, children := Children} = El, File) ->
    Attrs1 = lists:map(
        fun(#{kind := expr, value := #{code := Code, line := Line} = V} = A) ->
            Ast = lyn_token_rewrite:parse_expr(Code, File, Line),
            A#{value => V#{ast => Ast}};
           (A) -> A
        end,
        Attrs
    ),
    Children1 = lists:map(
        fun(#{type := element} = C) -> parse_el_exprs(C, File);
           (#{type := expr, code := Code, line := Line} = C) ->
            Ast = lyn_token_rewrite:parse_expr(Code, File, Line),
            C#{ast => Ast};
           (C) -> C
        end,
        Children
    ),
    El#{attrs => Attrs1, children => Children1}.

%% Collect module attributes, preamble forms, and function definitions with their attached Lyn annotations
collect_forms(Forms, DefaultMod, File) ->
    collect_forms(Forms, DefaultMod, [], #{}, [], File).

collect_forms([], _ModName, _Preamble, #{line := L} = _Pending, _Fns, File) ->
    lyn_compile_error:raise(<<"This attribute stands before no function">>, File, line(L), 1);
collect_forms([], ModName, Preamble, _Pending, Fns, _File) ->
    {ModName, lists:reverse(Preamble), lists:reverse(Fns)};
collect_forms([{attribute, L, module, M} | Rest], _ModName, Preamble, PendingAnn, Fns, File) ->
    lyn_check:module_name(M, File, L),
    collect_forms(Rest, M, Preamble, PendingAnn, Fns, File);
collect_forms([{attribute, _, export, _} | Rest], ModName, Preamble, PendingAnn, Fns, File) ->
    %% All functions are auto-exported cleanly so we skip duplicate manual exports
    collect_forms(Rest, ModName, Preamble, PendingAnn, Fns, File);
collect_forms([{attribute, L, Attr, Val} = Form | Rest], ModName, Preamble, PendingAnn, Fns, File) ->
    case lyn_check:attribute(Attr) of
        lyn ->
            lyn_check:annotation(Attr, Val, PendingAnn, File, L),
            Ann = try merge_annotation(Attr, Val, PendingAnn)
            catch _:_ ->
                lyn_compile_error:raise(io_lib:format("-~s can't have this value: ~tp", [Attr, Val]), File, line(L), 1)
            end,
            collect_forms(Rest, ModName, Preamble, maps:merge(#{line => L}, Ann), Fns, File);
        erlang ->
            collect_forms(Rest, ModName, [Form | Preamble], PendingAnn, Fns, File);
        {unknown, Hint} ->
            lyn_compile_error:raise([<<"There is no attribute -">>, atom_to_binary(Attr, utf8), Hint], File, line(L), 1)
    end;
collect_forms([{function, Line, Name, Arity, Clauses} | Rest], ModName, Preamble, PendingAnn, Fns, File) ->
    FnSpec = #{
        name => Name,
        name_bin => atom_to_binary(Name, utf8),
        arity => Arity,
        line => line(Line),
        %% where its attributes start: the %% comment above them describes it (the Admin Console shows it)
        doc_line => line(maps:get(line, PendingAnn, Line)),
        clauses => Clauses,
        annotations => maps:remove(line, PendingAnn)
    },
    collect_forms(Rest, ModName, Preamble, #{}, [FnSpec | Fns], File);
collect_forms([{eof, _} | Rest], ModName, Preamble, PendingAnn, Fns, File) ->
    collect_forms(Rest, ModName, Preamble, PendingAnn, Fns, File);
collect_forms([Other | _], _ModName, _Preamble, _PendingAnn, _Fns, File) ->
    lyn_compile_error:raise(io_lib:format("This can't be read: ~tp", [Other]), File, 1, 1).

line({L, _}) -> L;
line(L) when is_integer(L) -> L;
line(A) -> erl_anno:line(A).

merge_annotation(page, Val, Ann) ->
    Spec = case Val of
        {Path, Opts} when is_map(Opts) -> Opts#{path => to_bin(Path)};
        Path when is_list(Path); is_binary(Path) -> #{path => to_bin(Path)}
    end,
    Ann#{page => Spec};
merge_annotation(layout, _Val, Ann) -> Ann#{layout => true};
merge_annotation(not_found, _Val, Ann) -> Ann#{not_found => true};
merge_annotation(route, {Method, Path}, Ann) ->
    Ann#{route => #{method => string:uppercase(to_bin(Method)), path => to_bin(Path)}};
merge_annotation(route, Path, Ann) ->
    Ann#{route => #{method => <<"GET">>, path => to_bin(Path)}};
merge_annotation(server, _Val, Ann) -> Ann#{rpc => true};
merge_annotation(rpc, _Val, Ann) -> Ann#{rpc => true};
merge_annotation(admin, Val, Ann) ->
    Spec = case Val of
        M when is_map(M) -> M;
        true -> #{};
        Title -> #{title => to_bin(Title)}
    end,
    Ann#{admin => Spec};
merge_annotation(permission, Val, Ann) ->
    Perms = case Val of
        L when is_list(L) ->
            case io_lib:printable_unicode_list(L) of
                true -> [unicode:characters_to_binary(L)];
                false -> [to_bin(P) || P <- L]
            end;
        P -> [to_bin(P)]
    end,
    Ann#{permission => maps:get(permission, Ann, []) ++ Perms};
merge_annotation(auth, Val, Ann) -> Ann#{auth => Val};
merge_annotation(rate_limit, {Max, Win}, Ann) -> Ann#{rate_limit => #{max => Max, window => Win}};
merge_annotation(rate_limit, M, Ann) when is_map(M) -> Ann#{rate_limit => M};
merge_annotation(rate_limit, Max, Ann) when is_integer(Max) -> Ann#{rate_limit => #{max => Max, window => 60}};
merge_annotation(middleware, Val, Ann) ->
    List = case is_list(Val) of true -> Val; false -> [Val] end,
    Ann#{middleware => maps:get(middleware, Ann, []) ++ List};
merge_annotation(service, Val, Ann) ->
    Spec = case Val of
        M when is_map(M) -> M;
        Name -> #{name => to_bin(Name)}
    end,
    Ann#{service => Spec};
merge_annotation(component, _Val, Ann) -> Ann#{component => true}.

%% Marked as a function for a server: never a component, even if it answers with markup
is_server_fn(Ann) ->
    lists:any(fun(K) -> maps:is_key(K, Ann) end, [route, rpc, admin, service]).

classify_functions(Fns, ModBin, JsxNodes) ->
    lists:foldl(
        fun(#{name_bin := NameBin, clauses := Clauses, annotations := Ann}, {CMap, SMap}) ->
            IsComp =
                maps:get(component, Ann, false) =:= true orelse
                maps:get(page, Ann, undefined) =/= undefined orelse
                maps:get(layout, Ann, false) =:= true orelse
                maps:get(not_found, Ann, false) =:= true orelse
                (not is_server_fn(Ann) andalso
                 clauses_return_jsx(Clauses, JsxNodes)),
            Fqn = <<ModBin/binary, ":", NameBin/binary>>,
            case IsComp of
                true ->
                    %% Map both snake_case and PascalCase component references (`card` & `Card`)
                    Pascal = to_pascal(NameBin),
                    {CMap#{NameBin => Fqn, Pascal => Fqn}, SMap};
                false ->
                    {CMap, SMap#{NameBin => Fqn}}
            end
        end,
        {#{}, #{}},
        Fns
    ).

clauses_return_jsx(Clauses, JsxNodes) ->
    lists:any(
        fun({clause, _, _, _, Body}) ->
            lyn_flow:is_markup(lists:last(Body), #{jsx_nodes => JsxNodes})
        end,
        Clauses
    ).

compile_fn(#{name := Name, name_bin := NameBin, arity := Arity, clauses := Clauses, annotations := Ann, line := Line} = Spec, ModBin, JsxNodes, CompMap, SFns, RawSource, File) ->
    Fqn = <<ModBin/binary, ":", NameBin/binary>>,
    IsComp =
        maps:get(component, Ann, false) =:= true orelse
        maps:get(page, Ann, undefined) =/= undefined orelse
        maps:get(layout, Ann, false) =:= true orelse
        maps:get(not_found, Ann, false) =:= true orelse
        (not is_server_fn(Ann) andalso
         clauses_return_jsx(Clauses, JsxNodes)),
    case IsComp of
        true ->
            compile_component(Name, NameBin, Arity, Clauses, Ann, Line, Fqn, ModBin, JsxNodes, CompMap, SFns, RawSource, File);
        false ->
            #{meta := FnMeta} = Fn = compile_server_fn(Name, NameBin, Arity, Clauses, Ann, Line, Fqn, JsxNodes, CompMap),
            Fn#{meta => FnMeta#{doc_line => maps:get(doc_line, Spec, Line)}}
    end.

compile_component(Name, NameBin, Arity, Clauses, Ann, Line, Fqn, ModBin, JsxNodes, CompMap, {ServerFnMap, RpcFns}, RawSource, File) ->
    [{clause, _, Params, _, _} | _] = Clauses,
    Env0 = #{
        jsx_nodes => JsxNodes,
        server_fns => ServerFnMap,
        rpc_fns => RpcFns,
        comp_map => CompMap,
        module_bin => ModBin,
        file => File,
        bound => #{}
    },
    Analyses = [
        lyn_flow:analyze_component(Body, lyn_flow:collect_vars(Ps), JsxNodes, ServerFnMap, CompMap)
        || {clause, _, Ps, _, Body} <- Clauses
    ],
    Interactive = lists:any(fun(#{interactive := I}) -> I end, Analyses),
    {FnErl, JsCode, DebugJs, RpcCalls, Uses} = case {Interactive, Clauses} of
        {false, _} ->
            %% Static component: 0 bytes of client JS!
            #{erl := Erl} = compile_server_fn(Name, NameBin, Arity, Clauses, Ann, Line, Fqn, JsxNodes, CompMap),
            {Erl, <<>>, <<>>, [], []};
        {true, [{clause, _, _, [], Body}]} ->
            Analysis = #{scope := Scope} = lyn_flow:analyze_component(Body, lyn_flow:collect_vars(Params), JsxNodes, ServerFnMap, CompMap),
            CeEnv0 = maps:merge(Env0, maps:with([states, setters, derived, hoisted, calls, locals], Scope)),
            CeEnv = CeEnv0#{async => lyn_client_emitter:async_helpers(maps:get(hoisted, Scope), CeEnv0)},
            {ErlBody, Js, Debug, Calls, Used} =
                compile_interactive_component(Fqn, NameBin, Analysis, Scope, CeEnv, JsxNodes, CompMap, RawSource, File),
            ParamsCode = iolist_to_binary(lists:join(<<", ">>, [format_ast(P) || P <- Params])),
            {iolist_to_binary([NameBin, <<"(">>, ParamsCode, <<") ->\n    ">>, ErlBody, <<".">>]), Js, Debug, Calls, Used};
        {true, [{clause, CL, _, _, _} | _]} ->
            lyn_compile_error:raise([NameBin, <<" has state or event handlers, so it can have one clause, without a guard. Use `case` or `if` in its markup">>],
                File, line(CL), 1)
    end,
    %% Also emit a map-props entry point `Name_props(PropsMap)` if Arity =:= 1 or 0
    PropsWrapper = emit_props_wrapper(Name, Arity, Params),
    Meta = #{
        name => NameBin,
        fun_atom => Name,
        arity => Arity,
        fqn => Fqn,
        line => Line,
        browser => lyn_browser_component:compile(Fqn, Clauses, Env0),
        interactive => Interactive,
        page => maps:get(page, Ann, undefined),
        layout => maps:get(layout, Ann, false),
        not_found => maps:get(not_found, Ann, false),
        permission => maps:get(permission, Ann, []),
        auth => maps:get(auth, Ann, undefined),
        middleware => maps:get(middleware, Ann, []),
        rate_limit => maps:get(rate_limit, Ann, undefined)
    },
    #{
        kind => component,
        name => Name,
        arity => Arity,
        erl => <<FnErl/binary, "\n", PropsWrapper/binary>>,
        js => JsCode,
        debug_js => DebugJs,
        rpc_calls => RpcCalls,
        uses => Uses,
        meta => Meta
    }.

compile_interactive_component(Fqn, NameBin, Analysis, Scope, CeEnv, JsxNodes, CompMap, RawSource, File) ->
    Stmts = maps:get(stmts, Analysis),
    RetExpr = maps:get(return_expr, Analysis),
    %% 1. Emit reactive return JSX & gather JS bindings + BDD-guarded reads
    St0 = #{
        el_idx => 0,
        text_idx => 0,
        block_idx => 0,
        handler_idx => 0,
        events => [],
        texts => [],
        attrs => [],
        blocks => [],
        handlers => [],
        jsx_nodes => JsxNodes,
        comp_map => CompMap,
        scope => Scope,
        ce_env => CeEnv,
        guard => 1
    },
    {RetCode, St1} = emit_interactive_ast(RetExpr, St0),
    %% 2. Emit page effects (`lyn_page:title(Expr)` depending on state)
    PageEffectsJs = lists:map(
        fun(#{kind := Kind, expr := Expr}) ->
            lyn_flow:record_read(Expr, Scope, 1),
            Js = lyn_client_emitter:emit_render(Expr, CeEnv),
            <<"{kind: ", (lyn_json:encode(Kind))/binary, ", fn: (s, p) => (", Js/binary, ")}">>
        end,
        maps:get(page_effects, Analysis)
    ),
    %% 3. Emit `call()` entries
    CallsJs = lists:map(
        fun(#{slots := Slots, target := Target, lazy := Lazy, method := Method, is_fn := IsFn}) ->
            JsSlots = maps:fold(fun(K, V, Acc) -> Acc#{K => lyn_client_emitter:state_slot(V)} end, #{}, Slots),
            SlotsJson = lyn_json:encode(JsSlots),
            LazyJs = case Lazy of true -> <<"true">>; false -> <<"false">> end,
            TargetJs = case IsFn of
                true ->
                    lyn_flow:record_read(Target, Scope, 1),
                    <<"fn: ", (lyn_client_emitter:emit_handler(Target, CeEnv, #{returns => true}))/binary>>;
                false ->
                    lyn_flow:record_read(Target, Scope, 1),
                    MPart = case Method of
                        undefined -> <<>>;
                        M -> <<", method: (s, p) => (", (lyn_json:encode(M))/binary, ")">>
                    end,
                    <<"url: (s, p) => (", (lyn_client_emitter:emit_render(Target, CeEnv))/binary, ")", MPart/binary>>
            end,
            <<"{vars: ", SlotsJson/binary, ", lazy: ", LazyJs/binary, ", ", TargetJs/binary, "}">>
        end,
        maps:get(calls, Analysis)
    ),
    %% 4. Emit hoisted local helpers used by handlers
    HoistedJs = emit_helpers([], maps:get(hoisted, Scope), CeEnv),
    %% 5. Assemble `window.__lyn.register(Fqn, {...})`
    Events = lists:reverse(maps:get(events, St1)),
    Texts = lists:reverse(maps:get(texts, St1)),
    Attrs = lists:reverse(maps:get(attrs, St1)),
    Blocks = lists:reverse(maps:get(blocks, St1)),
    Handlers = lists:reverse(maps:get(handlers, St1)),
    ContextsMap = maps:fold(
        fun(Var, #{key := Key}, Acc) -> Acc#{lyn_client_emitter:state_slot(Var) => Key} end,
        #{},
        maps:get(contexts, Analysis)
    ),
    HasLive = maps:size(maps:get(lives, Analysis)) > 0,
    NavUsed = lyn_client_emitter:take_nav_used(),

    lists:foreach(fun({Fqn1, Arity, Line}) -> lyn_client_emitter:record_rpc(Fqn1, Arity, Line) end, live_loaders(Stmts, CeEnv)),
    RpcCalls = lyn_client_emitter:take_remote_calls(),
    Uses = lyn_client_emitter:take_uses(),

    DefParts0 = [],
    DefParts1 = case Events of [] -> DefParts0; _ -> DefParts0 ++ [<<"events: [", (iolist_to_binary(lists:join(<<", ">>, Events)))/binary, "]">>] end,
    DefParts2 = case Texts of [] -> DefParts1; _ -> DefParts1 ++ [<<"texts: {", (iolist_to_binary(lists:join(<<", ">>, Texts)))/binary, "}">>] end,
    DefParts3 = case Attrs of [] -> DefParts2; _ -> DefParts2 ++ [<<"attrs: [", (iolist_to_binary(lists:join(<<", ">>, Attrs)))/binary, "]">>] end,
    DefParts4 = case Blocks of [] -> DefParts3; _ -> DefParts3 ++ [<<"blocks: {", (iolist_to_binary(lists:join(<<", ">>, Blocks)))/binary, "}">>] end,
    DefParts5 = case Handlers of [] -> DefParts4; _ -> DefParts4 ++ [<<"handlers: {", (iolist_to_binary(lists:join(<<", ">>, Handlers)))/binary, "}">>] end,
    DefParts6 = case maps:size(ContextsMap) > 0 of true -> DefParts5 ++ [<<"context: ", (lyn_json:encode(ContextsMap))/binary>>]; false -> DefParts5 end,
    DefParts7 = case HasLive of true -> DefParts6 ++ [<<"live: true">>]; false -> DefParts6 end,
    DefParts8 = case PageEffectsJs of [] -> DefParts7; _ -> DefParts7 ++ [<<"page: [", (iolist_to_binary(lists:join(<<", ">>, PageEffectsJs)))/binary, "]">>] end,
    DefParts9 = case CallsJs of [] -> DefParts8; _ -> DefParts8 ++ [<<"calls: [", (iolist_to_binary(lists:join(<<", ">>, CallsJs)))/binary, "]">>] end,
    DefParts10 = case NavUsed of true -> DefParts9 ++ [<<"nav: true">>]; false -> DefParts9 end,

    %% In lyn.guard(): an exception in this component's code is reported with its name, and the components after it
    %% on the page still register and hydrate
    JsCode = iolist_to_binary([
        <<"window.__lyn && window.__lyn.guard(">>, lyn_json:encode(Fqn), <<", () => { ">>,
        [[H, <<" ">>] || H <- HoistedJs],
        <<"window.__lyn.register(">>, lyn_json:encode(Fqn), <<", {">>, lists:join(<<", ">>, DefParts10), <<"}); });">>
    ]),
    DebugJs = lyn_source_map:debug_code(JsCode, <<(filename:basename(File))/binary, ".", NameBin/binary, ".js">>, RawSource, File),

    %% 6. Emit server Erlang statements + BDD `send_reads` + `wrap_output`
    Sends = lyn_flow:build_sends(fun(Ast) -> emit_server_ast(Ast, JsxNodes, CompMap) end),
    ServerStmtLines = emit_interactive_stmts(Stmts, JsxNodes, CompMap, CeEnv),
    ErlBody = iolist_to_binary([
        <<"LynPe = lyn_component_context:new(lyn_component_registry:next_id(), ">>,
        io_lib:format("~p", [Fqn]), <<"),\n    ">>,
        <<"lyn_component_context:mark_interactive(LynPe),\n    ">>,
        <<"try\n        ">>,
        case ServerStmtLines of
            [] -> <<>>;
            _ -> <<(iolist_to_binary(lists:join(<<",\n        ">>, ServerStmtLines)))/binary, ",\n        ">>
        end,
        <<"lyn_component_context:send_reads(LynPe, ">>,
        maps:get(nodes, Sends), <<", ">>, maps:get(decisions, Sends), <<", ">>, maps:get(reads, Sends), <<"),\n        ">>,
        <<"LynOut = ">>, RetCode, <<",\n        ">>,
        <<"lyn_component_registry:mark_used(">>, io_lib:format("~p", [Fqn]), <<"),\n        ">>,
        <<"lyn_component_context:wrap_output(LynPe, LynOut)\n    ">>,
        <<"after\n        lyn_component_context:cleanup(LynPe)\n    end">>
    ]),
    {ErlBody, JsCode, DebugJs, RpcCalls, Uses}.

%% The local funs that browser code calls, and those that they call
emit_helpers(Done, Hoisted, CeEnv) ->
    case [N || N <- lyn_flow:used_hoisted(), not lists:member(N, Done), maps:is_key(N, Hoisted)] of
        [] -> [];
        [Name | _] ->
            [lyn_client_emitter:emit_helper(Name, maps:get(Name, Hoisted), CeEnv) | emit_helpers([Name | Done], Hoisted, CeEnv)]
    end.

%% What the branches of server-decided choices bind is the server's too
ce_env(Scope, CeEnv) ->
    CeEnv#{locals => maps:get(locals, Scope)}.

%% A call that may be to a function marked -rpc. (whether it is, the check of the project says)
server_call({call, L, {remote, _, {atom, _, M}, {atom, _, F}}, Args}, _Env) ->
    {<<(atom_to_binary(M, utf8))/binary, ":", (atom_to_binary(F, utf8))/binary>>, Args, L};
server_call({call, L, {atom, _, F}, Args}, #{rpc_fns := Rpc, module_bin := Mod}) ->
    FB = atom_to_binary(F, utf8),
    case lists:member(FB, Rpc) of
        true -> {<<Mod/binary, ":", FB/binary>>, Args, L};
        false -> none
    end;
server_call(_, _) ->
    none.

live_loaders(Stmts, CeEnv) ->
    lists:flatmap(
        fun({live, _, #{kind := auto, loader := Ast}, _}) ->
                [{F, length(Args), L} || {F, Args, L} <- [server_call(Ast, CeEnv)]];
           ({live, _, #{kind := channel, init := Ast}, _}) ->
                %% (no line: it doesn't have to be one)
                [{F, length(Args), 0} || {F, Args, _} <- [server_call(Ast, CeEnv)]];
           (_) -> []
        end, Stmts).

emit_interactive_stmts(Stmts, JsxNodes, CompMap, CeEnv) ->
    lists:flatmap(
        fun({state, Var, undefined, InitAst, _}) ->
                Slot = lyn_client_emitter:state_slot(Var),
                InitCode = emit_server_ast(InitAst, JsxNodes, CompMap),
                [<<Var/binary, " = lyn_component_context:state(LynPe, ", (io_lib_bin(Slot))/binary, ", ", InitCode/binary, ")">>];
           ({state, Var, SetVar, InitAst, _}) ->
                Slot = lyn_client_emitter:state_slot(Var),
                InitCode = emit_server_ast(InitAst, JsxNodes, CompMap),
                [
                    <<Var/binary, " = lyn_component_context:state(LynPe, ", (io_lib_bin(Slot))/binary, ", ", InitCode/binary, ")">>,
                    <<SetVar/binary, " = fun(LynNewVal) -> LynNewVal end">>
                ];
           ({context, Var, KeyBin, DefAst, _}) ->
                Slot = lyn_client_emitter:state_slot(Var),
                DefCode = emit_server_ast(DefAst, JsxNodes, CompMap),
                [<<Var/binary, " = lyn_component_context:context(LynPe, ", (io_lib_bin(Slot))/binary, ", ", (io_lib_bin(KeyBin))/binary, ", ", DefCode/binary, ")">>];
           ({live, Var, #{kind := auto, loader := LoaderAst, line := L}, _}) ->
                Slot = lyn_client_emitter:state_slot(Var),
                LoaderCode = emit_server_ast(LoaderAst, JsxNodes, CompMap),
                {Fqn, ArgsCode} = case server_call(LoaderAst, CeEnv) of
                    {F, Args, _} -> {F, [emit_server_ast(A, JsxNodes, CompMap) || A <- Args]};
                    none ->
                        lyn_compile_error:raise(<<"live() needs a function marked -rpc. to ask for the new value: `Tasks = live(list_tasks())`">>,
                            maps:get(file, CeEnv), line(L), 1)
                end,
                [<<Var/binary, " = lyn_component_context:live_auto(LynPe, ", (io_lib_bin(Slot))/binary, ", fun() -> ", LoaderCode/binary, " end, ",
                    (io_lib_bin(Fqn))/binary, ", [", (iolist_to_binary(lists:join(<<", ">>, ArgsCode)))/binary, "])">>];
           ({live, Var, #{kind := channel, channel := ChanAst, init := InitAst}, _}) ->
                Slot = lyn_client_emitter:state_slot(Var),
                ChanCode = emit_server_ast(ChanAst, JsxNodes, CompMap),
                InitCode = emit_server_ast(InitAst, JsxNodes, CompMap),
                %% With a server function as its first value, each event asks that again; otherwise an event brings the value
                {FqnCode, ArgsCode} = case server_call(InitAst, CeEnv) of
                    {F, Args, _} -> {io_lib_bin(F), [emit_server_ast(A, JsxNodes, CompMap) || A <- Args]};
                    none -> {<<"undefined">>, []}
                end,
                [<<Var/binary, " = lyn_component_context:live(LynPe, ", (io_lib_bin(Slot))/binary, ", ", ChanCode/binary, ", ", InitCode/binary,
                    ", ", FqnCode/binary, ", [", (iolist_to_binary(lists:join(<<", ">>, ArgsCode)))/binary, "])">>];
           ({call_hook, #{idx := Idx, slots := Slots, init := InitAst}, _}) ->
                JsSlots = maps:fold(fun(K, V, Acc) -> Acc#{K => lyn_client_emitter:state_slot(V)} end, #{}, Slots),
                InitCode = emit_server_ast(InitAst, JsxNodes, CompMap),
                CallInit = <<"lyn_component_context:call_hook(LynPe, ", (io_lib_bin(JsSlots))/binary, ", ", InitCode/binary, ")">>,
                DataVar = maps:get(<<"data">>, Slots, undefined),
                LoadVar = maps:get(<<"loading">>, Slots, undefined),
                ErrVar = maps:get(<<"error">>, Slots, undefined),
                RunVar = maps:get(<<"run">>, Slots, undefined),
                StatusVar = maps:get(<<"status">>, Slots, undefined),
                ProgVar = maps:get(<<"progress">>, Slots, undefined),
                DetailVar = maps:get(<<"errorData">>, Slots, undefined),
                CodeVar = maps:get(<<"code">>, Slots, undefined),
                Binds = [
                    <<"LynCall", (integer_to_binary(Idx))/binary, " = ", CallInit/binary>>
                ] ++
                [<<DataVar/binary, " = maps:get(data, LynCall", (integer_to_binary(Idx))/binary, ")">> || DataVar =/= undefined] ++
                [<<LoadVar/binary, " = maps:get(loading, LynCall", (integer_to_binary(Idx))/binary, ")">> || LoadVar =/= undefined] ++
                [<<ErrVar/binary, " = maps:get(error, LynCall", (integer_to_binary(Idx))/binary, ")">> || ErrVar =/= undefined] ++
                [<<RunVar/binary, " = maps:get(run, LynCall", (integer_to_binary(Idx))/binary, ")">> || RunVar =/= undefined] ++
                [<<StatusVar/binary, " = maps:get(status, LynCall", (integer_to_binary(Idx))/binary, ")">> || StatusVar =/= undefined] ++
                [<<ProgVar/binary, " = maps:get(progress, LynCall", (integer_to_binary(Idx))/binary, ")">> || ProgVar =/= undefined] ++
                [<<DetailVar/binary, " = undefined">> || DetailVar =/= undefined] ++
                [<<CodeVar/binary, " = 0">> || CodeVar =/= undefined],
                Binds;
           ({derived, _Var, _Rhs, Stmt}) ->
                [emit_server_ast(Stmt, JsxNodes, CompMap)];
           ({local, _Var, _Rhs, Stmt}) ->
                [emit_server_ast(Stmt, JsxNodes, CompMap)];
           ({stmt, Stmt}) ->
                [emit_server_ast(Stmt, JsxNodes, CompMap)]
        end,
        Stmts
    ).

%% Interactive AST & JSX emission (server code + JS bindings)
emit_interactive_ast(Ast, #{jsx_nodes := JsxNodes, scope := Scope, comp_map := CompMap} = St) ->
    case lyn_flow:jsx_id(Ast) of
        {ok, Id} ->
            El = maps:get(Id, JsxNodes),
            emit_interactive_jsx(El, St);
        none ->
            case lyn_flow:is_browser(Ast, Scope) of
                false ->
                    {emit_server_child(Ast, JsxNodes, CompMap), St};
                true ->
                    case {lyn_flow:server_choice(Ast, Scope), Ast} of
                        {{ok, Choice, Clauses}, _} ->
                            emit_server_choice(Choice, Clauses, St);
                        {false, {block, _, [_, _ | _] = Exprs}} ->
                            Stmts = lists:droplast(Exprs),
                            %% (a fun is no value the server could send)
                            Funs = [] =/= [x || {match, _, _, {'fun', _, _}} <- Stmts],
                            case Funs orelse lyn_flow:is_browser(Stmts, Scope) orelse lyn_flow:is_markup(Stmts, Scope) of
                                true ->
                                    emit_reactive_binding(Ast, St);
                                false ->
                                    %% Values for the markup after them: the server's, like the component's own
                                    In = lyn_flow:enter({block, 1, Stmts}, 0, [P || {match, _, P, _} <- Stmts], Scope),
                                    {Last, St1} = emit_interactive_ast(lists:last(Exprs), St#{scope => In}),
                                    Codes = [emit_server_ast(E, JsxNodes, CompMap) || E <- Stmts] ++ [Last],
                                    {<<"begin ", (iolist_to_binary(lists:join(<<", ">>, Codes)))/binary, " end">>, St1#{scope => Scope}}
                            end;
                        _ ->
                            emit_reactive_binding(Ast, St)
                    end
            end
    end.

%% `case`/`if` that the server alone decides: the same `case` on the server, each branch with bindings of its own, and
%% what a branch reads is sent only to visitors who get that branch
emit_server_choice(Choice, Clauses, #{scope := Scope, guard := Guard, jsx_nodes := JsxNodes, comp_map := CompMap} = St) ->
    {Codes, St1} = lists:mapfoldl(
        fun({I, {clause, _, Pats, Guards, Body}}, Acc) ->
            Taken = lyn_flow:condition({branch, Choice, I}, Scope, Guard),
            {Code, Acc1} = emit_interactive_ast(wrap_block(Body), Acc#{
                guard => lyn_flow:both_hold(Guard, Taken),
                scope => lyn_flow:enter(Choice, I, Pats, Scope)
            }),
            When = case {Choice, Guards} of
                {_, []} -> <<>>;
                {{'if', _, _}, _} -> format_guards(Guards);
                _ -> <<" when ", (format_guards(Guards))/binary>>
            end,
            PatCode = iolist_to_binary(lists:join(<<", ">>, [format_ast(P) || P <- Pats])),
            {<<PatCode/binary, When/binary, " -> ", Code/binary>>, Acc1}
        end,
        St,
        lists:enumerate(Clauses)
    ),
    Branches = iolist_to_binary(lists:join(<<"; ">>, Codes)),
    Code = case Choice of
        {'case', _, Scrut, _} -> <<"(case ", (emit_server_ast(Scrut, JsxNodes, CompMap))/binary, " of ", Branches/binary, " end)">>;
        {'if', _, _} -> <<"(if ", Branches/binary, " end)">>
    end,
    {Code, St1#{guard => Guard, scope => Scope}}.

wrap_block([Single]) -> Single;
wrap_block(List) -> {block, 1, List}.

emit_reactive_binding(Ast, #{scope := Scope, ce_env := CeEnv, guard := Guard, jsx_nodes := JsxNodes, comp_map := CompMap} = St) ->
    lyn_flow:record_read(Ast, Scope, Guard),
    Js = lyn_client_emitter:emit_render(Ast, ce_env(Scope, CeEnv)),
    ServerVal = emit_server_child(Ast, JsxNodes, CompMap),
    case lyn_flow:is_markup(Ast, Scope) of
        true ->
            Bid = maps:get(block_idx, St),
            BidBin = integer_to_binary(Bid),
            Entry = <<BidBin/binary, ": (s, p) => (", Js/binary, ")">>,
            St1 = St#{block_idx => Bid + 1, blocks => [Entry | maps:get(blocks, St)]},
            {<<"lyn_component_context:reactive_block(LynPe, ", BidBin/binary, ", fun() -> ", ServerVal/binary, " end)">>, St1};
        false ->
            Tid = maps:get(text_idx, St),
            TidBin = integer_to_binary(Tid),
            Entry = <<TidBin/binary, ": (s, p) => (", Js/binary, ")">>,
            St1 = St#{text_idx => Tid + 1, texts => [Entry | maps:get(texts, St)]},
            {<<"lyn_component_context:reactive_text(LynPe, ", TidBin/binary, ", (", ServerVal/binary, "))">>, St1}
    end.

emit_interactive_jsx(#{line := Line} = El, St) ->
    {Code, St1} = interactive_jsx(El, St),
    {lyn_lines:at(Line, Code), St1}.

interactive_jsx(#{is_fragment := true, children := Children}, St) ->
    {ChCodes, St1} = emit_interactive_children(Children, St),
    {<<"lyn_html:fragment(lyn_html:each([", (iolist_to_binary(lists:join(<<", ">>, ChCodes)))/binary, "]))">>, St1};
interactive_jsx(#{is_component := true, tag := Tag, attrs := Attrs, children := Children} = El, #{scope := Scope, comp_map := CompMap, ce_env := CeEnv, guard := Guard, jsx_nodes := JsxNodes} = St) ->
    HasReactiveProp = lists:any(
        fun(#{name := N, kind := expr, value := #{ast := E}}) ->
            (not lyn_jsx_parser:is_event_attr(N)) andalso lyn_flow:is_browser(E, Scope);
           (_) -> false
        end,
        Attrs
    ),
    case HasReactiveProp of
        true ->
            %% Re-rendered by client blocks runtime when props change
            lyn_flow:record_read({atom, 1, placeholder_noop}, Scope, Guard),
            lists:foreach(
                fun(#{kind := expr, value := #{ast := E}}) -> lyn_flow:record_read(E, Scope, Guard);
                   (_) -> ok
                end,
                Attrs
            ),
            Bid = maps:get(block_idx, St),
            BidBin = integer_to_binary(Bid),
            Js = lyn_client_emitter:emit_render(El, ce_env(Scope, CeEnv)),
            ServerVal = emit_static_jsx(El, JsxNodes, CompMap),
            Entry = <<BidBin/binary, ": (s, p) => (", Js/binary, ")">>,
            St1 = St#{block_idx => Bid + 1, blocks => [Entry | maps:get(blocks, St)]},
            {<<"lyn_component_context:reactive_block(LynPe, ", BidBin/binary, ", fun() -> ", ServerVal/binary, " end)">>, St1};
        false ->
            %% Static prop component call (may pass handler props from parent!)
            Fqn = maps:get(Tag, CompMap, Tag),
            {PropPairs, St1} = lists:foldl(
                fun(#{name := <<"key">>}, Acc) -> Acc;
                   (#{name := <<"permission">>}, Acc) -> Acc;
                   (#{name := N, kind := bool}, {Ps, SAcc}) ->
                        {Ps ++ [<<(io_lib_bin(N))/binary, " => true">>], SAcc};
                   (#{name := N, kind := string, value := S}, {Ps, SAcc}) ->
                        {Ps ++ [<<(io_lib_bin(N))/binary, " => ", (io_lib_bin(S))/binary>>], SAcc};
                   (#{name := N, kind := expr, value := #{ast := E}}, {Ps, SAcc}) ->
                        case lyn_jsx_parser:is_event_attr(N) of
                            true ->
                                Hid = maps:get(handler_idx, SAcc),
                                HidBin = integer_to_binary(Hid),
                                lyn_flow:record_read(E, Scope, Guard),
                                HJs = lyn_client_emitter:emit_handler(E, ce_env(Scope, CeEnv), #{}),
                                HEntry = <<(lyn_json:encode(HidBin))/binary, ": ", HJs/binary>>,
                                SAcc1 = SAcc#{handler_idx => Hid + 1, handlers => [HEntry | maps:get(handlers, SAcc)]},
                                {Ps ++ [<<(io_lib_bin(N))/binary, " => lyn_component_context:handler(LynPe, ", (io_lib_bin(HidBin))/binary, ")">>], SAcc1};
                            false ->
                                ValCode = emit_server_ast(E, JsxNodes, CompMap),
                                {Ps ++ [<<(io_lib_bin(N))/binary, " => ", ValCode/binary>>], SAcc}
                        end
                end,
                {[], St},
                Attrs
            ),
            {ChCodes, St2} = emit_interactive_children(Children, St1),
            AllProps = case ChCodes of
                [] -> PropPairs;
                _ -> PropPairs ++ [<<"<<\"children\">> => lyn_html:fragment(lyn_html:each([", (iolist_to_binary(lists:join(<<", ">>, ChCodes)))/binary, "]))">>]
            end,
            CallCode = <<"lyn_component_registry:render(", (io_lib_bin(Fqn))/binary, ", #{", (iolist_to_binary(lists:join(<<", ">>, AllProps)))/binary, "})">>,
            {CallCode, St2}
    end;
interactive_jsx(#{tag := Tag, attrs := Attrs, children := Children}, #{scope := Scope, ce_env := CeEnv, jsx_nodes := JsxNodes, comp_map := CompMap, guard := OuterGuard} = St0) ->
    PermAttr = find_attr(<<"permission">>, Attrs),
    NonPermAttrs = [A || #{name := N} = A <- Attrs, N =/= <<"permission">>],
    InnerGuard = case PermAttr of
        none -> OuterGuard;
        #{kind := string, value := S} ->
            lyn_flow:both_hold(OuterGuard, lyn_flow:permission_condition({bin, 1, [{bin_element, 1, {string, 1, binary_to_list(S)}, default, default}]}, Scope, OuterGuard));
        #{kind := expr, value := #{ast := E}} ->
            lyn_flow:both_hold(OuterGuard, lyn_flow:permission_condition(E, Scope, OuterGuard))
    end,
    St = St0#{guard => InnerGuard},
    EventAttrs = [A || #{name := N, kind := expr} = A <- NonPermAttrs, lyn_jsx_parser:is_event_attr(N)],
    ReactiveAttrs = [
        A || #{name := N, kind := expr, value := #{ast := E}} = A <- NonPermAttrs,
             (not lyn_jsx_parser:is_event_attr(N)),
             lyn_flow:is_browser(E, Scope)
    ],
    NeedsElId = (EventAttrs =/= []) orelse (ReactiveAttrs =/= []),
    {ElId, St1} = case NeedsElId of
        true ->
            Id = maps:get(el_idx, St),
            {Id, St#{el_idx => Id + 1}};
        false ->
            {undefined, St}
    end,
    Locals = maps:get(locals, Scope, #{}),
    States = maps:get(states, Scope, #{}),
    Hoisted = maps:get(hoisted, Scope, #{}),
    {ForwardedHandlers, St2} = lists:foldl(
        fun(#{name := N, value := #{ast := E}}, {FwdAcc, Acc}) ->
            Ev = lyn_jsx_parser:event_name(N),
            case E of
                {var, _, V} when V =/= '_' ->
                    VB = atom_to_binary(V, utf8),
                    case maps:is_key(VB, Locals) andalso (not maps:is_key(VB, States)) andalso (not maps:is_key(VB, Hoisted)) of
                        true ->
                            {FwdAcc ++ [{VB, Ev}], Acc};
                        false ->
                            lyn_flow:record_read(E, Scope, InnerGuard),
                            HJs = lyn_client_emitter:emit_handler(E, ce_env(Scope, CeEnv), #{returns => (Ev =:= <<"mount">>)}),
                            EvEntry = <<"{el: ", (integer_to_binary(ElId))/binary, ", event: ", (lyn_json:encode(Ev))/binary, ", fn: ", HJs/binary, "}">>,
                            {FwdAcc, Acc#{events => [EvEntry | maps:get(events, Acc)]}}
                    end;
                _ ->
                    lyn_flow:record_read(E, Scope, InnerGuard),
                    HJs = lyn_client_emitter:emit_handler(E, ce_env(Scope, CeEnv), #{returns => (Ev =:= <<"mount">>)}),
                    EvEntry = <<"{el: ", (integer_to_binary(ElId))/binary, ", event: ", (lyn_json:encode(Ev))/binary, ", fn: ", HJs/binary, "}">>,
                    {FwdAcc, Acc#{events => [EvEntry | maps:get(events, Acc)]}}
            end
        end,
        {[], St1},
        EventAttrs
    ),
    St3 = lists:foldl(
        fun(#{name := N, value := #{ast := E}}, Acc) ->
            lyn_flow:record_read(E, Scope, InnerGuard),
            AJs = lyn_client_emitter:emit_render(E, ce_env(Scope, CeEnv)),
            AEntry = <<"{el: ", (integer_to_binary(ElId))/binary, ", attr: ", (lyn_json:encode(N))/binary, ", fn: (s, p) => (", AJs/binary, ")}">>,
            Acc#{attrs => [AEntry | maps:get(attrs, Acc)]}
        end,
        St2,
        ReactiveAttrs
    ),
    ServerAttrs0 = lists:filtermap(
        fun(#{name := N, kind := expr}) ->
                case lyn_jsx_parser:is_event_attr(N) of
                    true -> false;
                    false ->
                        %% handled below
                        false
                end;
           (_) -> false
        end,
        []
    ),
    _ = ServerAttrs0,
    ServerAttrs1 = lists:filtermap(
        fun(#{name := N, kind := bool}) ->
                {true, <<"{", (io_lib_bin(N))/binary, ", true}">>};
           (#{name := N, kind := string, value := S}) ->
                {true, <<"{", (io_lib_bin(N))/binary, ", ", (io_lib_bin(S))/binary, "}">>};
           (#{name := N, kind := expr, value := #{ast := E}}) ->
                case lyn_jsx_parser:is_event_attr(N) of
                    true -> false;
                    false ->
                        ValCode = emit_server_ast(E, JsxNodes, CompMap),
                        {true, <<"{", (io_lib_bin(N))/binary, ", ", ValCode/binary, "}">>}
                end
        end,
        NonPermAttrs
    ),
    ServerAttrs2 = case ElId =/= undefined andalso (length(EventAttrs) > length(ForwardedHandlers) orelse ReactiveAttrs =/= []) of
        true -> ServerAttrs1 ++ [<<"{<<\"data-pe-e\">>, lyn_component_context:mark(LynPe, ", (io_lib_bin(integer_to_binary(ElId)))/binary, ")}">>];
        false -> ServerAttrs1
    end,
    ServerAttrs3 = case ForwardedHandlers of
        [] -> ServerAttrs2;
        _ ->
            FwdItems = [<<"{", V/binary, ", ", (io_lib_bin(Ev))/binary, "}">> || {V, Ev} <- ForwardedHandlers],
            ServerAttrs2 ++ [<<"{<<\"data-pe-h\">>, lyn_component_context:mark(LynPe, lyn_html:handler_attr([", (iolist_to_binary(lists:join(<<", ">>, FwdItems)))/binary, "]))}">>]
    end,
    {ChildCodes, St4} = emit_interactive_children(Children, St3),
    ElCode = <<"lyn_html:element(", (io_lib_bin(Tag))/binary, ", [", (iolist_to_binary(lists:join(<<", ">>, ServerAttrs3)))/binary, "], lyn_html:each([", (iolist_to_binary(lists:join(<<", ">>, ChildCodes)))/binary, "]))">>,
    Wrapped = wrap_server_permission(PermAttr, ElCode, JsxNodes, CompMap),
    {Wrapped, St4#{guard => OuterGuard}}.

emit_interactive_children(Children, St) ->
    lists:mapfoldl(
        fun(#{type := text, value := V}, Acc) ->
                {io_lib_bin(V), Acc};
           (#{type := element} = El, Acc) ->
                emit_interactive_jsx(El, Acc);
           (#{type := expr, ast := Ast}, Acc) ->
                emit_interactive_ast(Ast, Acc)
        end,
        St,
        Children
    ).

find_attr(_Name, []) -> none;
find_attr(Name, [#{name := Name} = A | _]) -> A;
find_attr(Name, [_ | Rest]) -> find_attr(Name, Rest).

wrap_server_permission(none, Code, _Jsx, _Comp) ->
    Code;
wrap_server_permission(#{kind := string, value := S}, Code, _Jsx, _Comp) ->
    <<"(case lyn_permissions:allowed(", (io_lib_bin(S))/binary, ") of true -> ", Code/binary, "; false -> <<>> end)">>;
wrap_server_permission(#{kind := expr, value := #{ast := E}}, Code, JsxNodes, CompMap) ->
    PCode = emit_server_ast(E, JsxNodes, CompMap),
    <<"(case lyn_permissions:allowed(", PCode/binary, ") of true -> ", Code/binary, "; false -> <<>> end)">>.

%% Compile a non-component server function (RPC / route / helper)
compile_server_fn(Name, NameBin, Arity, Clauses, Ann, Line, Fqn, JsxNodes, CompMap) ->
    ClauseCodes = lists:map(
        fun({clause, _, Params, Guards, Body}) ->
            PCode = iolist_to_binary(lists:join(<<", ">>, [format_ast(P) || P <- Params])),
            GCode = case Guards of
                [] -> <<>>;
                _ -> <<" when ", (format_guards(Guards))/binary>>
            end,
            BCode = iolist_to_binary(lists:join(<<",\n    ">>, [emit_server_ast(E, JsxNodes, CompMap) || E <- Body])),
            <<NameBin/binary, "(", PCode/binary, ")", GCode/binary, " ->\n    ", BCode/binary>>
        end,
        Clauses
    ),
    Erl = <<(iolist_to_binary(lists:join(<<";\n">>, ClauseCodes)))/binary, ".">>,
    [{clause, _, FirstParams, FirstGuards, _} | _] = Clauses,
    ParamNames = [case P of {var, _, V} -> atom_to_binary(V, utf8); _ -> <<"arg">> end || P <- FirstParams],
    Meta = #{
        name => NameBin,
        fun_atom => Name,
        arity => Arity,
        params => ParamNames,
        param_types => [guard_type(P, FirstGuards) || P <- FirstParams],
        fqn => Fqn,
        line => Line,
        rpc => maps:get(rpc, Ann, false),
        route => maps:get(route, Ann, undefined),
        admin => maps:get(admin, Ann, undefined),
        permission => maps:get(permission, Ann, []),
        auth => maps:get(auth, Ann, undefined),
        rate_limit => maps:get(rate_limit, Ann, undefined),
        middleware => maps:get(middleware, Ann, []),
        service => maps:get(service, Ann, undefined)
    },
    #{
        kind => function,
        name => Name,
        arity => Arity,
        erl => Erl,
        js => <<>>,
        debug_js => <<>>,
        rpc_calls => [],
        meta => Meta
    }.

%% What the first clause's guard says a parameter is (`when is_integer(N)`): for the Admin Console's forms and
%% Studio's signatures. `mixed` when nothing says.
guard_type({var, _, V}, Guards) ->
    Tests = [T || {call, _, {atom, _, T}, [{var, _, V2}]} <- lists:append(Guards), V2 =:= V],
    case Tests of
        [T | _] ->
            case T of
                is_integer -> <<"int">>;
                is_float -> <<"float">>;
                is_number -> <<"float">>;
                is_boolean -> <<"bool">>;
                is_binary -> <<"string">>;
                is_list -> <<"array">>;
                is_map -> <<"array">>;
                _ -> <<"mixed">>
            end;
        [] -> <<"mixed">>
    end;
guard_type(_, _) -> <<"mixed">>.

%% Emit pure server-side Erlang code for an AST node (substituting `'__lyn_jsx_N__'` atoms!)
emit_server_ast(Ast, JsxNodes, CompMap) ->
    format_ast(lyn_lines:mark(transform_server_ast(Ast, JsxNodes, CompMap))).

transform_server_ast({bin_element, L, {string, L2, S}, default, default}, _JsxNodes, _CompMap) ->
    HasUnicode = lists:any(fun(C) -> C > 255 end, S),
    case HasUnicode of
        true -> {bin_element, L, {string, L2, S}, default, [utf8]};
        false -> {bin_element, L, {string, L2, S}, default, default}
    end;
transform_server_ast({atom, Line, _} = AtomAst, JsxNodes, CompMap) ->
    case lyn_flow:jsx_id(AtomAst) of
        {ok, Id} ->
            El = maps:get(Id, JsxNodes),
            Code = emit_static_jsx(El, JsxNodes, CompMap),
            lyn_lines:settle(lyn_token_rewrite:parse_expr(Code, <<"<jsx>">>, Line), maps:get(line, El));
        none ->
            AtomAst
    end;
transform_server_ast({call, _L, {atom, _, lyn_set_state}, [_Var, ValAst]}, JsxNodes, CompMap) ->
    %% On SSR server side, handler bodies aren't executed during render; evaluate RHS harmlessly if ever called
    transform_server_ast(ValAst, JsxNodes, CompMap);
transform_server_ast({call, _L, {atom, _, set}, [_Var, ValAst]}, JsxNodes, CompMap) ->
    transform_server_ast(ValAst, JsxNodes, CompMap);
transform_server_ast({call, _L, {atom, _, state}, [InitAst]}, JsxNodes, CompMap) ->
    transform_server_ast(InitAst, JsxNodes, CompMap);
transform_server_ast({call, L, {atom, _, classes}, [Arg]}, JsxNodes, CompMap) ->
    {call, L, {remote, L, {atom, L, lyn_html}, {atom, L, classes}}, [transform_server_ast(Arg, JsxNodes, CompMap)]};
transform_server_ast({call, L, {atom, _, can}, Args}, JsxNodes, CompMap) ->
    {call, L, {remote, L, {atom, L, lyn_permissions}, {atom, L, allowed}}, [transform_server_ast(A, JsxNodes, CompMap) || A <- Args]};
transform_server_ast({call, L, {atom, _, is_allowed}, Args}, JsxNodes, CompMap) ->
    {call, L, {remote, L, {atom, L, lyn_permissions}, {atom, L, allowed}}, [transform_server_ast(A, JsxNodes, CompMap) || A <- Args]};
transform_server_ast({call, L, {atom, _, z_index}, Args}, JsxNodes, CompMap) ->
    {call, L, {remote, L, {atom, L, lyn_ui}, {atom, L, z_index}}, [transform_server_ast(A, JsxNodes, CompMap) || A <- Args]};
transform_server_ast({call, L, {atom, _, z_index_next}, Args}, JsxNodes, CompMap) ->
    {call, L, {remote, L, {atom, L, lyn_ui}, {atom, L, z_index_next}}, [transform_server_ast(A, JsxNodes, CompMap) || A <- Args]};
transform_server_ast({call, L, {atom, _, z_index_release}, Args}, JsxNodes, CompMap) ->
    {call, L, {remote, L, {atom, L, lyn_ui}, {atom, L, z_index_release}}, [transform_server_ast(A, JsxNodes, CompMap) || A <- Args]};
transform_server_ast({call, L, {atom, _, raw}, [Arg]}, JsxNodes, CompMap) ->
    {call, L, {remote, L, {atom, L, lyn_raw_html}, {atom, L, new}}, [transform_server_ast(Arg, JsxNodes, CompMap)]};
transform_server_ast({call, L, {atom, _, navigate}, [Arg]}, JsxNodes, CompMap) ->
    {call, L, {remote, L, {atom, L, lyn_page}, {atom, L, redirect}}, [transform_server_ast(Arg, JsxNodes, CompMap)]};
transform_server_ast({call, L, {atom, _, e_value}, [Arg]}, JsxNodes, CompMap) ->
    {call, L, {remote, L, {atom, L, lyn}, {atom, L, e_value}}, [transform_server_ast(Arg, JsxNodes, CompMap)]};
transform_server_ast({call, L, {atom, _, e_checked}, [Arg]}, JsxNodes, CompMap) ->
    {call, L, {remote, L, {atom, L, lyn}, {atom, L, e_checked}}, [transform_server_ast(Arg, JsxNodes, CompMap)]};
transform_server_ast({call, L, {atom, _, e_key}, [Arg]}, JsxNodes, CompMap) ->
    {call, L, {remote, L, {atom, L, lyn}, {atom, L, e_key}}, [transform_server_ast(Arg, JsxNodes, CompMap)]};
transform_server_ast({call, L, {atom, _, e_prevent}, [Arg]}, JsxNodes, CompMap) ->
    {call, L, {remote, L, {atom, L, lyn}, {atom, L, e_prevent}}, [transform_server_ast(Arg, JsxNodes, CompMap)]};
transform_server_ast({call, L, {atom, _, e_stop}, [Arg]}, JsxNodes, CompMap) ->
    {call, L, {remote, L, {atom, L, lyn}, {atom, L, e_stop}}, [transform_server_ast(Arg, JsxNodes, CompMap)]};
transform_server_ast({call, L, {atom, _, Fn}, Args}, JsxNodes, CompMap) when is_atom(Fn) ->
    %% Lyn's own functions go without a module name on the server as in the browser
    Callee = case lyn_check:own_function(Fn, length(Args), maps:get(functions, CompMap, [])) of
        {ok, Mod} -> {remote, L, {atom, L, Mod}, {atom, L, Fn}};
        false -> {atom, L, Fn}
    end,
    {call, L, Callee, [transform_server_ast(A, JsxNodes, CompMap) || A <- Args]};
transform_server_ast(Tuple, JsxNodes, CompMap) when is_tuple(Tuple) ->
    list_to_tuple([transform_server_ast(E, JsxNodes, CompMap) || E <- tuple_to_list(Tuple)]);
transform_server_ast(List, JsxNodes, CompMap) when is_list(List) ->
    [transform_server_ast(E, JsxNodes, CompMap) || E <- List];
transform_server_ast(Other, _JsxNodes, _CompMap) ->
    Other.

emit_static_jsx(#{line := Line} = El, JsxNodes, CompMap) ->
    lyn_lines:at(Line, static_jsx(El, JsxNodes, CompMap)).

static_jsx(#{is_fragment := true, children := Children}, JsxNodes, CompMap) ->
    ChCodes = [emit_static_child(C, JsxNodes, CompMap) || C <- Children],
    <<"lyn_html:fragment(lyn_html:each([", (iolist_to_binary(lists:join(<<", ">>, ChCodes)))/binary, "]))">>;
static_jsx(#{is_component := true, tag := Tag, attrs := Attrs, children := Children}, JsxNodes, CompMap) ->
    Fqn = maps:get(Tag, CompMap, Tag),
    PermAttr = find_attr(<<"permission">>, Attrs),
    PropPairs = lists:filtermap(
        fun(#{name := <<"key">>}) -> false;
           (#{name := <<"permission">>}) -> false;
           (#{name := N, kind := bool}) -> {true, <<(io_lib_bin(N))/binary, " => true">>};
           (#{name := N, kind := string, value := S}) -> {true, <<(io_lib_bin(N))/binary, " => ", (io_lib_bin(S))/binary>>};
           (#{name := N, kind := expr, value := #{ast := E}}) ->
                case lyn_jsx_parser:is_event_attr(N) of
                    true -> false;
                    false -> {true, <<(io_lib_bin(N))/binary, " => ", (emit_server_ast(E, JsxNodes, CompMap))/binary>>}
                end
        end,
        Attrs
    ),
    ChCodes = [emit_static_child(C, JsxNodes, CompMap) || C <- Children],
    AllProps = case ChCodes of
        [] -> PropPairs;
        _ -> PropPairs ++ [<<"<<\"children\">> => lyn_html:fragment(lyn_html:each([", (iolist_to_binary(lists:join(<<", ">>, ChCodes)))/binary, "]))">>]
    end,
    Call = <<"lyn_component_registry:render(", (io_lib_bin(Fqn))/binary, ", #{", (iolist_to_binary(lists:join(<<", ">>, AllProps)))/binary, "})">>,
    wrap_server_permission(PermAttr, Call, JsxNodes, CompMap);
static_jsx(#{tag := Tag, attrs := Attrs, children := Children}, JsxNodes, CompMap) ->
    PermAttr = find_attr(<<"permission">>, Attrs),
    AttrTuples = lists:filtermap(
        fun(#{name := <<"permission">>}) -> false;
           (#{name := N, kind := bool}) -> {true, <<"{", (io_lib_bin(N))/binary, ", true}">>};
           (#{name := N, kind := string, value := S}) -> {true, <<"{", (io_lib_bin(N))/binary, ", ", (io_lib_bin(S))/binary, "}">>};
           (#{name := N, kind := expr, value := #{ast := E}}) ->
                case lyn_jsx_parser:is_event_attr(N) of
                    true -> false;
                    false -> {true, <<"{", (io_lib_bin(N))/binary, ", ", (emit_server_ast(E, JsxNodes, CompMap))/binary, "}">>}
                end
        end,
        Attrs
    ),
    ChCodes = [emit_static_child(C, JsxNodes, CompMap) || C <- Children],
    El = <<"lyn_html:element(", (io_lib_bin(Tag))/binary, ", [", (iolist_to_binary(lists:join(<<", ">>, AttrTuples)))/binary, "], lyn_html:each([", (iolist_to_binary(lists:join(<<", ">>, ChCodes)))/binary, "]))">>,
    wrap_server_permission(PermAttr, El, JsxNodes, CompMap).

emit_static_child(#{type := text, value := V}, _JsxNodes, _CompMap) ->
    io_lib_bin(V);
emit_static_child(#{type := element} = El, JsxNodes, CompMap) ->
    emit_static_jsx(El, JsxNodes, CompMap);
emit_static_child(#{type := expr, ast := Ast}, JsxNodes, CompMap) ->
    emit_server_child(Ast, JsxNodes, CompMap).

%% An expression between tags. A list written there is drawn item by item (see lyn_html:each/1).
emit_server_child(Ast, JsxNodes, CompMap) ->
    emit_server_ast(drawn(Ast), JsxNodes, CompMap).

drawn({lc, L, _, _} = List) -> each(L, List);
drawn({cons, L, _, _} = List) -> each(L, List);
drawn({block, L, Body}) -> {block, L, drawn_last(Body)};
drawn({'case', L, Of, Clauses}) -> {'case', L, Of, [drawn_clause(C) || C <- Clauses]};
drawn({'if', L, Clauses}) -> {'if', L, [drawn_clause(C) || C <- Clauses]};
drawn(Ast) -> Ast.

drawn_clause({clause, L, Ps, Gs, Body}) -> {clause, L, Ps, Gs, drawn_last(Body)}.

drawn_last(Body) -> lists:droplast(Body) ++ [drawn(lists:last(Body))].

each(L, List) -> {call, L, {remote, L, {atom, L, lyn_html}, {atom, L, each}}, [List]}.

emit_props_wrapper(Name, 0, _Params) ->
    NB = atom_to_binary(Name, utf8),
    <<"'__lyn_render_", NB/binary, "'(_Props) -> ", NB/binary, "().">>;
emit_props_wrapper(Name, 1, [Param]) ->
    NB = atom_to_binary(Name, utf8),
    case Param of
        {var, _, V} when V =/= '_' ->
            VB = atom_to_binary(V, utf8),
            Key = lyn_client_emitter:state_slot(VB),
            <<"'__lyn_render_", NB/binary, "'(Props) when is_map(Props) -> ",
              "case maps:find(", (io_lib_bin(Key))/binary, ", Props) of ",
              "{ok, V} -> ", NB/binary, "(V); ",
              "error -> ", NB/binary, "(Props) end.">>;
        _ ->
            <<"'__lyn_render_", NB/binary, "'(Props) -> ", NB/binary, "(Props).">>
    end;
emit_props_wrapper(Name, _Arity, Params) ->
    NB = atom_to_binary(Name, utf8),
    Args = lists:map(
        fun({var, _, V}) when V =/= '_' ->
            Key = lyn_client_emitter:state_slot(atom_to_binary(V, utf8)),
            <<"maps:get(", (io_lib_bin(Key))/binary, ", Props, undefined)">>;
           (_) -> <<"undefined">>
        end,
        Params
    ),
    <<"'__lyn_render_", NB/binary, "'(Props) -> ", NB/binary, "(", (iolist_to_binary(lists:join(<<", ">>, Args)))/binary, ").">>.

emit_erlang_module(ModName, PreambleForms, CompiledFns, Meta) ->
    Exports = lists:flatmap(
        fun(#{kind := component, name := N, arity := A}) ->
                RName = binary_to_atom(<<"__lyn_render_", (atom_to_binary(N, utf8))/binary>>, utf8),
                [{N, A}, {RName, 1}];
           (#{kind := function, name := N, arity := A}) ->
                [{N, A}]
        end,
        CompiledFns
    ) ++ [{'__lyn_meta__', 0}],
    UniqueExports = lists:usort(Exports),
    ExpStr = iolist_to_binary(lists:join(<<", ">>, [
        io_lib:format("~p/~p", [N, A]) || {N, A} <- UniqueExports
    ])),
    PreambleCode = iolist_to_binary([
        <<(unicode:characters_to_binary(erl_pp:form(F)))/binary, "\n">> || F <- PreambleForms
    ]),
    FnsCode = iolist_to_binary(lists:join(<<"\n\n">>, [maps:get(erl, F) || F <- CompiledFns])),
    MetaErl = unicode:characters_to_binary(io_lib:format("'__lyn_meta__'() ->\n    ~p.\n", [Meta])),
    iolist_to_binary([
        <<"-module(">>, atom_to_binary(ModName, utf8), <<").\n">>,
        <<"-compile([nowarn_unused_vars, nowarn_unused_function, nowarn_shadow_vars]).\n">>,
        <<"-export([">>, ExpStr, <<"]).\n\n">>,
        PreambleCode,
        FnsCode, <<"\n\n">>,
        MetaErl
    ]).

derive_module_name(Root, File) ->
    Rel0 = case string:prefix(File, Root) of
        nomatch -> File;
        R -> string:trim(R, leading, "/")
    end,
    %% (card.lyne and card.lerl have one name: functions keep theirs when a file is renamed, and both together are an error)
    NoExt = lyn_source_file:path(Rel0),
    Clean = re:replace(string:lowercase(NoExt), <<"[^a-z0-9]+">>, <<"_">>, [global, {return, binary}]),
    Trimmed = string:trim(Clean, both, "_"),
    Safe = case Trimmed of <<>> -> <<"page">>; _ -> Trimmed end,
    binary_to_atom(<<"lyne_", Safe/binary>>, utf8).

format_ast(Ast) ->
    unicode:characters_to_binary(erl_pp:expr(Ast)).

format_guards(Guards) ->
    iolist_to_binary(lists:join(<<"; ">>, [
        iolist_to_binary(lists:join(<<", ">>, [format_ast(G) || G <- Ands]))
        || Ands <- Guards
    ])).

%% (the source of the module is UTF-8). Bytes past ASCII are written as numbers: `~p` writes those of "é" as the text "Ã©",
%% and as text they would be encoded once more.
io_lib_bin(Term) when is_binary(Term) ->
    case << <<B>> || <<B>> <= Term, B > 126 >> of
        <<>> -> unicode:characters_to_binary(io_lib:format("~p", [Term]));
        _ -> iolist_to_binary([<<"<<">>, lists:join($,, [integer_to_list(B) || <<B>> <= Term]), <<">>">>])
    end;
io_lib_bin(Term) ->
    unicode:characters_to_binary(io_lib:format("~p", [Term])).

to_pascal(Bin) ->
    Parts = binary:split(Bin, <<"_">>, [global, trim_all]),
    iolist_to_binary([cap(P) || P <- Parts]).

cap(<<C, Rest/binary>>) when C >= $a, C =< $z -> <<(C - 32), Rest/binary>>;
cap(B) -> B.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).
