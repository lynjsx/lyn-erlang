-module(lyn_ui_kit).

%% Lyn's UI kit and shareable components, for Studio's "UI & Generator" tab:
%%   - catalog/0, add/3: the kit's own components (priv/kit), copied into the app's components folder
%%   - export/2, install/3: `lyn-ui/v1` bundles, a component file as JSON that another app installs
%%   - remote_list/4, remote_preview/3, remote_install/5: components from a GitHub repository (`registry.json` at its
%%     root, or folders `components/<Name>/component/...`), installed from the commit that was looked at, and
%%     recorded with their sha256 in lyn-ui.lock.json
%%
%% An installed component's file loses its `-module(...)` line: its module comes from where it lies, so two
%% components never clash.

-include("lyn.hrl").
-include_lib("kernel/include/file.hrl").

-export([catalog/0, add/3, export/2, install/3,
         components_dir/1, components_module/1, installed/2,
         remote_list/4, remote_preview/3, remote_install/5, set_fetcher/1, default_repo/0]).

-define(SCHEMA, <<"lyn-ui/v1">>).
-define(EXT, <<".lyne">>).
-define(BUNDLE_EXT, <<".lyn-ui.json">>).
-define(MAX_BYTES, 5242880).
%% The largest component that is installed: compiling takes a few hundred times the memory
-define(MAX_SOURCE, 200000).
-define(CACHE_TTL, 300).
-define(LOCK_FILE, "lyn-ui.lock.json").

catalog() ->
    [
        #{<<"name">> => <<"DataTable">>, <<"file">> => <<"data_table">>, <<"version">> => <<"1.0.0">>, <<"category">> => <<"Data">>,
          <<"description">> => <<"Advanced data table with live search, column sorting, row selection, per-page selector, and pagination.">>,
          <<"tags">> => [<<"table">>, <<"list">>, <<"sort">>, <<"search">>, <<"pagination">>]},
        #{<<"name">> => <<"Pagination">>, <<"file">> => <<"pagination">>, <<"version">> => <<"1.0.0">>, <<"category">> => <<"Navigation">>,
          <<"description">> => <<"Windowed page navigation bar with ellipsis, Prev/Next, and item range summary.">>,
          <<"tags">> => [<<"pagination">>, <<"navigation">>, <<"ssr">>, <<"spa">>]},
        #{<<"name">> => <<"VirtualList">>, <<"file">> => <<"virtual_list">>, <<"version">> => <<"1.0.0">>, <<"category">> => <<"Data">>,
          <<"description">> => <<"High-performance virtualized list rendering only visible rows (+ overscan) for 10,000+ items.">>,
          <<"tags">> => [<<"virtual">>, <<"list">>, <<"performance">>, <<"scroll">>]},
        #{<<"name">> => <<"CrudPanel">>, <<"file">> => <<"crud_panel">>, <<"version">> => <<"1.0.0">>, <<"category">> => <<"CRUD">>,
          <<"description">> => <<"Interactive CRUD panel with search, pagination, inline Create/Edit form with validation, and Delete.">>,
          <<"tags">> => [<<"crud">>, <<"table">>, <<"form">>, <<"admin">>]}
    ].

%% Where components go: lyn.json's `components` (ui/components)
components_dir(#lyn_config{components = C} = Cfg) ->
    unicode:characters_to_list(lyn_config:resolve_path(Cfg, C)).

%% The modules there are named after their files
components_module(#lyn_config{components = C}) ->
    Clean = re:replace(string:lowercase(C), <<"[^a-z0-9]+">>, <<"_">>, [global, {return, binary}]),
    <<"lyne_", (string:trim(Clean, both, "_"))/binary, "_*">>.

installed(Cfg, Name) ->
    filelib:is_regular(filename:join(components_dir(Cfg), unicode:characters_to_list(file_name(Name)) ++ ".lyne")).

%% Copies a kit component into the app; the file's path
add(Name, Cfg, Overwrite) ->
    case [C || C <- catalog(), string:lowercase(maps:get(<<"name">>, C)) =:= string:lowercase(Name)
                                 orelse maps:get(<<"file">>, C) =:= string:lowercase(Name)] of
        [#{<<"file">> := F}] ->
            {ok, Path} = lyn_package:file(["priv", "kit", binary_to_list(F) ++ ".lyne"]),
            {ok, Source} = file:read_file(Path),
            write_component(F, Source, Cfg, Overwrite);
        [] ->
            error({ui_kit, <<"Unknown UI component '", Name/binary, "'. Available: ",
                             (iolist_to_binary(lists:join(<<", ">>, [maps:get(<<"name">>, C) || C <- catalog()])))/binary>>})
    end.

%% A project file as a `lyn-ui/v1` bundle
export(File, Meta) ->
    {ok, Source} = file:read_file(File),
    Compiled = lyn_file_compiler:compile_source(Source, #{file => unicode:characters_to_binary(File)}),
    Names = [maps:get(name, C) || C <- maps:get(components, maps:get(meta, Compiled))],
    Names =:= [] andalso error({ui_kit, <<"No Lyn components found in ", (unicode:characters_to_binary(filename:basename(File)))/binary>>}),
    Name = file_name(maps:get(name, Meta, unicode:characters_to_binary(filename:basename(File, ".lyne")))),
    Needs = needs(Compiled),
    (case Needs of [] -> #{}; _ -> #{<<"requires">> => Needs} end)#{
        <<"schema">> => ?SCHEMA,
        <<"name">> => Name,
        <<"version">> => maps:get(version, Meta, <<"1.0.0">>),
        <<"description">> => maps:get(description, Meta, <<"Shareable Lyn UI component (", Name/binary, ")">>),
        <<"author">> => maps:get(author, Meta, <<>>),
        <<"license">> => maps:get(license, Meta, <<"MIT">>),
        <<"tags">> => maps:get(tags, Meta, [<<"lyn-ui">>]),
        <<"components">> => Names,
        <<"source">> => Source
    }.

%% The components that a file uses and doesn't have itself
needs(#{meta := #{tags := Tags, components := Components}}) ->
    Own = [N || #{name := Name} <- Components, N <- [Name, lyn_component_registry:to_pascal(Name)]],
    lists:usort([T || {T, _} <- Tags, not lists:member(T, Own)]).

%% Installs a bundle (its JSON text); the file's path
install(Json, Cfg, Overwrite) ->
    Bundle = case lyn_json:within_depth(Json, 32) andalso lyn_json:decode_safe(Json) of
        {ok, B} when is_map(B) -> B;
        _ -> error({ui_kit, <<"Invalid .lyn-ui.json bundle: not a JSON object">>})
    end,
    maps:get(<<"schema">>, Bundle, undefined) =:= ?SCHEMA
        orelse error({ui_kit, <<"Unsupported UI bundle schema (expected ", ?SCHEMA/binary, ")">>}),
    [Name0, Source] = [case maps:get(K, Bundle, null) of
                           null -> <<>>;
                           V when is_binary(V) -> V;
                           _ -> error({ui_kit, <<"The UI bundle's \"", K/binary, "\" must be text">>})
                       end || K <- [<<"name">>, <<"source">>]],
    Name = file_name(Name0),
    Source =:= <<>> andalso error({ui_kit, <<"UI bundle is missing component source">>}),
    write_component(Name, Source, Cfg, Overwrite).

write_component(Name0, Source0, Cfg, Overwrite) ->
    Name = file_name(Name0),
    Source = without_module_line(Source0),
    Dir = components_dir(Cfg),
    Path = filename:join(Dir, unicode:characters_to_list(Name) ++ ".lyne"),
    byte_size(Source) > ?MAX_SOURCE andalso
        error({ui_kit, <<Name/binary, " is larger than 200,000 bytes, the most a component to install may have">>}),
    %% It has to compile before it goes into the app
    Compiled = try lyn_file_compiler:compile_source(Source, #{file => unicode:characters_to_binary(Path), root => Cfg#lyn_config.root})
    catch throw:{lyn_compile_error, Err} ->
        error({ui_kit, <<"The component doesn't compile: ", (lyn_compile_error:format(Err))/binary>>})
    end,
    case [N || N <- needs(Compiled), lyn_component_registry:get(N) =:= undefined, not installed(Cfg, N)] of
        [] -> ok;
        Missing -> error({ui_kit, iolist_to_binary([Name, <<" needs ">>, lists:join(<<", ">>, Missing),
                                                    <<", which this project doesn't have: install that first">>])})
    end,
    case file:read_link_info(Path) of
        {ok, #file_info{type = symlink}} -> error({ui_kit, <<(unicode:characters_to_binary(Path))/binary, " is a symbolic link; not writing through it">>});
        _ -> ok
    end,
    %% Without Overwrite the file is made only if it isn't there, so of two adds at once one is told it is
    Written = case filelib:ensure_dir(Path) of
        ok when Overwrite -> file:write_file(Path, Source);
        ok ->
            case file:open(Path, [write, exclusive, binary, raw]) of
                {ok, Fd} -> try file:write(Fd, Source) after file:close(Fd) end;
                {error, eexist} -> error({ui_kit, <<"Component already exists: ", (rel(Cfg, Path))/binary, " (tick Overwrite to replace it)">>});
                Error -> Error
            end;
        Error -> Error
    end,
    case Written of
        ok -> Path;
        {error, Why} -> error({ui_kit, iolist_to_binary(["Could not write ", rel(Cfg, Path), ": ", file:format_error(Why)])})
    end.

without_module_line(Source) ->
    re:replace(Source, <<"^\\s*-module\\([^)]*\\)\\.[ \\t]*\\R?">>, <<>>, [multiline, {return, binary}]).

%% `DataTable`, `data_table` and `data-table` are all `data_table`
file_name(Name0) ->
    Name = unicode:characters_to_binary(Name0),
    binary:match(Name, [<<"/">>, <<"\\">>, <<"..">>]) =:= nomatch
        orelse error({ui_kit, <<"Invalid component name: '", Name/binary, "'">>}),
    Snake = string:lowercase(re:replace(Name, <<"([a-z0-9])([A-Z])">>, <<"\\1_\\2">>, [global, {return, binary}])),
    Clean = string:trim(re:replace(Snake, <<"[^a-z0-9_]+">>, <<"_">>, [global, {return, binary}]), both, "_"),
    case re:run(Clean, <<"^[a-z][a-z0-9_]*$">>) of
        nomatch -> error({ui_kit, <<"Invalid component name: '", Name/binary, "'">>});
        _ -> Clean
    end.

rel(#lyn_config{root = Root}, Path) ->
    P = unicode:characters_to_binary(Path),
    case string:prefix(P, <<Root/binary, "/">>) of nomatch -> P; R -> R end.

%% ---------------------------------------------------------------------------------------------
%% Components from GitHub

default_repo() -> lyn_port_info:components_repo().

%% Tests answer the requests themselves: `fun(Url) -> {Status, Body} end`
set_fetcher(undefined) -> persistent_term:erase({?MODULE, fetcher}), ok;
set_fetcher(Fun) when is_function(Fun, 1) -> persistent_term:put({?MODULE, fetcher}, Fun), ok.

remote_list(Repo0, Branch0, CacheDir, Refresh) ->
    Repo = valid_repo(Repo0),
    Branch = valid_branch(Branch0),
    CacheFile = filename:join(CacheDir, "remote-ui-" ++ binary_to_list(binary:encode_hex(crypto:hash(sha256, <<Repo/binary, "@", Branch/binary>>), lowercase)) ++ ".json"),
    Now = erlang:system_time(second),
    Cached = case Refresh of
        true -> none;
        false ->
            case file:read_file_info(CacheFile, [{time, posix}]) of
                {ok, #file_info{mtime = M}} when Now - M < ?CACHE_TTL ->
                    case file:read_file(CacheFile) of
                        {ok, Bin} -> case lyn_json:decode_safe(Bin) of {ok, #{<<"items">> := L} = D0} when is_list(L) -> D0#{<<"cached">> => true}; _ -> none end;
                        _ -> none
                    end;
                _ -> none
            end
    end,
    case Cached of
        none ->
            Result = fresh_list(Repo, Branch),
            _ = filelib:ensure_dir(CacheFile),
            _ = file:write_file(CacheFile, lyn_json:encode(Result)),
            Result;
        Hit -> Hit
    end.

fresh_list(Repo, Branch) ->
    case resolve_commit(Repo, Branch) of
        undefined -> finalize(Repo, Branch, <<"github">>, [], null);
        Commit ->
            case fetch(raw_url(Repo, Commit, <<"registry.json">>)) of
                {200, Body} ->
                    case lyn_json:decode_safe(Body) of
                        {ok, Data} when is_map(Data); is_list(Data) ->
                            Raw = case Data of #{<<"components">> := L} when is_list(L) -> L; L when is_list(L) -> L; _ -> [] end,
                            finalize(Repo, Branch, <<"registry.json">>, [I || E <- Raw, I <- [registry_item(E, Repo, Commit)], I =/= skip], Commit);
                        _ -> tree_list(Repo, Branch, Commit)
                    end;
                _ -> tree_list(Repo, Branch, Commit)
            end
    end.

registry_item(#{<<"file">> := File0} = E, Repo, Commit) when is_binary(File0) ->
    File = string:trim(File0, leading, "/"),
    case component_file(File) of
        false -> skip;
        true ->
            Asset = fun(K) -> case maps:get(K, E, null) of V when is_binary(V) -> F = string:trim(V, leading, "/"), case asset_file(F) of true -> F; false -> null end; _ -> null end end,
            Image = case maps:get(<<"image">>, E, null) of
                V when is_binary(V) -> I = string:trim(V, leading, "/"), case image_file(I) of true -> I; false -> null end;
                _ -> null
            end,
            Contrib = case maps:get(<<"contributor">>, E, #{}) of C when is_map(C) -> C; _ -> #{} end,
            Owner = hd(binary:split(Repo, <<"/">>)),
            %% (what isn't text or a number is as if it weren't there; the first one that is counts)
            Text = fun(Values, Default) -> hd([T || V <- Values, T <- [said(V)], T =/= none] ++ [Default]) end,
            From = fun(M, K) -> maps:get(K, M, null) end,
            #{
                <<"name">> => Text([From(E, <<"name">>)], base_name(File)),
                <<"version">> => Text([From(E, <<"version">>)], <<"1.0.0">>),
                <<"description">> => Text([From(E, <<"description">>)], <<>>),
                <<"category">> => Text([From(E, <<"category">>)], <<"General">>),
                <<"author">> => Text([From(Contrib, <<"name">>), From(E, <<"author">>)], Owner),
                <<"website">> => http_url(Text([From(Contrib, <<"website">>), From(E, <<"website">>)], <<>>)),
                <<"contributedAt">> => Text([From(Contrib, <<"date">>), From(E, <<"contributedAt">>), From(E, <<"date">>)], <<>>),
                <<"tags">> => [T || V <- case From(E, <<"tags">>) of L when is_list(L) -> L; _ -> [] end, T <- [said(V)], T =/= none, T =/= <<>>],
                <<"file">> => File,
                <<"demo">> => Asset(<<"demo">>),
                <<"docs">> => Asset(<<"docs">>),
                <<"faq">> => Asset(<<"faq">>),
                <<"image">> => Image,
                <<"imageUrl">> => case Image of null -> null; _ -> raw_url(Repo, Commit, Image) end,
                <<"kind">> => kind(File)
            }
    end;
registry_item(_, _, _) -> skip.

said(V) when is_binary(V) -> V;
said(V) when is_integer(V) -> integer_to_binary(V);
said(V) when is_float(V) -> float_to_binary(V, [short]);
said(_) -> none.

tree_list(Repo, Branch, Commit) ->
    case fetch(<<"https://api.github.com/repos/", Repo/binary, "/git/trees/", Commit/binary, "?recursive=1">>) of
        {S, _} when S =:= 404; S =:= 409 -> finalize(Repo, Branch, <<"github">>, [], Commit);
        {200, Body} ->
            Blobs = case lyn_json:decode_safe(Body) of
                {ok, #{<<"tree">> := T}} when is_list(T) -> [P || #{<<"type">> := <<"blob">>, <<"path">> := P} <- T, is_binary(P)];
                _ -> []
            end,
            {Grouped, Standalone} = lists:foldl(fun(P, {G, S}) -> group(P, G, S) end, {#{}, []}, Blobs),
            Owner = hd(binary:split(Repo, <<"/">>)),
            Items = [begin
                         Tags = [string:lowercase(Cat), case kind(F) of <<"bundle">> -> <<"bundle">>; _ -> <<"lyn">> end]
                             ++ [T || {T, V} <- [{<<"demo">>, Demo}, {<<"docs">>, Docs}, {<<"faq">>, Faq}], V =/= null],
                         #{<<"name">> => N, <<"version">> => <<"1.0.0">>, <<"description">> => <<"Component package from ", Repo/binary>>,
                           <<"category">> => Cat, <<"author">> => Owner, <<"website">> => <<"https://github.com/", Owner/binary>>,
                           <<"contributedAt">> => <<>>, <<"tags">> => lists:usort(Tags), <<"file">> => F, <<"demo">> => Demo,
                           <<"docs">> => Docs, <<"faq">> => Faq, <<"image">> => Img,
                           <<"imageUrl">> => case Img of null -> null; _ -> raw_url(Repo, Commit, Img) end, <<"kind">> => kind(F)}
                     end || {_, #{name := N, category := Cat, file := F, demo := Demo, docs := Docs, faq := Faq, image := Img}} <- lists:sort(maps:to_list(Grouped)), F =/= null]
                ++ [begin
                        Dir = filename:dirname(F),
                        Cat = case Dir of <<".">> -> <<"General">>; _ -> titlecase(filename:basename(Dir)) end,
                        #{<<"name">> => base_name(F), <<"version">> => <<"1.0.0">>, <<"description">> => <<"Component from ", Repo/binary, " (", F/binary, ")">>,
                          <<"category">> => Cat, <<"author">> => Owner, <<"website">> => <<"https://github.com/", Owner/binary>>,
                          <<"contributedAt">> => <<>>, <<"tags">> => [string:lowercase(Cat), kind_tag(F)], <<"file">> => F,
                          <<"demo">> => null, <<"docs">> => null, <<"faq">> => null, <<"image">> => null, <<"imageUrl">> => null,
                          <<"kind">> => kind(F)}
                    end || F <- lists:reverse(Standalone)],
            finalize(Repo, Branch, <<"github-tree">>, Items, Commit);
        {S, _} -> error({ui_kit, iolist_to_binary(io_lib:format("Could not query GitHub repository ~ts (HTTP ~p)", [Repo, S]))})
    end.

group(Path, G, S) ->
    case re:run(Path, <<"^components/([A-Za-z0-9_-]+)/([A-Za-z0-9_-]+)/(component|demo|docs|faq|preview)/(.+)$">>, [{capture, all_but_first, binary}]) of
        {match, [Cat0, Name, Section, _]} ->
            Cat = titlecase(re:replace(Cat0, <<"[-_]">>, <<" ">>, [global, {return, binary}])),
            {put_section(<<Cat/binary, "/", Name/binary>>, Name, Cat, Section, Path, G), S};
        nomatch ->
            case re:run(Path, <<"^(?:components/)?([A-Za-z0-9_-]+)/(component|demo|docs|faq|preview)/(.+)$">>, [{capture, all_but_first, binary}]) of
                {match, [Name, Section, _]} -> {put_section(Name, Name, <<"Components">>, Section, Path, G), S};
                nomatch ->
                    case component_file(Path) of
                        true -> {G, [Path | S]};
                        false -> {G, S}
                    end
            end
    end.

put_section(Key, Name, Cat, Section, Path, G) ->
    E = maps:get(Key, G, #{name => Name, category => Cat, file => null, demo => null, docs => null, faq => null, image => null}),
    {Field, Ok} = case Section of
        <<"component">> -> {file, component_file(Path)};
        <<"demo">> -> {demo, asset_file(Path)};
        <<"docs">> -> {docs, asset_file(Path)};
        <<"faq">> -> {faq, asset_file(Path)};
        <<"preview">> -> {image, image_file(Path)}
    end,
    case Ok andalso maps:get(Field, E) =:= null of
        true -> G#{Key => E#{Field => Path}};
        false -> G#{Key => E}
    end.

finalize(Repo, Branch, Source, Items, Commit) ->
    #{
        <<"repo">> => Repo,
        <<"branch">> => Branch,
        <<"commit">> => Commit,
        <<"source">> => Source,
        <<"empty">> => Items =:= [],
        <<"cached">> => false,
        <<"categories">> => lists:usort([C || #{<<"category">> := C} <- Items, C =/= <<>>]),
        <<"tags">> => lists:usort([string:lowercase(string:trim(T)) || #{<<"tags">> := Ts} <- Items, T <- Ts, string:trim(T) =/= <<>>]),
        <<"items">> => Items
    }.

%% A file's source, read at the commit the branch points at (a commit SHA is used as it is)
remote_preview(File0, Repo0, Branch0) ->
    Repo = valid_repo(Repo0),
    Branch = valid_branch(Branch0),
    File = string:trim(File0, leading, "/"),
    asset_file(File) orelse error({ui_kit, <<"Invalid remote component file path: '", File/binary, "'">>}),
    Commit = case resolve_commit(Repo, Branch) of
        undefined -> error({ui_kit, <<Repo/binary, " has no branch or commit '", Branch/binary, "'">>});
        C -> C
    end,
    Url = raw_url(Repo, Commit, File),
    Body = case file_at(Url, Repo, Commit, File) of
        {200, B} -> B;
        {S, _} -> error({ui_kit, iolist_to_binary(io_lib:format("Could not fetch ~ts from ~ts (HTTP ~p)", [File, Repo, S]))})
    end,
    Pinned = #{<<"repo">> => Repo, <<"branch">> => Branch, <<"commit">> => Commit, <<"url">> => Url,
               <<"sha256">> => binary:encode_hex(crypto:hash(sha256, Body), lowercase)},
    case kind(File) of
        <<"bundle">> ->
            {Src, Bundle} = case lyn_json:decode_safe(Body) of
                {ok, #{<<"source">> := S0} = Bd} when is_binary(S0) -> {S0, Bd};
                {ok, Bd} when is_map(Bd) -> {Body, Bd};
                _ -> {Body, null}
            end,
            Pinned#{<<"file">> => File, <<"kind">> => <<"bundle">>, <<"source">> => Src, <<"bundle">> => Bundle, <<"raw">> => Body};
        K ->
            Pinned#{<<"file">> => File, <<"kind">> => K, <<"source">> => Body, <<"bundle">> => null}
    end.

%% (when raw.githubusercontent.com has trouble, GitHub's own API has the file too)
file_at(Url, Repo, Commit, File) ->
    case fetch(Url) of
        {S, _} = Failed when S >= 500 ->
            Api = [<<"https://api.github.com/repos/">>, Repo, <<"/contents/">>, url_path(File), <<"?ref=">>, Commit],
            try
                {200, Json} = fetch(iolist_to_binary(Api)),
                {ok, #{<<"content">> := Content}} = lyn_json:decode_safe(Json),
                {200, base64:decode(Content)}
            catch _:_ -> Failed
            end;
        Answer -> Answer
    end.

%% Installs the file as it is at `Commit` (or where the branch points now); checks it against lyn-ui.lock.json
remote_install(File0, Repo, Branch, Commit, {Cfg, Overwrite}) ->
    File = string:trim(File0, leading, "/"),
    component_file(File) orelse error({ui_kit, <<"Only .lyne or .lyn-ui.json component files can be installed: '", File/binary, "'">>}),
    Ref = case Commit of undefined -> Branch; _ -> Commit end,
    Preview = (remote_preview(File, Repo, Ref))#{<<"branch">> => valid_branch(Branch)},
    #{<<"repo">> := R, <<"commit">> := C, <<"sha256">> := Sha} = Preview,
    LockFile = filename:join(unicode:characters_to_list(Cfg#lyn_config.root), ?LOCK_FILE),
    [error({ui_kit, <<File/binary, " from ", R/binary, "@", C/binary, " doesn't match the sha256 in lyn-ui.lock.json: the download was changed on the way, nothing was installed">>})
     || E <- maps:values(maps:get(<<"components">>, read_lock(LockFile))), is_map(E),
        maps:get(<<"repo">>, E, undefined) =:= R, maps:get(<<"file">>, E, undefined) =:= File,
        maps:get(<<"commit">>, E, undefined) =:= C, maps:get(<<"sourceSha256">>, E, undefined) =/= Sha],
    Path = case maps:get(<<"kind">>, Preview) of
        <<"bundle">> -> install(maps:get(<<"raw">>, Preview), Cfg, Overwrite);
        _ -> write_component(base_name(File), maps:get(<<"source">>, Preview), Cfg, Overwrite)
    end,
    {ok, Written} = file:read_file(Path),
    Installed = #{
        <<"repo">> => R, <<"branch">> => maps:get(<<"branch">>, Preview), <<"commit">> => C, <<"file">> => File,
        <<"url">> => maps:get(<<"url">>, Preview), <<"sourceSha256">> => Sha,
        <<"sha256">> => binary:encode_hex(crypto:hash(sha256, Written), lowercase),
        <<"installedAt">> => list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}]))
    },
    record(LockFile, rel(Cfg, Path), Installed, Cfg),
    Installed#{<<"path">> => Path}.

%% Adds an entry to the lock file as it is now: another install may have added its own since this one read it. The
%% file is replaced by a whole one, so nobody reads half of it.
record(LockFile, Key, Entry, Cfg) ->
    global:trans({{?MODULE, LockFile}, self()}, fun() ->
        #{<<"components">> := Components} = Lock = read_lock(LockFile),
        New = LockFile ++ "." ++ os:getpid() ++ ".tmp",
        Text = [lyn_json:encode_pretty(Lock#{<<"components">> => Components#{Key => Entry}}), $\n],
        Done = case file:write_file(New, Text) of
            ok -> file:rename(New, LockFile);
            Failed -> Failed
        end,
        case Done of
            ok -> ok;
            {error, Why} ->
                _ = file:delete(New),
                error({ui_kit, iolist_to_binary(["Installed ", Key, ", but could not write ", rel(Cfg, LockFile), ": ", file:format_error(Why)])})
        end
    end, [node()]).

%% (never replaced when it can't be read: it is the record of what was installed)
read_lock(File) ->
    case file:read_file(File) of
        {ok, Bin} ->
            case lyn_bytes:trim(Bin) =/= <<>> andalso lyn_json:decode_safe(Bin) of
                {ok, #{<<"components">> := Components} = Lock} when is_map(Components) -> Lock#{<<"lockfileVersion">> => 1};
                false -> #{<<"lockfileVersion">> => 1, <<"components">> => #{}};
                _ -> error({ui_kit, <<?LOCK_FILE, " is not a Lyn UI lock file">>})
            end;
        {error, enoent} -> #{<<"lockfileVersion">> => 1, <<"components">> => #{}};
        {error, Why} -> error({ui_kit, iolist_to_binary(["Cannot read ", ?LOCK_FILE, ": ", file:format_error(Why)])})
    end.

resolve_commit(Repo, Branch) ->
    case is_commit(Branch) of
        true -> string:lowercase(Branch);
        false ->
            Key = {?MODULE, commit, Repo, Branch},
            Now = erlang:system_time(second),
            case persistent_term:get(Key, undefined) of
                {Sha, At} when Now - At < 60 -> Sha;
                _ ->
                    case fetch(<<"https://api.github.com/repos/", Repo/binary, "/commits/", Branch/binary>>) of
                        {S, _} when S =:= 404; S =:= 409; S =:= 422 -> undefined;
                        {S, _} when S =:= 301; S =:= 302; S =:= 307; S =:= 308 ->
                            error({ui_kit, <<Repo/binary, " has moved on GitHub: use its current owner/name">>});
                        {200, Body} ->
                            case lyn_json:decode_safe(Body) of
                                {ok, #{<<"sha">> := Sha0}} when is_binary(Sha0) ->
                                    is_commit(Sha0) orelse error({ui_kit, <<"Could not resolve ", Repo/binary, "@", Branch/binary, " to a commit">>}),
                                    Sha = string:lowercase(Sha0),
                                    persistent_term:put(Key, {Sha, Now}),
                                    Sha;
                                _ -> error({ui_kit, <<"Could not resolve ", Repo/binary, "@", Branch/binary, " to a commit">>})
                            end;
                        {S, _} ->
                            error({ui_kit, iolist_to_binary(io_lib:format("Could not resolve ~ts@~ts to a commit (HTTP ~p)", [Repo, Branch, S]))})
                    end
            end
    end.

fetch(Url) ->
    case persistent_term:get({?MODULE, fetcher}, undefined) of
        Fun when is_function(Fun, 1) ->
            %% (tests stand in for GitHub with a fun; it fails as GitHub can)
            case (try Fun(Url) catch C:R -> {error, {C, R}} end) of
                {S, B} when is_integer(S), is_binary(B) -> {S, B};
                {error, Why} -> error({ui_kit, iolist_to_binary(io_lib:format("Could not reach GitHub: ~0tp", [Why]))});
                Other -> error({ui_kit, iolist_to_binary(io_lib:format("Could not reach GitHub: ~0tp", [Other]))})
            end;
        undefined ->
            Headers = #{<<"user-agent">> => <<"lyn-erlang-studio">>, <<"accept">> => <<"application/vnd.github+json, */*">>},
            case lyn_outbound:get(Url, Headers) of
                {ok, #{status := S, body := B}} when byte_size(B) =< ?MAX_BYTES -> {S, B};
                {ok, #{status := _}} -> error({ui_kit, <<"The file is larger than 5 MB">>});
                {error, Why} -> error({ui_kit, iolist_to_binary(io_lib:format("Could not reach GitHub: ~0tp", [Why]))})
            end
    end.

raw_url(Repo, Ref, File) ->
    iolist_to_binary([<<"https://raw.githubusercontent.com/">>, Repo, $/, Ref, $/, url_path(File)]).

url_path(File) -> lists:join(<<"/">>, [uri_string:quote(P) || P <- binary:split(File, <<"/">>, [global])]).

valid_repo(Repo0) ->
    Repo = string:trim(to_text(Repo0)),
    case re:run(Repo, <<"^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$">>) of
        {match, _} when Repo =/= <<"lyn-framework/components">> ->
            case binary:match(Repo, <<"..">>) of nomatch -> Repo; _ -> error({ui_kit, <<"Invalid repository: '", Repo/binary, "'">>}) end;
        _ -> error({ui_kit, <<"Invalid repository (owner/name): '", Repo/binary, "'">>})
    end.

valid_branch(Branch0) ->
    Branch = string:trim(to_text(Branch0)),
    case re:run(Branch, <<"^[A-Za-z0-9._/-]{1,100}$">>) =/= nomatch andalso binary:match(Branch, <<"..">>) =:= nomatch
         andalso not lists:member(binary:first(Branch), [$/, $-, $.]) of
        true -> Branch;
        false -> error({ui_kit, <<"Invalid branch: '", Branch/binary, "'">>})
    end.

is_commit(Ref) -> re:run(Ref, <<"^(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})$">>) =/= nomatch.

safe_path(F) ->
    F =/= <<>> andalso binary:match(F, [<<"..">>, <<"\\">>, <<0>>, <<"?">>, <<"#">>]) =:= nomatch
        andalso binary:first(F) =/= $/.

component_file(F) -> safe_path(F) andalso (suffix(F, ?EXT) orelse suffix(F, ?BUNDLE_EXT)).
asset_file(F) -> component_file(F) orelse (safe_path(F) andalso suffix(F, <<".md">>)).
image_file(F) -> safe_path(F) andalso lists:any(fun(E) -> suffix(string:lowercase(F), E) end, [<<".png">>, <<".jpg">>, <<".jpeg">>, <<".gif">>, <<".webp">>, <<".svg">>]).

kind(F) ->
    case {suffix(F, ?BUNDLE_EXT), suffix(F, <<".md">>)} of
        {true, _} -> <<"bundle">>;
        {_, true} -> <<"markdown">>;
        _ -> <<"lyn">>
    end.

kind_tag(F) -> case kind(F) of <<"bundle">> -> <<"bundle">>; _ -> <<"lyn">> end.

base_name(F) ->
    B = filename:basename(F),
    case suffix(B, ?BUNDLE_EXT) of
        true -> binary:part(B, 0, byte_size(B) - byte_size(?BUNDLE_EXT));
        false -> filename:basename(B, ?EXT)
    end.

http_url(U) when is_binary(U) ->
    case lyn_bytes:parse_uri(U) of
        #{scheme := S, host := H} when (S =:= <<"https">> orelse S =:= <<"http">>), H =/= <<>> -> U;
        _ -> null
    end;
http_url(_) -> null.

titlecase(<<C, R/binary>>) when C >= $a, C =< $z -> <<(C - 32), R/binary>>;
titlecase(B) -> B.

suffix(Bin, S) ->
    byte_size(Bin) >= byte_size(S) andalso binary:part(Bin, byte_size(Bin) - byte_size(S), byte_size(S)) =:= S.

to_text(B) when is_binary(B) -> B;
to_text(N) when is_integer(N) -> integer_to_binary(N);
to_text(L) when is_list(L) -> unicode:characters_to_binary(L);
to_text(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_text(_) -> <<>>.
