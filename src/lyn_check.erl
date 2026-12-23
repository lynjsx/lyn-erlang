-module(lyn_check).

%% Finds mistakes before a page is served: `lyne check`, the editor and the compiler itself ask here.
%%   - `lint/5`: Erlang's own linter on the module as it was written, markup and handlers included, so that a name
%%     that doesn't exist has the line it stands on
%%   - `project/1`: what only the whole project can tell: components, functions of other modules, what browser code
%%     calls, middleware, names that are taken twice
%% A spelling mistake in a guard (`-permision(...)`) is an error, not a page without a guard.

-export([
    lint/5,
    project/1,
    missing_modules/3,
    tags/1,
    remotes/2,
    with_erl_modules/2,
    attribute/1,
    annotation/5,
    module_name/3,
    own_function/3,
    is_erlang_module/1
]).

-define(LYN_ATTRS, [page, layout, not_found, route, server, rpc, admin, permission, auth, rate_limit, middleware, service, component]).
-define(ERLANG_ATTRS, [record, type, opaque, nominal, spec, callback, optional_callbacks, export_type, import, behaviour, behavior, compile,
    vsn, author, copyright, dialyzer, deprecated, removed, doc, moduledoc, feature, file, include, include_lib, define]).
-define(GUARDS, [permission, auth, rate_limit, middleware]).

%% ---------------------------------------------------------------------------------------------
%% Attributes and names

attribute(Attr) ->
    case {lists:member(Attr, ?LYN_ATTRS), lists:member(Attr, ?ERLANG_ATTRS)} of
        {true, _} -> lyn;
        {_, true} -> erlang;
        _ -> {unknown, similar(Attr, ?LYN_ATTRS ++ ?ERLANG_ATTRS, <<"-">>)}
    end.

similar(Name0, Names, Prefix) ->
    Name = to_bin(Name0),
    Scored = lists:reverse(lists:sort([{string:jaro_similarity(Name, to_bin(N)), to_bin(N)} || N <- Names])),
    case Scored of
        [{Score, Best} | _] when Score > 0.8 -> <<". Did you mean ", Prefix/binary, Best/binary, "?">>;
        _ -> <<>>
    end.

%% The value of an annotation, and what stands before the same function already. Whatever isn't understood is an
%% error: a guard that is dropped, or replaced by a second one, looks like protection and is none.
annotation(Attr, Val, Before, File, L) ->
    Key = case Attr of server -> rpc; _ -> Attr end,
    case maps:is_key(Key, Before) andalso not lists:member(Attr, [permission, middleware]) of
        true -> fail(File, L, ["-", atom_to_binary(Attr, utf8), <<" stands twice before one function">>]);
        false -> ok
    end,
    case value(Attr, Val) of
        ok -> ok;
        Wanted -> fail(File, L, ["-", atom_to_binary(Attr, utf8), <<" takes ">>, Wanted, io_lib:format(", not ~tp", [Val])])
    end.

value(auth, V) ->
    takes(lyn_guard:valid_auth(V) andalso roles(V), <<"true, or a map with role and redirect">>);
value(permission, V) ->
    takes(names(V), <<"the name of a permission, or a list of names">>);
value(rate_limit, V) ->
    Fine = case V of
        {Max, Win} -> positive(Max) andalso positive(Win);
        #{max := Max} -> positive(Max) andalso positive(maps:get(window, V, 60)) andalso only([max, window], V);
        Max -> positive(Max)
    end,
    takes(Fine, <<"{Requests, Seconds}, both above 0">>);
value(middleware, V) ->
    Fine = fun(M) -> is_atom(M) orelse is_function(M, 2) orelse (is_tuple(M) andalso tuple_size(M) =:= 2) end,
    takes(case V of [_ | _] -> lists:all(Fine, V); [] -> false; _ -> Fine(V) end,
        <<"a module with call/2, {Module, Function}, or a list of them">>);
value(route, V) ->
    Fine = case V of
        {Method, Path} ->
            is_text(Path) andalso is_text_or_atom(Method) andalso
                lists:member(string:uppercase(to_bin(Method)), [<<"GET">>, <<"HEAD">>, <<"POST">>, <<"PUT">>, <<"PATCH">>, <<"DELETE">>, <<"OPTIONS">>, <<"ANY">>]);
        _ -> is_text(V)
    end,
    takes(Fine, <<"a path or {Method, Path}; guards are lines of their own">>);
value(page, V) ->
    Fine = case V of
        {Path, Opts} -> is_text(Path) andalso only([layout], Opts);
        _ -> is_text(V)
    end,
    takes(Fine, <<"a path or {Path, #{layout => false}}; guards are lines of their own">>);
value(admin, V) ->
    takes(V =:= true orelse is_text(V) orelse only([title, group, description, type, icon, order, ability, fields, columns, confirm,
                                                    danger, auto_load, submit_label, group_order, hidden], V),
          <<"a title, or a map with title, group, description, type, icon, order, ability, fields, columns, confirm, danger, "
            "auto_load, submit_label, group_order and hidden">>);
value(service, V) ->
    takes(is_text_or_atom(V) andalso not is_boolean(V) orelse (only([name], V) andalso is_map_key(name, V)), <<"the name of the service that may call">>);
value(_Marker, V) ->
    takes(V =:= true orelse V =:= [], <<"no value">>).

takes(true, _) -> ok;
takes(_, Wanted) -> Wanted.

roles(#{role := R}) -> names(R);
roles(_) -> true.

names([_ | _] = L) -> is_text(L) orelse lists:all(fun is_text_or_atom/1, L);
names(V) -> is_text_or_atom(V).

positive(N) -> is_integer(N) andalso N > 0.

only(Keys, M) -> is_map(M) andalso maps:size(maps:without(Keys, M)) =:= 0.

is_text(<<_, _/binary>>) -> true;
is_text([_ | _] = L) -> io_lib:printable_unicode_list(L);
is_text(_) -> false.

is_text_or_atom(A) when is_atom(A) -> A =/= '' andalso A =/= undefined;
is_text_or_atom(V) -> is_text(V).

%% A module of Erlang's or Lyn's must not be replaced by a page
module_name(Mod, File, L) ->
    is_erlang_module(Mod) andalso
        fail(File, L, [<<"-module(">>, to_bin(Mod), <<") would replace a module that Erlang, Lyn or a library needs. Choose another name">>]),
    ok.

%% Erlang's own, Lyn's and the libraries' modules, as opposed to the project's
is_erlang_module(Mod) ->
    case code:which(Mod) of
        non_existing -> false;
        Path when is_list(Path), Path =/= "" -> filename:extension(Path) =:= ".beam";
        "" -> false;
        _ -> true
    end.

%% Lyn's functions that go without a module name: `number_format(N, 2)`
own_function(Fn, Arity, Defined) ->
    case lists:member({Fn, Arity}, Defined) orelse erl_internal:bif(Fn, Arity)
        orelse not lyn_client_emitter:browser_function(atom_to_binary(Fn, utf8)) of
        true -> false;
        false -> exported_by([lyn, lyn_ui], Fn, Arity)
    end.

exported_by([], _, _) -> false;
exported_by([Mod | Rest], Fn, Arity) ->
    _ = code:ensure_loaded(Mod),
    case erlang:function_exported(Mod, Fn, Arity) of
        true -> {ok, Mod};
        false -> exported_by(Rest, Fn, Arity)
    end.

%% ---------------------------------------------------------------------------------------------
%% One file

%% Raises a compile error with everything it finds. `Fns`: the functions with their attributes, as the compiler read them.
lint(Mod, Preamble, Fns, JsxNodes, File) ->
    misplaced_guards(Fns, File),
    misspelled_permission(JsxNodes, File),
    Defined = [{N, A} || #{name := N, arity := A} <- Fns],
    Forms = [{attribute, 1, file, {binary_to_list(File), 1}}, {attribute, 1, module, Mod}, {attribute, 1, export, Defined}]
        ++ Preamble ++ [plain(F, Defined, JsxNodes, File) || F <- Fns],
    case erl_lint:module(Forms, binary_to_list(File), [nowarn_unused_vars, nowarn_shadow_vars]) of
        {ok, _Warnings} -> ok;
        {error, Errors, _Warnings} ->
            [First | Others] = [lyn_compile_error:new(message(M, E), File, line(Loc), column(Loc)) || {_, List} <- Errors, {Loc, M, E} <- List],
            lyn_compile_error:raise_all([First#{remotes => remotes(Fns, JsxNodes)} | Others])
    end.

message(_, {undefined_function, {F, A}}) ->
    iolist_to_binary([to_bin(F), <<"/">>, integer_to_binary(A), <<" is not defined">>,
        similar(F, [N || {B, _} <- lyn:module_info(exports) ++ lyn_ui:module_info(exports), N <- [atom_to_binary(B)], lyn_client_emitter:browser_function(N)], <<>>)]);
message(_, {unbound_var, V}) ->
    <<"The variable ", (to_bin(V))/binary, " has no value here">>;
message(_, {unbound_var, V, Guess}) ->
    <<"The variable ", (to_bin(V))/binary, " has no value here. Did you mean ", (to_bin(Guess))/binary, "?">>;
message(M, E) ->
    unicode:characters_to_binary(M:format_error(E)).

%% On a helper or a component that isn't a page a guard would never be asked
misplaced_guards(Fns, File) ->
    lists:foreach(
        fun(#{annotations := Ann, name_bin := Name, line := L}) ->
            Guards = [G || G <- ?GUARDS, maps:is_key(G, Ann)],
            Entry = [K || K <- [page, layout, route, rpc, admin, service], maps:is_key(K, Ann)],
            Guards =:= [] orelse Entry =/= [] orelse
                fail(File, L, [<<"-">>, to_bin(hd(Guards)), <<" does nothing on ">>, Name,
                    <<": it guards pages, layouts, and functions marked -route, -rpc., -admin or -service">>])
        end, Fns).

misspelled_permission(JsxNodes, File) ->
    each_element(
        fun(#{attrs := Attrs}) ->
            [fail(File, maps:get(line, A, 1), [<<"There is no attribute ">>, N, <<". Did you mean permission?">>])
                || #{name := N} = A <- Attrs, N =/= <<"permission">>, string:jaro_similarity(N, <<"permission">>) > 0.9]
        end, JsxNodes).

%% The function as plain Erlang with the same names on the same lines: markup is a tuple of its expressions,
%% and what only Lyn knows (state, `:=`, the browser's globals) a tuple of its arguments
plain(#{name := Name, arity := Arity, line := L, clauses := Clauses}, Defined, JsxNodes, File) ->
    Env = #{defined => Defined, jsx => JsxNodes, file => File},
    {function, L, Name, Arity, [
        {clause, CL, Ps, Gs, statements(Body, Env#{bound => lyn_flow:collect_vars([Ps, Body])})} || {clause, CL, Ps, Gs, Body} <- Clauses
    ]}.

%% state(), context(), live() and call() are the first statements of a component
statements(Body, Env) ->
    [case S of
        {match, L, Pat, {call, CL, {atom, _, F}, Args}} when F =:= state, length(Args) =:= 1; F =:= context, length(Args) =:= 2;
                F =:= live, length(Args) =< 3; F =:= call, length(Args) =< 2 ->
            {match, L, Pat, hook(F, CL, plain_ast(Args, Env))};
        _ -> plain_ast(S, Env)
    end || S <- Body].

%% (a call the linter accepts with any value, so `{Count, SetCount} = state(0)` matches)
hook(_F, L, Args) ->
    {call, L, {remote, L, {atom, L, lyn}, {atom, L, hook}}, [list_ast(Args, L)]}.

list_ast([], L) -> {nil, L};
list_ast([A | Rest], L) -> {cons, L, A, list_ast(Rest, L)}.

plain_ast({atom, L, _} = Atom, #{jsx := Nodes} = Env) ->
    case lyn_flow:jsx_id(Atom) of
        {ok, Id} -> element_ast(maps:get(Id, Nodes), L, Env);
        none -> Atom
    end;
plain_ast({call, L, {atom, _, F}, Args} = Call, #{defined := Defined, file := File} = Env) when is_atom(F) ->
    Known = lists:member({F, length(Args)}, Defined) orelse erl_internal:bif(F, length(Args)),
    case F of
        _ when Known -> {call, L, element(3, Call), plain_ast(Args, Env)};
        lyn_set_state -> {tuple, L, plain_ast(Args, Env)};
        _ when F =:= state; F =:= live; F =:= call; F =:= context ->
            fail(File, line(L), [to_bin(F), <<"() is a statement of its own at the start of a component: `Value = ">>, to_bin(F), <<"(...)`">>]);
        _ ->
            Lyn = lists:member(F, [set, navigate, raw]) orelse lyn_client_emitter:browser_function(atom_to_binary(F, utf8)),
            case Lyn of
                true -> {tuple, L, plain_ast(Args, Env)};
                false -> {call, L, element(3, Call), plain_ast(Args, Env)}
            end
    end;
plain_ast({var, L, V} = Var, #{bound := Bound}) ->
    Name = atom_to_binary(V, utf8),
    case not lists:member(Name, Bound) andalso lists:member(Name, [<<"Math">>, <<"Date">>, <<"JSON">>, <<"Array">>, <<"Object">>, <<"FormData">>,
            <<"URL">>, <<"URLSearchParams">>]) of
        true -> {atom, L, browser};
        false -> Var
    end;
plain_ast(T, Env) when is_tuple(T) -> list_to_tuple(plain_ast(tuple_to_list(T), Env));
plain_ast(L, Env) when is_list(L) -> [plain_ast(E, Env) || E <- L];
plain_ast(Other, _Env) -> Other.

element_ast(#{attrs := Attrs, children := Children}, L, Env) ->
    Values = [plain_ast(E, Env) || #{kind := expr, value := #{ast := E}} <- Attrs],
    Inner = lists:flatmap(
        fun(#{type := element} = C) -> [element_ast(C, L, Env)];
           (#{type := expr, ast := E}) -> [plain_ast(E, Env)];
           (_) -> []
        end, Children),
    {tuple, L, Values ++ Inner}.

%% Calls to other modules, anywhere in the file: `[{Module, Function, Arity, Line}]`
remotes(Fns, JsxNodes) ->
    Own = [maps:get(clauses, F) || F <- Fns],
    InMarkup = each_element(
        fun(#{attrs := Attrs, children := Children}) ->
            [[E || #{kind := expr, value := #{ast := E}} <- Attrs], [E || #{type := expr, ast := E} <- Children]]
        end, JsxNodes),
    lists:usort(calls([Own, InMarkup], [])).

calls({call, _, {remote, L, {atom, _, M}, {atom, _, F}}, Args}, Acc) ->
    calls(Args, [{M, F, length(Args), line(L)} | Acc]);
calls({'fun', L, {function, {atom, _, M}, {atom, _, F}, {integer, _, A}}}, Acc) ->
    [{M, F, A, line(L)} | Acc];
calls(T, Acc) when is_tuple(T) -> calls(tuple_to_list(T), Acc);
calls([H | T], Acc) -> calls(T, calls(H, Acc));
calls(_, Acc) -> Acc.

%% The components a file uses as tags: `[{<<"Card">>, Line}]`
tags(JsxNodes) ->
    lists:usort(lists:append(each_element(
        fun(#{is_component := true, tag := Tag} = El) -> [{Tag, maps:get(line, El, 1)}];
           (_) -> []
        end, JsxNodes))).

each_element(Fun, JsxNodes) ->
    lists:flatmap(fun(El) -> in_element(Fun, El) end, maps:values(JsxNodes)).

in_element(Fun, #{children := Children} = El) ->
    [Fun(El) | lists:flatmap(fun(#{type := element} = C) -> in_element(Fun, C); (_) -> [] end, Children)].

%% ---------------------------------------------------------------------------------------------
%% The project

%% Problems of the compiled files together, as compile errors (`#{message, file, line, column}`)
project(Compiled) ->
    Metas = [M || #{meta := M} <- Compiled],
    Modules = maps:from_list([{Mod, M} || #{module := Mod} = M <- Metas]),
    lists:append([
        twice(Metas),
        same_address(Metas),
        lists:flatmap(fun(M) -> unknown_tags(M, Metas) end, Metas),
        lists:flatmap(fun(M) -> unknown_functions(M, Modules) end, Compiled),
        lists:flatmap(fun(M) -> browser_calls(M, Modules) end, Metas),
        lists:flatmap(fun(M) -> browser_components(M, Metas) end, Metas),
        lists:flatmap(fun(M) -> middleware(M, Modules) end, Metas)
    ]).

problem(Msg, #{file := File}, Line) ->
    lyn_compile_error:new(iolist_to_binary(Msg), File, max(1, Line), 1).

twice(Metas) ->
    {Problems, _} = lists:foldl(
        fun(#{module := Mod, file := File} = M, {Ps, Seen}) ->
            case Seen of
                #{Mod := Other} ->
                    Why = case lyn_source_file:path(File) =:= lyn_source_file:path(Other) of
                        true -> [<<"This file is also there as ">>, Other, <<": keep one of them">>];
                        false -> [<<"-module(">>, to_bin(Mod), <<") is also the name of ">>, Other, <<": one would replace the other">>]
                    end,
                    {Ps ++ [problem(Why, M, 1)], Seen};
                _ -> {Ps, Seen#{Mod => File}}
            end
        end, {[], #{}}, Metas),
    Problems.

same_address(Metas) ->
    All = [{{page, P}, M, L} || #{pages := Pages} = M <- Metas, #{page := #{path := P}, line := L} <- Pages]
        ++ [{{Method, P}, M, L} || #{endpoints := Es} = M <- Metas, #{route := #{method := Method, path := P}, line := L} <- Es],
    {Problems, _} = lists:foldl(
        fun({{_, Path} = Key, M, L}, {Ps, Seen}) ->
            case Seen of
                #{Key := Other} -> {Ps ++ [problem([Path, <<" is also the address of something in ">>, Other], M, L)], Seen};
                _ -> {Ps, Seen#{Key => maps:get(file, M)}}
            end
        end, {[], #{}}, All),
    Problems.

component_names(#{components := Cs}) ->
    lists:flatmap(fun(#{name := N, fqn := F}) -> [N, lyn_component_registry:to_pascal(N), F] end, Cs).

unknown_tags(#{tags := Tags} = M, Metas) ->
    Own = component_names(M),
    Others = [{maps:get(file, O), component_names(O)} || O <- Metas, maps:get(file, O) =/= maps:get(file, M)],
    lists:flatmap(
        fun({Tag, L}) ->
            case lists:member(Tag, Own) orelse [F || {F, Names} <- Others, lists:member(Tag, Names)] of
                true -> [];
                [_] -> [];
                [] ->
                    Known = [N || N <- lists:append([Own | [Ns || {_, Ns} <- Others]]), binary:first(N) =< $Z],
                    [problem([<<"There is no component <">>, Tag, <<">">>, similar(Tag, Known, <<>>)], M, L)];
                [A, B | _] ->
                    [problem([<<"<">>, Tag, <<"> is in both ">>, A, <<" and ">>, B], M, L)]
            end
        end, Tags).

%% Functions of other modules, called anywhere in the file
unknown_functions(#{meta := #{remotes := Remotes} = M}, Modules) ->
    lists:flatmap(
        fun({Mod, F, A, L}) ->
            case function_known(Mod, F, A, Modules) of
                true -> [];
                no_module -> [problem([<<"There is no module ">>, to_bin(Mod), <<" (">>, fa(Mod, F, A), <<")">>], M, L)];
                false -> [problem([<<"There is no function ">>, fa(Mod, F, A)], M, L)]
            end
        end, Remotes).

%% For a file that has mistakes of its own already: calls to modules that are neither Erlang's nor in this project
missing_modules(File, Remotes, ProjectModules) ->
    [problem([<<"There is no module ">>, to_bin(Mod), <<" (">>, fa(Mod, F, A), <<")">>], #{file => File}, L)
        || {Mod, F, A, L} <- Remotes, not lists:member(Mod, ProjectModules), function_known(Mod, F, A, #{}) =:= no_module].

fa(Mod, F, A) -> [to_bin(Mod), <<":">>, to_bin(F), <<"/">>, integer_to_binary(A)].

function_known(Mod, F, A, Modules) ->
    case Modules of
        #{Mod := #{functions := Fns}} ->
            lists:member({F, A}, Fns);
        _ ->
            %% the project's source counts, not a module of that name that is loaded: every app has a bootstrap
            case lists:keyfind(Mod, 1, project_erl_modules()) of
                {Mod, unknown} -> true;
                {Mod, Exports} -> lists:member({F, A}, Exports);
                false -> other_function_known(Mod, F, A)
            end
    end.

other_function_known(Mod, F, A) ->
    Browser = lyn_client_emitter:browser_function(to_bin(Mod)),
    case code:ensure_loaded(Mod) of
        _ when Browser -> true;
        {module, Mod} ->
            erlang:function_exported(Mod, F, A) orelse erl_internal:bif(Mod, F, A)
                orelse (lists:member(Mod, [lyn, lyn_ui]) andalso lyn_client_emitter:browser_function(to_bin(F)));
        _ ->
            no_module
    end.

%% Modules in .erl files of the project (bootstrap.erl), each with the functions it exports
with_erl_modules(Mods, Fun) ->
    put(lyn_check_erl_modules, Mods),
    try Fun() after erase(lyn_check_erl_modules) end.

project_erl_modules() ->
    case get(lyn_check_erl_modules) of undefined -> []; L -> L end.

%% What browser code calls must be there, marked -rpc., with as many arguments
browser_calls(#{remote_calls := Calls} = M, Modules) ->
    lists:flatmap(
        fun({_Fqn, _Arity, 0}) -> [];
           ({Fqn, Arity, L}) ->
            [ModB, FnB] = binary:split(Fqn, <<":">>),
            Found = [F || {Mod, #{server_functions := Fns}} <- maps:to_list(Modules), to_bin(Mod) =:= ModB, #{name := N} = F <- Fns, N =:= FnB],
            case Found of
                [#{rpc := true} | _] = Fs ->
                    case [A || #{arity := A} <- Fs, A =:= Arity] of
                        [_ | _] -> [];
                        [] -> [problem([Fqn, <<" takes ">>, integer_to_binary(maps:get(arity, hd(Fs))), <<" argument(s), and this call has ">>,
                            integer_to_binary(Arity)], M, L)]
                    end;
                [_ | _] ->
                    [problem([<<"Browser code calls ">>, Fqn, <<", which isn't marked -rpc. Mark it if any visitor may call it">>], M, L)];
                [] ->
                    [problem([<<"Browser code calls ">>, Fqn, <<", and no .lyne file has that function">>], M, L)]
            end
        end, Calls).

%% Components that browser code draws must be possible in a browser
browser_components(#{uses := Uses} = M, Metas) ->
    lists:flatmap(
        fun(Name) ->
            case [C || #{components := Cs} <- [M | Metas], #{name := N, fqn := F} = C <- Cs,
                    Name =:= F orelse Name =:= N orelse Name =:= lyn_component_registry:to_pascal(N)] of
                [#{browser := {error, #{message := Msg, file := F, line := L}}} | _] ->
                    [problem([<<"<">>, Name, <<"> is in markup that the browser draws again, and the browser can't draw it (">>,
                        filename:basename(F), <<":">>, integer_to_binary(L), <<"): ">>, Msg], M, 1)];
                _ -> []
            end
        end, Uses).

middleware(#{components := Cs, server_functions := Fs} = M, Modules) ->
    [problem([<<"There is no middleware ">>, io_lib:format("~tp", [Mw]), <<": it needs a module with call/2">>], M, maps:get(line, X))
        || X <- Cs ++ Fs, Mw <- maps:get(middleware, X, []), not known_middleware(Mw, Modules)].

known_middleware(Mw, _Modules) when is_function(Mw, 2) -> true;
known_middleware({Mod, Fun}, Modules) ->
    case Modules of
        %% A `.lyne` file of this project, which isn't loaded yet
        #{Mod := #{functions := Fs}} -> lists:member({Fun, 2}, Fs);
        _ -> lyn_guard:valid_middleware({Mod, Fun}) orelse lists:keymember(Mod, 1, project_erl_modules())
    end;
known_middleware(Mod, Modules) when is_atom(Mod) -> known_middleware({Mod, call}, Modules);
known_middleware(_, _) -> false.

%% ---------------------------------------------------------------------------------------------

-spec fail(term(), term(), iodata()) -> no_return().
fail(File, Loc, Msg) ->
    lyn_compile_error:raise(iolist_to_binary(Msg), File, line(Loc), column(Loc)).

line({L, _}) -> L;
line(L) when is_integer(L) -> L;
line(none) -> 1;
line(Anno) -> erl_anno:line(Anno).

column({_, C}) -> C;
column(_) -> 1.

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
