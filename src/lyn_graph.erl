-module(lyn_graph).

%% The component graph Lyn Studio draws (`GET /_lyn/studio/api/graph`): every component of the project with its props,
%% the components it renders (and the props it passes them), the pages and their layouts, and the contexts each
%% component reads or writes (`Cart = context(<<"cart">>, #{})` in a component, `lyn:provide/2` and `lyn:context/2` in
%% server code).
%%
%% Built from the compiler's own reading of each .lyne file (lyn_file_compiler:parse_source/2: the JSX trees, the
%% functions and which of them are components), the router's pages and layouts (lyn_router), and the analysis that
%% makes a component's state (lyn_flow:analyze_component/5) for its contexts. A file that doesn't parse is listed in
%% `problems` and the rest is still drawn. The shape is the same in every Lyn port; the view is studio-graph.js.

-include("lyn.hrl").

-export([build/1]).

build(#lyn_config{} = Cfg) ->
    Root = filename:absname(unicode:characters_to_list(Cfg#lyn_config.root)),
    Display = fun(F) -> display(F, Root) end,
    {Parsed, Problems0} = lists:foldl(
        fun(F, {Ok, Bad}) ->
            case parse(F, Cfg) of
                {ok, P} -> {[P | Ok], Bad};
                {error, Line, Message} -> {Ok, [#{<<"file">> => Display(F), <<"line">> => Line, <<"message">> => Message} | Bad]}
            end
        end, {[], []}, lyn_project:find_lyne_files(Cfg)),
    Files = lists:reverse(Parsed),
    {Pages, LayoutsOf, Layouts} = routes(Files, Cfg),
    %% Tag names of each file's components: `card`, `Card` and `mod:card` (as lyn_check finds them)
    Names = [{F, names(P)} || #{file := F} = P <- Files],
    ComponentFqns = lists:usort([Fqn || {_, Ns} <- Names, {_, Fqn} <- Ns]),
    Ctx0 = #{},
    {Components, Ctx1, Problems1} = lists:foldl(
        fun(P, {Cs, Ctx, Ps}) ->
            {More, Ctx2, Ps2} = file_components(P, Names, ComponentFqns, Pages, LayoutsOf, Layouts, Display, Ctx),
            {Cs ++ More, Ctx2, Ps ++ Ps2}
        end, {[], Ctx0, []}, Files),
    Ctx3 = bootstrap(Cfg, Display, Ctx1),
    Sorted = lists:sort(fun(A, B) ->
        {maps:get(<<"file">>, A), maps:get(<<"line">>, A)} =< {maps:get(<<"file">>, B), maps:get(<<"line">>, B)}
    end, Components),
    #{
        <<"components">> => Sorted,
        <<"contexts">> => [maps:get(Id, Ctx3) || Id <- lists:sort(maps:keys(Ctx3))],
        <<"problems">> => lists:reverse(Problems0) ++ Problems1
    }.

parse(F, Cfg) ->
    try
        {ok, Source} = file:read_file(F),
        {ok, lyn_file_compiler:parse_source(Source, #{file => F, root => Cfg#lyn_config.root})}
    catch
        throw:{lyn_compile_error, Err} ->
            [#{line := L, message := M} | _] = lyn_compile_error:all(Err),
            {error, L, M};
        error:{badmatch, {error, Why}} ->
            {error, 0, iolist_to_binary(io_lib:format("Cannot read the file: ~p", [Why]))};
        Class:Reason ->
            {error, 0, iolist_to_binary(io_lib:format("~p:~0p", [Class, Reason]))}
    end.

display(File, Root) ->
    F = unicode:characters_to_list(File),
    case string:prefix(F, Root ++ "/") of
        nomatch -> unicode:characters_to_binary(F);
        Rel -> unicode:characters_to_binary(Rel)
    end.

%% ---------------------------------------------------------------------------------------------
%% Pages and layouts, as the router finds them

routes(Files, Cfg) ->
    %% The router needs only each file's components and what they are marked as
    Compiled = [#{file => F, module => Mod, meta => #{components => [meta(Fn, P) || Fn <- Fns, is_component(Fn, P)], endpoints => []}}
        || #{file := F, module := Mod, functions := Fns} = P <- Files],
    try
        Router = lyn_router:build(Compiled, lyn_config:resolve_path(Cfg, Cfg#lyn_config.pages)),
        Found = lyn_router:all_pages(Router),
        NotFound = case lyn_router:not_found(Router) of
            undefined -> [];
            NF -> [{NF, <<"/*">>}]
        end,
        All = [{P, maps:get(pattern, P)} || P <- Found] ++ NotFound,
        lists:foldl(
            fun({Route, Path}, {Ps, Ls, Lset}) ->
                #{fqn := Fqn} = Route,
                %% The layouts around it, outermost first, as the renderer wraps them (none around the 404 page)
                Around = [maps:get(fqn, L) || L <- lyn_router:layouts_for(Route, Router)],
                case maps:is_key(Fqn, Ps) of
                    true -> {Ps, Ls, Lset ++ Around};
                    false -> {Ps#{Fqn => Path}, Ls#{Fqn => Around}, Lset ++ Around}
                end
            end, {#{}, #{}, []}, All)
    of
        {Pages, LayoutsOf, Used} ->
            Marked = [Fqn || #{functions := Fns} = P <- Files, #{annotations := #{layout := true}} = Fn <- Fns, Fqn <- [fqn(Fn, P)]],
            {Pages, LayoutsOf, sets:from_list(Used ++ Marked)}
    catch _:_ ->
        %% a broken route table still leaves the components to draw
        {#{}, #{}, sets:new()}
    end.

meta(#{name_bin := N, line := L, annotations := Ann} = Fn, P) ->
    #{name => N, fqn => fqn(Fn, P), line => L, page => maps:get(page, Ann, undefined),
      layout => maps:get(layout, Ann, false), not_found => maps:get(not_found, Ann, false)}.

fqn(#{name_bin := N}, #{module_bin := M}) -> <<M/binary, ":", N/binary>>.

%% A component is what the compiler counts as one (lyn_file_compiler:classify_functions)
is_component(#{name_bin := N}, #{comp_map := CompMap}) -> maps:is_key(N, CompMap).

names(#{functions := Fns} = P) ->
    lists:append([[{N, F}, {lyn_component_registry:to_pascal(N), F}, {F, F}] || #{name_bin := N} = Fn <- Fns, is_component(Fn, P), F <- [fqn(Fn, P)]]).

%% A tag resolves as `lyne check` resolves it: a component of the same file, else the one other file that has it
resolve(Tag, File, Names) ->
    {value, {_, Own}} = lists:keysearch(File, 1, Names),
    case lists:keyfind(Tag, 1, Own) of
        {_, Fqn} -> Fqn;
        false ->
            case lists:usort([Fqn || {F, Ns} <- Names, F =/= File, {T, Fqn} <- Ns, T =:= Tag]) of
                [Fqn] -> Fqn;
                _ -> null
            end
    end.

%% ---------------------------------------------------------------------------------------------
%% Each component: props, what it renders, its contexts

file_components(#{file := File, functions := Fns, jsx_nodes := Jsx, comp_map := CompMap, server_fns := ServerFns} = P,
                Names, ComponentFqns, Pages, LayoutsOf, Layouts, Display, Ctx0) ->
    lists:foldl(
        fun(#{name_bin := Name, line := Line, clauses := Clauses} = Fn, {Cs, Ctx, Ps}) ->
            Fqn = fqn(Fn, P),
            %% Contexts that server code gives (lyn:provide/2) or reads (lyn:context/2): any function can
            ServerUses = server_uses(Clauses, Jsx),
            CtxS = lists:foldl(fun({Key, Access}, C) -> use_context(Key, Fqn, Access, null, C) end, Ctx, ServerUses),
            case is_component(Fn, P) of
                false -> {Cs, CtxS, Ps};
                true ->
                    Renders = renders(Clauses, Jsx, File, Names, ComponentFqns, P),
                    {Uses, CtxC, Ps1} = component_contexts(Clauses, Jsx, ServerFns, CompMap, Fqn, Display(File), CtxS),
                    Server = [#{<<"id">> => <<"client:", K/binary>>, <<"key">> => K, <<"kind">> => <<"client">>, <<"access">> => A}
                        || {K, A} <- ServerUses, not lists:any(fun(#{<<"key">> := K2}) -> K2 =:= K end, Uses)],
                    C = #{
                        <<"id">> => Fqn,
                        <<"name">> => Name,
                        <<"file">> => Display(File),
                        <<"line">> => Line,
                        <<"kind">> => case maps:is_key(Fqn, Pages) of
                            true -> <<"page">>;
                            false -> case sets:is_element(Fqn, Layouts) of true -> <<"layout">>; false -> <<"component">> end
                        end,
                        <<"route">> => maps:get(Fqn, Pages, null),
                        <<"layouts">> => maps:get(Fqn, LayoutsOf, []),
                        <<"props">> => props(Clauses, Jsx),
                        <<"renders">> => Renders,
                        <<"contexts">> => Uses ++ Server
                    },
                    {Cs ++ [C], CtxC, Ps ++ Ps1}
            end
        end, {[], Ctx0, []}, Fns).

use_context(Key, Who, Access, Default, Ctx) ->
    Id = <<"client:", Key/binary>>,
    C0 = maps:get(Id, Ctx, #{<<"id">> => Id, <<"key">> => Key, <<"kind">> => <<"client">>, <<"default">> => null,
                             <<"readers">> => [], <<"writers">> => []}),
    C1 = case {Default, maps:get(<<"default">>, C0)} of
        {null, _} -> C0;
        {_, null} -> C0#{<<"default">> => Default};
        _ -> C0
    end,
    List = case Access of <<"write">> -> <<"writers">>; _ -> <<"readers">> end,
    Who0 = maps:get(List, C1),
    Ctx#{Id => C1#{List => case lists:member(Who, Who0) of true -> Who0; false -> Who0 ++ [Who] end}}.

%% `Cart = context(<<"cart">>, #{})`: the same analysis that makes the component's state. A handler or other code
%% that assigns the variable (`Cart := ...`, `set(Cart, ...)`) writes it.
component_contexts(Clauses, Jsx, ServerFns, CompMap, Fqn, File, Ctx0) ->
    try
        Found = lists:foldl(
            fun({clause, _, Ps, _, Body}, Acc) ->
                #{contexts := Cs} = lyn_flow:analyze_component(Body, lyn_flow:collect_vars(Ps), Jsx, ServerFns, CompMap),
                maps:merge(Cs, Acc)
            end, #{}, Clauses),
        Written = assigned(Clauses, Jsx),
        Sorted = lists:sort(fun({_, #{line := A}}, {_, #{line := B}}) -> line(A) =< line(B) end, maps:to_list(Found)),
        lists:foldl(
            fun({Var, #{key := Key, default := DefAst}}, {Uses, Ctx, Ps}) ->
                Access = case lists:member(Var, Written) of true -> <<"write">>; false -> <<"read">> end,
                Ctx1 = use_context(Key, Fqn, <<"read">>, text(DefAst), Ctx),
                Ctx2 = case Access of <<"write">> -> use_context(Key, Fqn, <<"write">>, null, Ctx1); _ -> Ctx1 end,
                U = #{<<"id">> => <<"client:", Key/binary>>, <<"key">> => Key, <<"kind">> => <<"client">>,
                      <<"access">> => Access, <<"variable">> => Var},
                {Uses ++ [U], Ctx2, Ps}
            end, {[], Ctx0, []}, Sorted)
    catch
        throw:{lyn_compile_error, Err} ->
            [#{line := L, message := M} | _] = lyn_compile_error:all(Err),
            {[], Ctx0, [#{<<"file">> => File, <<"line">> => L, <<"message">> => M}]};
        _:Reason ->
            {[], Ctx0, [#{<<"file">> => File, <<"line">> => 0, <<"message">> => iolist_to_binary(io_lib:format("~0p", [Reason]))}]}
    end.

%% Variables that code assigns: `Var := Expr` is `lyn_set_state(Var, Expr)` once read, and `set(Var, Expr)`
assigned(Clauses, Jsx) ->
    lists:usort(fold(fun
        ({call, _, {atom, _, F}, [{var, _, V}, _]}, Acc) when F =:= lyn_set_state; F =:= set -> [atom_to_binary(V, utf8) | Acc];
        (_, Acc) -> Acc
    end, [], Clauses, Jsx)).

%% `lyn:provide(<<"key">>, V)` gives a context its value on the server, `lyn:context(<<"key">>, D)` reads it
server_uses(Clauses, Jsx) ->
    lists:usort(fold(fun
        ({call, _, {remote, _, {atom, _, M}, {atom, _, F}}, [KeyAst | _]}, Acc) when M =:= lyn; M =:= lyn_context ->
            case {F, literal(KeyAst)} of
                {_, undefined} -> Acc;
                {provide, K} -> [{K, <<"write">>} | Acc];
                {context, K} -> [{K, <<"read">>} | Acc];
                {use_context, K} -> [{K, <<"read">>} | Acc];
                _ -> Acc
            end;
        (_, Acc) -> Acc
    end, [], Clauses, Jsx)).

%% What bootstrap.erl gives every request
bootstrap(#lyn_config{bootstrap = undefined}, _, Ctx) -> Ctx;
bootstrap(#lyn_config{bootstrap = Boot} = Cfg, Display, Ctx) ->
    Path = lyn_config:resolve_path(Cfg, Boot),
    case filelib:is_regular(Path) andalso epp:parse_file(unicode:characters_to_list(Path), []) of
        {ok, Forms} ->
            Uses = server_uses([C || {function, _, _, _, Cs} <- Forms, C <- Cs], #{}),
            lists:foldl(fun({K, A}, C) -> use_context(K, Display(Path), A, null, C) end, Ctx, Uses);
        _ -> Ctx
    end.

%% ---------------------------------------------------------------------------------------------
%% Renders: every component tag in the markup, nested ones (in `{...}` and attribute values) included, and calls of
%% components as functions (`{card(#{<<"title">> => T})}`, `{forum_ui:card(...)}`)

renders(Clauses, Jsx, File, Names, ComponentFqns, #{comp_map := CompMap}) ->
    Found = fold(fun
        (#{type := element, is_component := true, tag := Tag, attrs := Attrs, children := Kids} = El, Acc) ->
            Props = [N || #{name := N} <- Attrs, N =/= <<"key">>, N =/= <<"permission">>]
                ++ case Kids of [] -> []; _ -> [<<"children">>] end,
            [{maps:get(line, El, 0), #{<<"component">> => resolve(Tag, File, Names), <<"tag">> => Tag,
               <<"props">> => uniq(Props), <<"line">> => maps:get(line, El, 0)}} | Acc];
        ({call, L, {atom, _, F}, Args}, Acc) ->
            N = atom_to_binary(F, utf8),
            case maps:find(N, CompMap) of
                {ok, Fqn} when is_binary(Fqn) -> [call_render(N, Fqn, L, Args) | Acc];
                _ -> Acc
            end;
        ({call, L, {remote, _, {atom, _, M}, {atom, _, F}}, Args}, Acc) ->
            Fqn = <<(atom_to_binary(M, utf8))/binary, ":", (atom_to_binary(F, utf8))/binary>>,
            case lists:member(Fqn, ComponentFqns) of
                true -> [call_render(Fqn, Fqn, L, Args) | Acc];
                false -> Acc
            end;
        (_, Acc) -> Acc
    end, [], Clauses, Jsx),
    [R || {_, R} <- lists:keysort(1, lists:reverse(Found))].

call_render(Tag, Fqn, L, Args) ->
    Props = case Args of
        [{map, _, Assocs}] -> uniq([K || {_, _, KeyAst, _} <- Assocs, K <- [literal(KeyAst)], K =/= undefined]);
        _ -> []
    end,
    {line(L), #{<<"component">> => Fqn, <<"tag">> => Tag, <<"props">> => Props, <<"line">> => line(L)}}.

%% ---------------------------------------------------------------------------------------------
%% Props: a component gets its attributes as one map with binary keys
%%   comp(#{<<"tasks">> := Tasks})            required
%%   maps:get(<<"start">>, Props, 0)          not required, default 0
%%   maps:get(<<"title">>, Props), Props.title  required / read
%%   comp(Title, Count)                       one prop per argument, by name (title, count)

props([{clause, _, Params, _, _} | _] = Clauses, Jsx) ->
    {Head, MapVars} = head(Params),
    Body = case MapVars of
        [] -> [];
        _ -> lists:reverse(fold(fun(Node, Acc) -> body_prop(Node, MapVars, Acc) end, [], [B || {clause, _, _, _, B} <- Clauses], Jsx))
    end,
    merge_props(Head ++ Body);
props(_, _) -> [].

head([]) -> {[], []};
head([P]) -> one_param(P);
head(Ps) ->
    {[prop(lyn_client_emitter:state_slot(atom_to_binary(V, utf8)), true, null) || {var, _, V} <- Ps, V =/= '_'], []}.

one_param({var, _, '_'}) -> {[], []};
one_param({var, _, V}) -> {[], [V]};
one_param({map, _, Assocs}) ->
    {[prop(K, Exact, null) || {Op, _, KeyAst, _} <- Assocs, K <- [literal(KeyAst)], K =/= undefined, Exact <- [Op =:= map_field_exact]], []};
one_param({match, _, A, B}) ->
    {HA, VA} = one_param(A),
    {HB, VB} = one_param(B),
    {HA ++ HB, VA ++ VB};
one_param(_) -> {[], []}.

body_prop({call, _, {remote, _, {atom, _, maps}, {atom, _, get}}, [KeyAst, {var, _, V}]}, Vars, Acc) ->
    key_prop(KeyAst, V, Vars, true, null, Acc);
body_prop({call, _, {remote, _, {atom, _, maps}, {atom, _, get}}, [KeyAst, {var, _, V}, Default]}, Vars, Acc) ->
    key_prop(KeyAst, V, Vars, false, text(Default), Acc);
body_prop({call, _, {remote, _, {atom, _, maps}, {atom, _, F}}, [KeyAst, {var, _, V}]}, Vars, Acc) when F =:= find; F =:= is_key ->
    key_prop(KeyAst, V, Vars, false, null, Acc);
body_prop({call, _, {remote, _, {atom, _, lyn}, {atom, _, prop}}, [{var, _, V}, KeyAst]}, Vars, Acc) ->
    key_prop(KeyAst, V, Vars, false, null, Acc);
body_prop({match, _, {map, _, Assocs}, {var, _, V}}, Vars, Acc) ->
    lists:foldl(fun({Op, _, KeyAst, _}, A) -> key_prop(KeyAst, V, Vars, Op =:= map_field_exact, null, A) end, Acc, Assocs);
body_prop(_, _, Acc) -> Acc.

key_prop(KeyAst, V, Vars, Required, Default, Acc) ->
    case lists:member(V, Vars) andalso literal(KeyAst) of
        false -> Acc;
        undefined -> Acc;
        K -> [prop(K, Required, Default) | Acc]
    end.

prop(Name, Required, Default) ->
    #{<<"name">> => Name, <<"type">> => <<>>, <<"required">> => Required, <<"default">> => Default}.

%% One entry per name, in the order they first appear: required if any use needs it, the first default written
merge_props(List) ->
    {Order, ByName} = lists:foldl(
        fun(#{<<"name">> := N} = P, {O, M}) ->
            case maps:find(N, M) of
                error -> {O ++ [N], M#{N => P}};
                {ok, Q} ->
                    Req = maps:get(<<"required">>, Q) orelse maps:get(<<"required">>, P),
                    Def = case maps:get(<<"default">>, Q) of null -> maps:get(<<"default">>, P); D -> D end,
                    {O, M#{N => Q#{<<"required">> => Req andalso Def =:= null, <<"default">> => Def}}}
            end
        end, {[], #{}}, List),
    [maps:get(N, ByName) || N <- Order].

%% ---------------------------------------------------------------------------------------------
%% Walking a function: its Erlang code and the markup it holds (`'__lyn_jsx_N__'` stands for a JSX tree)

fold(Fun, Acc, Ast, Jsx) ->
    walk(Ast, Fun, Acc, Jsx).

walk(#{type := element, attrs := Attrs, children := Kids} = El, Fun, Acc, Jsx) ->
    Acc1 = Fun(El, Acc),
    Acc2 = lists:foldl(fun(#{kind := expr, value := #{ast := Ast}}, A) -> walk(Ast, Fun, A, Jsx); (_, A) -> A end, Acc1, Attrs),
    lists:foldl(fun(#{type := element} = C, A) -> walk(C, Fun, A, Jsx);
                   (#{type := expr, ast := Ast}, A) -> walk(Ast, Fun, A, Jsx);
                   (_, A) -> A
                end, Acc2, Kids);
walk({atom, _, _} = Atom, Fun, Acc, Jsx) ->
    case lyn_flow:jsx_id(Atom) of
        {ok, Id} when is_map_key(Id, Jsx) -> walk(maps:get(Id, Jsx), Fun, Acc, Jsx);
        _ -> Fun(Atom, Acc)
    end;
walk(T, Fun, Acc, Jsx) when is_tuple(T) ->
    lists:foldl(fun(E, A) -> walk(E, Fun, A, Jsx) end, Fun(T, Acc), tuple_to_list(T));
walk(L, Fun, Acc, Jsx) when is_list(L) ->
    lists:foldl(fun(E, A) -> walk(E, Fun, A, Jsx) end, Acc, L);
walk(_, _, Acc, _) -> Acc.

%% A key as written: <<"title">> or title
literal({bin, _, [{bin_element, _, {string, _, S}, _, _}]}) -> unicode:characters_to_binary(S);
literal({atom, _, A}) -> atom_to_binary(A, utf8);
literal(_) -> undefined.

%% An expression as Erlang prints it: `0`, `<<"light">>`, `#{<<"tea">> => 1}`
text(Ast) ->
    try unicode:characters_to_binary(erl_pp:expr(Ast))
    catch _:_ -> null
    end.

uniq(L) -> uniq(L, []).
uniq([], Seen) -> lists:reverse(Seen);
uniq([H | T], Seen) -> case lists:member(H, Seen) of true -> uniq(T, Seen); false -> uniq(T, [H | Seen]) end.

line({L, _}) -> L;
line(L) when is_integer(L) -> L;
line(A) -> try erl_anno:line(A) catch _:_ -> 0 end.
