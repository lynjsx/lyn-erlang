-module(lyn_project).

%% Loads a Lyn Erlang project directory:
%%   - Parses `lyn.json` & `.env`
%%   - Initializes DB / bootstrap module if configured
%%   - Discovers and compiles all `.lyne` and `.lerl` files in `sources` and `pages`
%%   - Builds router & registers all components, RPC functions, routes, and admin actions
%%   - Recompiles changed `.lyne` files incrementally in dev mode (HMR!)

-include("lyn.hrl").

-export([
    load/1,
    reload_if_changed/1,
    for_request/2,
    recompile_file/2,
    check_all/1,
    find_lyne_files/1,
    current/0
]).

%% One load at a time: it replaces the registries and the modules that requests run on
load(#lyn_config{} = Cfg) ->
    global:trans({?MODULE, self()}, fun() -> do_load(Cfg) end, [node()]);
load(Dir) ->
    load(lyn_config:load_file(Dir)).

%% When it doesn't compile, what the last version registered stays: Studio and the Admin Console go on showing it
do_load(Cfg) ->
    lyn_state:init(),
    Before = [{Ns, lyn_state:list_global(Ns)} || Ns <- [components, server_fns, rpc_allowlist, endpoints]],
    try load_now(Cfg)
    catch throw:{lyn_compile_error, _} = Why ->
        lists:foreach(fun({Ns, Entries}) ->
            lyn_state:clear_global(Ns),
            lists:foreach(fun({K, V}) -> lyn_state:put_global(Ns, K, V) end, Entries)
        end, Before),
        throw(Why)
    end.

load_now(Cfg) ->
    lyn_component_registry:clear(),
    lyn_server_registry:clear(),
    ok = load_lib(Cfg),
    %% (what init/1 uses, such as the database, is what this lyn.json names)
    lyn_state:put_global(project, starting, Cfg),
    try maybe_run_bootstrap(Cfg) after lyn_state:delete_global(project, starting) end,
    Files = find_lyne_files(Cfg),
    T0 = erlang:monotonic_time(microsecond),
    %% Everything is checked before any of it is loaded
    Compiled = [lyn_file_compiler:compile_file(F, #{root => Cfg#lyn_config.root}) || F <- Files],
    case problems(Compiled, Cfg) of
        [] -> ok;
        Problems -> lyn_compile_error:raise_all(Problems)
    end,
    lists:foreach(fun(C) -> store_and_load(C, Cfg) end, Compiled),
    lyn_profiler:record_compile(erlang:monotonic_time(microsecond) - T0, length(Files), length(Files)),
    PagesDir = lyn_config:resolve_path(Cfg, Cfg#lyn_config.pages),
    Router = lyn_router:build(Compiled, PagesDir),
    Mtimes = maps:from_list([{F, file_mtime(F)} || F <- Files]),
    Project = #{
        config => Cfg,
        files => Files,
        compiled => Compiled,
        router => Router,
        mtimes => Mtimes
    },
    lyn_state:put_global(project, current, Project),
    case Cfg#lyn_config.hot_reload of
        true -> lyn_hmr:watch_project(Project);
        false -> ok
    end,
    Project.

%% The app as it was last loaded; while bootstrap.erl runs, with the settings it is started with (before the first start
%% nothing else)
current() ->
    Project = lyn_state:get_global(project, current),
    case lyn_state:get_global(project, starting) of
        undefined -> Project;
        Cfg when is_map(Project) -> Project#{config => Cfg};
        Cfg -> #{config => Cfg}
    end.

%% The project for a request: loaded again when a file has changed. Studio, the Admin Console and the stream that reloads
%% pages answer from the last version that compiled: they are what shows what is wrong with the new one.
for_request(Path, #{config := Cfg} = Project0) ->
    Project = case current() of undefined -> Project0; P -> P#{config => Cfg} end,
    try reload_if_changed(Project)
    catch throw:{lyn_compile_error, _} = Why ->
        case Path of
            <<"/_lyn/studio", _/binary>> -> Project;
            <<"/_lyn/admin", _/binary>> -> Project;
            <<"/_lyn/hmr">> -> Project;
            _ -> throw(Why)
        end
    end.

reload_if_changed(#{config := #lyn_config{hot_reload = false}} = Proj) ->
    Proj;
reload_if_changed(#{config := Cfg, mtimes := OldMtimes} = Proj) ->
    CurFiles = find_lyne_files(Cfg),
    Changed = lists:any(
        fun(F) -> maps:get(F, OldMtimes, 0) =/= file_mtime(F) end,
        CurFiles
    ) orelse (length(CurFiles) =/= maps:size(OldMtimes)),
    case Changed of
        false -> Proj;
        true -> load(Cfg)
    end.

recompile_file(FilePath, #lyn_config{} = Cfg) ->
    compile_and_cache(to_bin(FilePath), Cfg).

%% Finds problems without running or loading anything of the project
check_all(#lyn_config{} = Cfg) ->
    Files = find_lyne_files(Cfg),
    Results = [{F, check_file(F, Cfg)} || F <- Files],
    Compiled = [C || {_, {ok, C}} <- Results],
    InFiles = [{F, E} || {F, {error, Errs}} <- Results, E <- Errs],
    %% (a file that doesn't compile would leave its names missing in the others)
    Together = case InFiles of
        [] -> [{maps:get(file, E), E} || E <- problems(Compiled, Cfg)];
        _ ->
            Own = lists:append([declared_module(F) || F <- Files]) ++ erl_modules(unicode:characters_to_list(Cfg#lyn_config.root)),
            [{F, E} || {F, #{remotes := Remotes}} <- InFiles, E <- lyn_check:missing_modules(F, Remotes, Own)]
    end,
    Json = lyn_config:resolve_path(Cfg, <<"lyn.json">>),
    Errors = [{Json, lyn_compile_error:new(P, Json, 1, 1)} || P <- Cfg#lyn_config.problems]
        ++ check_lib(Cfg) ++ check_bootstrap(Cfg) ++ InFiles ++ Together,
    Bad = length(lists:usort([F || {F, _} <- InFiles ++ Together])),
    #{total => length(Files), files => Files, ok => length(Files) - Bad, errors => Errors};
check_all(Dir) ->
    check_all(lyn_config:load_file(Dir)).

check_file(F, Cfg) ->
    try
        Compiled = lyn_file_compiler:compile_file(F, #{root => Cfg#lyn_config.root}),
        _ = lyn_file_compiler:beam(Compiled),
        {ok, Compiled}
    catch
        throw:{lyn_compile_error, Err} -> {error, lyn_compile_error:all(Err)};
        Class:Reason -> {error, [lyn_compile_error:new(io_lib:format("~p:~p", [Class, Reason]), F, 1, 1)]}
    end.

%% The app's own Erlang modules in `lib/` are there for pages, functions and bootstrap.erl
load_lib(Cfg) ->
    case check_lib(Cfg) of
        [] -> ok;
        Problems -> lyn_compile_error:raise_all([E || {_, E} <- Problems])
    end,
    lists:foreach(fun(F) ->
        {ok, Mod, Bin} = compile_lib(F, Cfg),
        _ = code:purge(Mod),
        {module, Mod} = code:load_binary(Mod, F, Bin)
    end, lib_files(Cfg)).

check_lib(Cfg) ->
    lists:flatmap(fun(F) ->
        Problem = fun(Text, Line) -> {unicode:characters_to_binary(F), lyn_compile_error:new(iolist_to_binary(Text), unicode:characters_to_binary(F), Line, 1)} end,
        case compile_lib(F, Cfg) of
            {ok, Mod, _} ->
                case lyn_check:is_erlang_module(Mod) of
                    true -> [Problem(io_lib:format("-module(~ts) would replace a module that Erlang, Lyn or a library needs. Choose another name", [Mod]), 1)];
                    false -> []
                end;
            {error, Errors, _} ->
                [Problem(M:format_error(E), loc_line(Loc)) || {_, Es} <- Errors, {Loc, M, E} <- Es]
        end
    end, lib_files(Cfg)).

%% The app's Erlang modules: app/ (the bootstrap file aside, which runs on its own), and lib/, the older place
lib_files(#lyn_config{root = Root} = Cfg) ->
    R = unicode:characters_to_list(Root),
    Boot = case Cfg#lyn_config.bootstrap of
        undefined -> none;
        B -> unicode:characters_to_list(lyn_config:resolve_path(Cfg, B))
    end,
    App = [F || F <- filelib:wildcard(filename:join([R, "app", "**", "*.erl"])), filename:absname(F) =/= Boot],
    Lib = filelib:wildcard(filename:join([R, "lib", "**", "*.erl"])),
    Lib =/= [] andalso lyn_config:notice(<<"lib/ is now app/: move the app's Erlang modules there">>),
    lists:sort(App ++ Lib).

compile_lib(File, #lyn_config{root = Root}) ->
    Lyn = case lyn_package:file(["include", "lyn.hrl"]) of {ok, Hrl} -> [{i, filename:dirname(Hrl)}]; error -> [] end,
    compile:file(File, [binary, return_errors, debug_info, {i, filename:join(unicode:characters_to_list(Root), "include")} | Lyn]).

check_bootstrap(#lyn_config{bootstrap = undefined}) -> [];
check_bootstrap(#lyn_config{bootstrap = Boot} = Cfg) ->
    Path = unicode:characters_to_list(lyn_config:resolve_path(Cfg, Boot)),
    case filelib:is_regular(Path) andalso compile:file(Path, [binary, return_errors]) of
        {error, Errors, _} ->
            [{unicode:characters_to_binary(Path), lyn_compile_error:new(M:format_error(E), Path, loc_line(Loc), 1)} || {_, Es} <- Errors, {Loc, M, E} <- Es];
        _ -> []
    end.

declared_module(File) ->
    {ok, Src} = file:read_file(File),
    case re:run(Src, <<"^-module\\(\\s*'?([a-zA-Z0-9_@]+)'?\\s*\\)">>, [multiline, {capture, [1], binary}]) of
        {match, [M]} -> [binary_to_atom(M, utf8)];
        nomatch -> []
    end.

loc_line({L, _}) -> L;
loc_line(L) when is_integer(L) -> L;
loc_line(_) -> 1.

find_lyne_files(#lyn_config{sources = Sources, pages = Pages} = Cfg) ->
    Dirs = lists:usort([lyn_config:resolve_path(Cfg, S) || S <- Sources ++ [Pages]]),
    All = lists:flatmap(fun scan_dir/1, Dirs),
    lists:sort(lists:usort(All)).

scan_dir(DirBin) ->
    Dir = unicode:characters_to_list(DirBin),
    case filelib:is_dir(Dir) of
        false -> [];
        true ->
            [unicode:characters_to_binary(filename:absname(F)) || F <- lyn_source_file:find(Dir)]
    end.

compile_and_cache(FileBin, #lyn_config{root = Root} = Cfg) ->
    Compiled = lyn_file_compiler:compile_file(FileBin, #{root => Root}),
    store_and_load(Compiled, Cfg),
    Compiled.

store_and_load(Compiled, #lyn_config{cache_dir = CacheDir} = Cfg) ->
    CachePath = lyn_config:resolve_path(Cfg, CacheDir),
    _ = write_cache_artifacts(CachePath, Compiled),
    {ok, _Mod} = lyn_file_compiler:load_compiled(Compiled),
    ok.

problems(Compiled, #lyn_config{root = Root, pages = Pages} = Cfg) ->
    lyn_router:twice(Compiled, lyn_config:resolve_path(Cfg, Pages))
        ++ lyn_check:with_erl_modules(erl_exports(unicode:characters_to_list(Root)), fun() -> lyn_check:project(Compiled) end).

%% Modules in the project's own .erl files
erl_modules(Root) ->
    [list_to_atom(filename:basename(F, ".erl")) || F <- erl_files(Root)].

erl_files(Root) ->
    [F || Pattern <- ["*.erl", "{src,lib,ui,app,apps}/**/*.erl"], F <- filelib:wildcard(filename:join(Root, Pattern))].

%% What each of them exports, read from its source: `unknown` when the source alone doesn't tell
erl_exports(Root) ->
    [{list_to_atom(filename:basename(F, ".erl")), exports(F, Root)} || F <- erl_files(Root)].

exports(File, Root) ->
    Includes = [filename:dirname(File), Root, filename:join(Root, "include")],
    case epp:parse_file(File, [{includes, Includes}]) of
        {ok, Forms} ->
            Options = lists:flatten([O || {attribute, _, compile, O} <- Forms]),
            Opaque = lists:keymember(error, 1, Forms) orelse lists:member(export_all, Options)
                orelse lists:keymember(parse_transform, 1, Options),
            case Opaque of
                true -> unknown;
                false -> [{module_info, 0}, {module_info, 1} | lists:append([Es || {attribute, _, export, Es} <- Forms])]
            end;
        {error, _} ->
            unknown
    end.

write_cache_artifacts(CachePath, #{module := Mod, js_code := JsCode} = Compiled) ->
    ModStr = atom_to_list(Mod),
    ErlFile = filename:join([unicode:characters_to_list(CachePath), "erl", ModStr ++ ".erl"]),
    _ = filelib:ensure_dir(ErlFile),
    _ = file:write_file(ErlFile, lyn_file_compiler:erlang_code(Compiled)),
    case JsCode of
        <<>> -> ok;
        _ ->
            JsFile = filename:join([unicode:characters_to_list(CachePath), "js", ModStr ++ ".js"]),
            _ = filelib:ensure_dir(JsFile),
            _ = file:write_file(JsFile, JsCode)
    end,
    ok.

maybe_run_bootstrap(#lyn_config{bootstrap = undefined}) -> ok;
maybe_run_bootstrap(#lyn_config{bootstrap = Boot} = Cfg) ->
    Path = unicode:characters_to_list(lyn_config:resolve_path(Cfg, Boot)),
    case filelib:is_regular(Path) of
        false -> ok;
        true ->
            case compile:file(Path, [binary, return_errors, nowarn_unused_vars]) of
                {ok, Mod, Bin} ->
                    _ = code:purge(Mod),
                    {module, Mod} = code:load_binary(Mod, Path, Bin),
                    case erlang:function_exported(Mod, init, 1) of
                        true -> Mod:init(Cfg);
                        false ->
                            case erlang:function_exported(Mod, init, 0) of
                                true -> Mod:init();
                                false -> ok
                            end
                    end;
                {error, Errors, _} ->
                    [{_, [{Loc, M, E} | _]} | _] = Errors,
                    {Line, Col} = case Loc of {L, C} -> {L, C}; L when is_integer(L) -> {L, 1}; _ -> {1, 1} end,
                    lyn_compile_error:raise(iolist_to_binary(M:format_error(E)), unicode:characters_to_binary(Path), Line, Col)
            end
    end.

file_mtime(FileBin) ->
    case file:read_file_info(unicode:characters_to_list(FileBin), [{time, posix}]) of
        {ok, Info} -> element(6, Info);
        _ -> 0
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).
