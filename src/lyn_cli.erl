-module(lyn_cli).

%% The `lyne` command: ?COMMANDS below has them all, with their options; `lyne help` prints them (print_help/0).

-include("lyn.hrl").

-export([
    main/1
]).

main([]) ->
    print_help();
main(Args) ->
    plain_log(),
    try run(Args)
    catch throw:{lyn_compile_error, Err} ->
        Errors = lyn_compile_error:all(Err),
        [io:format(standard_error, "ERROR: ~ts~n", [lyn_compile_error:format(E)]) || E <- Errors],
        io:format(standard_error, "lyne: ~p error(s); nothing was started.~n", [length(Errors)]),
        halt(1);
    error:{lyn_config_error, Why} ->
        stop("~ts", [Why]);
    %% (one line: Erlang's own report of it is a long one, with a crash dump beside it)
    Class:Reason ->
        stop("~ts", [lyn_mask:reason(Class, Reason)])
    end.

%% Every command: what it takes besides a folder, and its options
-define(COMMANDS, #{
    "new" => {name, [ext, preset]},
    "dev" => {none, [port, host, prod]}, "serve" => {none, [port, host, prod]},
    "check" => {none, []}, "build" => {none, [out]},
    "migrate" => {none, []}, "migrate:rollback" => {none, [steps]}, "migrate:status" => {none, []},
    "make:page" => {name, []}, "make:component" => {name, []}, "make:model" => {name, []}, "make:migration" => {name, []},
    "make:crud" => {name, [fields, virtual, auth, public, force]},
    "ui:list" => {none, []}, "ui:add" => {names, [all, force]},
    "schedule:list" => {none, []}, "schedule:run" => {none, []}, "schedule:work" => {none, []},
    "queue:work" => {none, [queue]}, "queue:failed" => {none, []},
    "services:start" => {none, []}, "lsp" => {any, []}, "version" => {none, []}, "help" => {any, []}
}).

%% One line before what went wrong, as elsewhere, not Erlang's "=ERROR REPORT===="
plain_log() ->
    logger:update_formatter_config(default, #{legacy_header => false, single_line => false, template => [time, " ", level, ": ", msg, "\n"]}).

run(["--help" | _]) -> print_help();
run(["-h" | _]) -> print_help();
run(["--version" | _]) -> run("version", #{});
run(["help" | _]) -> print_help();
run(["lsp" | _]) -> lyn_lsp:start();
run([Command | Args]) ->
    case maps:find(Command, ?COMMANDS) of
        error -> stop("there is no command ~ts (see ~ts help)", [Command, lyn_starter:command()]);
        {ok, {Takes, Allowed}} ->
            case lists:any(fun(A) -> A =:= "--help" orelse A =:= "-h" end, Args) of
                true -> print_help();
                false -> run(Command, words(Command, Takes, parse_opts(Args, Command, Allowed, #{words => []})))
            end
    end.

run("version", _) -> io:format("Lyn Erlang v~s (OTP ~s)~n", [?LYN_VERSION, erlang:system_info(otp_release)]);
run("new", Opts) -> cmd_new(maps:get(name, Opts), Opts);
run("dev", Opts) -> cmd_serve(Opts, true);
run("serve", Opts) -> cmd_serve(Opts, false);
run("check", Opts) -> cmd_check(app_dir(Opts));
run("build", Opts) -> cmd_build(Opts#{dir => app_dir(Opts)});
run("migrate", Opts) -> cmd_migrate(Opts);
run("migrate:rollback", Opts) -> cmd_migrate_rollback(Opts);
run("migrate:status", Opts) -> cmd_migrate_status(Opts);
run("make:page", #{name := Name} = Opts) -> cmd_make_page(Name, Opts);
run("make:component", #{name := Name} = Opts) -> cmd_make_component(Name, Opts);
run("make:model", #{name := Name} = Opts) -> cmd_make_model(Name, Opts);
run("make:migration", #{name := Name} = Opts) -> cmd_make_migration(Name, Opts);
run("make:crud", #{name := Name} = Opts) -> cmd_make_crud(Name, Opts);
run("ui:list", Opts) -> cmd_ui_list(Opts);
run("ui:add", Opts) -> cmd_ui_add(Opts);
run("queue:work", Opts) -> cmd_queue_work(Opts);
run("queue:failed", Opts) -> cmd_queue_failed(Opts);
run("schedule:list", Opts) ->
    _ = app(Opts),
    case lyn_schedule:tasks() of
        [] -> io:format("No scheduled tasks~n");
        Tasks -> [io:format("~ts  ~ts~n", [Cron, Name]) || #{name := Name, cron := Cron} <- Tasks]
    end;
run("schedule:run", Opts) ->
    _ = app(Opts),
    Res = lyn_schedule:run_due(),
    Failed = [io:format(standard_error, "~ts failed: ~ts~n", [N, lyn_mask:reason(C, R)]) || {error, N, {C, R}} <- Res],
    case lyn_schedule:tasks() of
        [] -> io:format("No scheduled tasks~n");
        _ -> io:format("Executed ~p scheduled tasks~n", [length(Res) - length(Failed)])
    end,
    Failed =:= [] orelse halt(1);
run("schedule:work", Opts) ->
    _ = app(Opts),
    lyn_schedule:work();
run("services:start", Opts) ->
    Cfg = lyn_config:load_file(app_dir(Opts)),
    {ok, Started} = lyn_service:start_all(Cfg),
    maps:foreach(fun(K, #{url := U}) -> io:format("[lyn-service] ~ts -> ~ts~n", [K, U]) end, Started),
    [io:format("[lyn-service] ~ts runs at ~ts, on another computer: not started here~n", [K, lyn_service:remote_url(K)])
        || K <- maps:keys(Cfg#lyn_config.services), not is_map_key(K, Started)],
    timer:sleep(infinity).

%% What stands beside the options: a name first where the command takes one, then the app's folder
words(_, none, #{words := []} = Opts) -> Opts;
words(_, none, #{words := [Dir]} = Opts) -> Opts#{dir => filename:absname(Dir, caller_cwd())};
words("new", name, #{words := [Name]} = Opts) -> Opts#{name => Name};
words(Command, name, #{words := []}) when Command =:= "new" -> stop("say how the folder is called: ~ts new my-app", [lyn_starter:command()]);
words(Command, name, #{words := []}) -> stop("~ts needs a name (see ~ts help)", [Command, lyn_starter:command()]);
words(Command, name, #{words := [Name | Rest]} = Opts) when Command =/= "new" -> (words(Command, none, Opts#{words => Rest}))#{name => Name};
%% (components, and the app's folder if the last one is a folder)
words(_, names, #{words := Words} = Opts) ->
    Last = case Words of [] -> ""; _ -> filename:absname(lists:last(Words), caller_cwd()) end,
    case Last =/= "" andalso filelib:is_dir(Last) of
        true -> Opts#{words => lists:droplast(Words), dir => Last};
        false -> Opts
    end;
words(Command, _, #{words := Words}) ->
    stop("~ts takes less than this: ~ts (see ~ts help)", [Command, lists:join(" ", Words), lyn_starter:command()]).

caller_cwd() ->
    case os:getenv("LYN_CALLER_CWD") of
        Set when is_list(Set), Set =/= "" -> Set;
        _ -> {ok, D} = file:get_cwd(), D
    end.

%% The folder of the app: the one that was named, or the one the command was started in, or the nearest above it with a
%% lyn.json. (An app may have none: then it is a folder with ui/ in it.)
app_dir(Opts) ->
    Dir = maps:get(dir, Opts, caller_cwd()),
    filelib:is_dir(Dir) orelse stop("there is no folder ~ts", [Dir]),
    case with_settings(Dir) of
        none ->
            filelib:is_dir(filename:join(Dir, "ui")) orelse filelib:is_regular(filename:join([Dir, "app", "bootstrap.erl"]))
                orelse stop("There is no lyn.json in ~ts or above: ~ts new my-app makes an app", [Dir, lyn_starter:command()]),
            Dir;
        Found -> Found
    end.

with_settings(Dir) ->
    case {filelib:is_regular(filename:join(Dir, "lyn.json")), filename:dirname(Dir)} of
        {true, _} -> Dir;
        {false, Dir} -> none;
        {false, Above} -> with_settings(Above)
    end.

config(Opts) -> lyn_config:load_file(app_dir(Opts)).

%% The standard layout of every Lyn port (docs/project-structure.md), with the files of a preset (lyn_starter)
cmd_new(Dir0, Opts) ->
    Dir = filename:absname(Dir0, caller_cwd()),
    %% As in every port: a new folder, or an empty one; never into a project or someone's files
    case file:list_dir(Dir) of
        {ok, Files} when Files =/= [], Files =/= [".git"] -> stop("~ts is there already and isn't empty: choose another folder", [Dir]);
        {error, enotdir} -> stop("~ts is a file", [Dir]);
        _ -> ok
    end,
    case filelib:ensure_path(Dir) of
        ok -> ok;
        {error, Why} -> stop("can't make ~ts: ~ts", [Dir, file:format_error(Why)])
    end,
    Preset = maps:get(preset, Opts, hd(lyn_starter:presets())),
    ok = lyn_starter:create(Dir, Preset, app_name(filename:basename(Dir)), maps:get(ext, Opts, hd(lyn_source_file:extensions()))),
    Lyne = lyn_starter:command(),
    Made = case lyn_path:real(Dir) of {ok, Real} -> Real; _ -> Dir end,
    Tables = Preset =/= <<"minimal">>,
    At = "http://127.0.0.1:8080",
    io:format("Created Lyn Erlang app in ~ts~nNext steps:~n  cd ~ts~n", [Made, lyn_starter:shell(Dir0)]),
    Tables andalso io:format("  ~ts migrate~n", [Lyne]),
    io:format("  ~ts dev~nThe app is at ~ts, Studio at ~ts/_lyn/studio~n", [Lyne, At, At]),
    lyn_starter:has_sign_in(Preset) andalso io:format("Make your account at ~ts/register~n", [At]),
    Preset =:= <<"api">> andalso io:format("The API is at ~ts/api/items~n", [At]),
    ok.

%% "my-shop" is "My Shop"
app_name(Base) ->
    Words = [W || W <- string:lexemes(unicode:characters_to_binary(Base), "-_ ."), W =/= <<>>],
    case Words of
        [] -> <<"Lyn App">>;
        _ -> iolist_to_binary(lists:join(<<" ">>, [string:titlecase(W) || W <- Words]))
    end.

cmd_serve(Opts, IsDev) ->
    %% Before the settings are read: production has other defaults, and refuses some things that development allows
    _ = case maps:get(prod, Opts, false) of true -> os:putenv("LYN_ENV", "prod"); false -> ok end,
    Cfg0 = config(Opts),
    IsProd = lyn_config:is_prod(Cfg0),
    case lyn_config:check_production(Cfg0) of
        ok -> ok;
        {error, Why} ->
            io:format(standard_error, "lyne: can't start in production. ~ts~n", [Why]),
            halt(1)
    end,
    Cfg = Cfg0#lyn_config{
        host = to_bin(maps:get(host, Opts, Cfg0#lyn_config.host)),
        port = maps:get(port, Opts, Cfg0#lyn_config.port),
        hot_reload = IsDev andalso (not IsProd) andalso Cfg0#lyn_config.hot_reload,
        studio = IsDev andalso (not IsProd) andalso Cfg0#lyn_config.studio
    },
    Project = lyn_project:load(Cfg),
    try lyn_http_server:start(Project)
    catch
        error:{cannot_start, eaddrinuse} ->
            stop("port ~p on ~ts is in use: is another server running there? Start this one on another port with --port=", [Cfg#lyn_config.port, Cfg#lyn_config.host]);
        error:{cannot_start, Reason} ->
            stop("can't listen on ~ts:~p (~p)", [Cfg#lyn_config.host, Cfg#lyn_config.port, Reason])
    end.

cmd_check(Dir) ->
    Res = lyn_project:check_all(Dir),
    Total = maps:get(total, Res),
    Errors = maps:get(errors, Res),
    lists:foreach(
        fun({_F, Err}) -> io:format(standard_error, "ERROR: ~ts~n", [lyn_compile_error:format(Err)]) end,
        Errors
    ),
    case Errors of
        [] ->
            io:format("Checked ~p .lyne and .lerl files: 0 problems.~n", [Total]);
        _ ->
            io:format(standard_error, "Checked ~p .lyne and .lerl files: ~p error(s).~n", [Total, length(Errors)]),
            halt(1)
    end.

%% Build BOTH browser assets AND a self-contained runnable production server script (`dist/server`)!
cmd_build(Opts) ->
    #{dir := Dir} = Opts,
    OutDir = filename:absname(maps:get(out, Opts, "dist"), Dir),
    Cfg = lyn_config:load_file(Dir),
    case Cfg#lyn_config.problems of
        [] -> ok;
        Problems -> stop("not built: ~ts", [lists:join("; ", Problems)])
    end,
    Project = lyn_project:load(Cfg),
    ok = filelib:ensure_dir(filename:join([OutDir, "assets", "x"])),
    ok = filelib:ensure_dir(filename:join([OutDir, "ebin", "x"])),
    %% 1. Emit prebuilt browser runtime files + combined component JS
    Ver = lyn_browser_runtime:version(),
    lists:foreach(
        fun(Part) ->
            Code = lyn_browser_runtime:script(Part),
            ok = file:write_file(filename:join([OutDir, "assets", binary_to_list(Part) ++ ".js"]), Code)
        end,
        [<<"lyn">>, <<"nav">>, <<"hmr">>]
    ),
    AllJs = iolist_to_binary(lists:join(<<"\n">>, [
        maps:get(js_code, C) || C <- maps:get(compiled, Project), maps:get(js_code, C) =/= <<>>
    ])),
    ok = file:write_file(filename:join([OutDir, "assets", "components.js"]), lyn_browser_runtime:with_components(AllJs, #{})),
    %% 2. Compile every .lyne file to `.beam` inside `dist/ebin/`
    lists:foreach(
        fun(Compiled) ->
            {Mod, Beam} = lyn_file_compiler:beam(Compiled),
            ok = file:write_file(filename:join([OutDir, "ebin", atom_to_list(Mod) ++ ".beam"]), Beam)
        end,
        maps:get(compiled, Project)
    ),
    %% 3. Write standalone runnable production server launcher (`dist/server`)
    PkgRoot = case os:getenv("LYN_PACKAGE_ROOT") of false -> ""; V -> V end,
    %% (the app is the folder dist/ is in, wherever that is moved; one built elsewhere names the app's folder)
    Quoted = fun(Path) -> re:replace(unicode:characters_to_binary(Path), <<"[\\\\\"$`]">>, <<"\\\\&">>, [global, {return, binary}]) end,
    AppRoot = case filename:dirname(OutDir) =:= filename:absname(Dir) of
        true -> <<"$DIR/..">>;
        false -> Quoted(filename:absname(Dir))
    end,
    ServerScript = iolist_to_binary([
        <<"#!/usr/bin/env bash\nset -euo pipefail\n">>,
        <<"DIR=\"$(cd \"$(dirname \"${BASH_SOURCE[0]}\")\" && pwd)\"\n">>,
        <<"LYN_ROOT=\"${LYN_PACKAGE_ROOT:-">>, Quoted(PkgRoot), <<"}\"\n">>,
        <<"export LYN_ENV=prod\n">>,
        <<"export LYN_HOT=0\n">>,
        <<"export LYN_STUDIO=0\n">>,
        <<"cd \"">>, AppRoot, <<"\"\n">>,
        <<"exec \"$LYN_ROOT/bin/lyne\" serve --prod \"$@\"\n">>
    ]),
    ServerPath = filename:join(OutDir, "server"),
    ok = file:write_file(ServerPath, ServerScript),
    ok = file:change_mode(ServerPath, 8#755),
    ok = file:write_file(filename:join(OutDir, "manifest.json"), lyn_json:encode_pretty(#{
        <<"version">> => ?LYN_VERSION,
        <<"runtimeHash">> => Ver,
        <<"modules">> => [atom_to_binary(maps:get(module, C), utf8) || C <- maps:get(compiled, Project)],
        <<"server">> => <<"dist/server">>
    })),
    io:format("Built ~p modules + browser assets + runnable server into ~ts~n", [length(maps:get(compiled, Project)), OutDir]).

cmd_migrate(Opts) ->
    {Folder, Shown} = migrations(Opts),
    case {lyn_migrator:names(Folder), lyn_migrator:migrate(Folder)} of
        {[], _} -> io:format("There are no migrations in ~ts yet: ~ts make:migration create_items writes one~n", [Shown, lyn_starter:command()]);
        {_, #{applied := []}} -> io:format("Nothing to migrate~n");
        {_, #{applied := Names}} -> [io:format("Migrated ~ts~n", [N]) || N <- Names], ok
    end.

cmd_migrate_rollback(Opts) ->
    {Folder, _} = migrations(Opts),
    case lyn_migrator:rollback(Folder, maps:get(steps, Opts, 1)) of
        #{rolled_back := []} -> io:format("Nothing to roll back~n");
        #{rolled_back := Names} -> [io:format("Rolled back ~ts~n", [N]) || N <- Names], ok
    end.

cmd_migrate_status(Opts) ->
    {Folder, Shown} = migrations(Opts),
    case lyn_migrator:status(Folder) of
        [] -> io:format("There are no migrations in ~ts~n", [Shown]);
        Rows ->
            [case R of
                 true -> io:format("  [x] ~ts (batch ~p)~n", [N, B]);
                 false -> io:format("  [ ] ~ts~n", [N])
             end || #{name := N, ran := R, batch := B} <- Rows],
            ok
    end.

%% The app's database is open then: the folder of its migrations, and that folder as lyn.json has it
migrations(Opts) ->
    Cfg = config(Opts),
    _ = lyn_db:connect(lyn_config:resolve_path(Cfg, Cfg#lyn_config.db_path)),
    {lyn_config:resolve_path(Cfg, Cfg#lyn_config.migrations_dir), Cfg#lyn_config.migrations_dir}.

cmd_make_page(Name, Opts) ->
    Slug = scaffold_name(Name),
    Path = source_file(#lyn_config.pages, Slug, Opts),
    ok = filelib:ensure_dir(Path),
    ok = write_new(Path, iolist_to_binary([
        <<"-page(\"/">>, Slug, <<"\").\n\n">>,
        Slug, <<"() ->\n    <main>\n        <h1>">>, Slug, <<"</h1>\n    </main>.\n">>
    ])),
    io:format("Created ~ts~n", [Path]).

cmd_make_component(Name, Opts) ->
    Slug = scaffold_name(Name),
    Path = source_file(#lyn_config.components, Slug, Opts),
    ok = filelib:ensure_dir(Path),
    ok = write_new(Path, iolist_to_binary([
        <<"-component.\n\n">>,
        Slug, <<"(Props) ->\n    <div>{maps:get(<<\"label\">>, Props, <<\"\">>)}</div>.\n">>
    ])),
    io:format("Created ~ts~n", [Path]).

cmd_make_model(Name, Opts) ->
    Dir = app_dir(Opts),
    Slug = scaffold_name(Name),
    Path = filename:join([Dir, "app", Slug ++ "_model.erl"]),
    ok = filelib:ensure_dir(Path),
    Table = unicode:characters_to_binary(Slug ++ "s"),
    Cols = table_columns(Table, Dir),
    Stamps = lists:member(<<"created_at">>, Cols) andalso lists:member(<<"updated_at">>, Cols),
    Fillable = lists:join(<<", ">>, [[<<"<<\"">>, C, <<"\">>">>] || C <- Cols, not lists:member(C, [<<"id">>, <<"created_at">>, <<"updated_at">>, <<"deleted_at">>])]),
    ok = write_new(Path, iolist_to_binary([
        <<"-module(">>, Slug, <<"_model).\n-export([model/0]).\n\n">>,
        <<"%% `fillable`: the columns that create/2 and update/3 write. Leave out what a form must not set (role, owner, price).\n">>,
        <<"model() ->\n    lyn_model:define(#{\n        table => <<\"">>, Table, <<"\">>,\n        fillable => [">>, Fillable, <<"],\n        timestamps => ">>,
        atom_to_binary(Stamps), <<"\n    }).\n">>
    ])),
    io:format("Created ~ts~n", [Path]).

%% The columns of a table that is there already, to start from
table_columns(Table, Dir) ->
    try
        Cfg = lyn_config:load_file(Dir),
        Db = lyn_config:resolve_path(Cfg, Cfg#lyn_config.db_path),
        true = filelib:is_regular(Db),
        _ = lyn_db:connect(Db),
        case lists:member(Table, lyn_db:tables()) of
            true -> [N || #{<<"name">> := N} <- lyn_db:columns(Table)];
            false -> []
        end
    catch _:_ -> []
    end.

cmd_make_migration(Name, Opts) ->
    Slug = scaffold_name(Name),
    Folder = app_folder(#lyn_config.migrations_dir, Opts),
    Path = filename:join(Folder, lyn_migrator:file_name(Folder, Slug)),
    %% create_teas and create_teas_table make the table teas
    Table = lyn_query:quoted(case re:run(Slug, "^create_(.+?)(?:_table)?\\z", [{capture, [1], binary}]) of {match, [T]} -> T; nomatch -> <<"items">> end),
    ok = filelib:ensure_dir(Path),
    ok = write_new(Path, <<"-- up\nCREATE TABLE IF NOT EXISTS ", Table/binary, " (\n  id INTEGER PRIMARY KEY AUTOINCREMENT,\n  name TEXT NOT NULL,\n  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP\n);\n\n-- down\nDROP TABLE IF EXISTS ", Table/binary, ";\n">>),
    io:format("Created ~ts~n", [Path]).

%% The folder that lyn.json names for this kind of file: what is made there is what the app reads
app_folder(Key, Opts) ->
    Cfg = config(Opts),
    unicode:characters_to_list(lyn_config:resolve_path(Cfg, element(Key, Cfg))).

%% A name that can be a module, a function and a file
scaffold_name(Name) ->
    Slug = string:lowercase(Name),
    case re:run(Slug, "^[a-z][a-z0-9_]*\\z") of
        nomatch -> stop("a name starts with a letter and has letters, digits and _ only: ~ts", [Name]);
        _ -> Slug
    end.

%% Never writes over a file that is there
write_new(Path, Content) ->
    case file:write_file(Path, Content, [exclusive]) of
        ok -> ok;
        {error, eexist} -> stop("~ts is there already", [Path]);
        {error, Why} -> stop("can't write ~ts: ~ts", [Path, file:format_error(Why)])
    end.

-spec stop(string(), list()) -> no_return().
stop(Format, Args) ->
    io:format(standard_error, "lyne: " ++ Format ++ "~n", Args),
    halt(1).

%% lyne make:crud <model> [title:string done:bool] [--fields=title:string,done:bool] [--virtual] [--auth] [--public]
%% [--force]: the same generator as Studio's CRUD tab (lyn_crud)
cmd_make_crud(Model, Opts0) ->
    maps:is_key(auth, Opts0) andalso maps:is_key(public, Opts0)
        andalso stop("--public opens the page to everybody, --auth asks for a sign-in: give one of them", []),
    %% Fields may stand by themselves too
    Opts = case maps:get(columns, Opts0, []) of
        [] -> Opts0;
        Columns -> Opts0#{fields => iolist_to_binary(lists:join(<<",">>, [maps:get(fields, Opts0) || is_map_key(fields, Opts0)] ++ Columns))}
    end,
    Cfg = config(Opts),
    _ = lyn_db:connect(lyn_config:resolve_path(Cfg, Cfg#lyn_config.db_path)),
    try lyn_crud:generate(unicode:characters_to_binary(Model), Cfg, maps:with([fields, virtual, auth, public, force], Opts)) of
        #{path := Path, route := Route, mode := Mode, table := Table, access := Access} = R ->
            Lyne = lyn_starter:command(),
            At = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [Cfg#lyn_config.port])),
            io:format("Generated ~ts (~ts) at ~ts~n", [Path, Mode, Route]),
            maps:get(migration, R) =/= undefined andalso io:format("Wrote the migration ~ts~n", [maps:get(migration, R)]),
            io:format("Next steps:~n", []),
            maps:get(migrate, R) andalso io:format("  ~ts migrate~n", [Lyne]),
            io:format("  ~ts dev~n  Open ~ts~ts~n", [Lyne, At, Route]),
            who_may_open(Access, Table, At, Cfg)
    catch error:{crud, Why} -> stop("~ts", [Why])
    end.

%% Who may open a page of make:crud, and the way in
who_may_open(public, _, _, _) ->
    io:format("Everybody may open the page and change its rows, also signed out (--public).~n");
who_may_open(Permission, Table, At, Cfg) ->
    io:format("Only accounts with the permission ~ts may open the page and call its functions; the role admin has every permission.~n", [Permission]),
    Pages = unicode:characters_to_list(lyn_config:resolve_path(Cfg, Cfg#lyn_config.pages)),
    Has = fun(Name) -> filelib:is_file(lyn_source_file:target(Pages, Name, Cfg#lyn_config.extension)) end,
    case {Has("register"), Has("login")} of
        {false, false} ->
            io:format("This app has no page /login yet: make one (`~ts new` without --minimal starts with one), or make the page again with "
                      "--public --force, open to everybody.~n", [lyn_starter:command()]);
        {Register, _} ->
            io:format("The way in: ~ts at ~ts/~ts, then give your account the role in Studio (~ts/_lyn/studio, Database, SQL Runner, with \"Allow write queries\" ticked):~n"
                      "  UPDATE users SET role = 'admin' WHERE email = 'you@example.com'~n",
                      [case Register of true -> "sign up"; false -> "sign in" end, At, case Register of true -> "register"; false -> "login" end, At]),
            %% (accounts are for admins: no line that opens them to everybody who signs up)
            Table =/= <<"users">> andalso
                io:format("Or let everybody who signs up in: in app/bootstrap.erl, the role member gets the permission:~n"
                          "  lyn_permissions:define_role(<<\"member\">>, [<<\"~ts\">>]),~n", [Permission])
    end,
    ok.

cmd_ui_list(Opts) ->
    Cfg = config(Opts),
    [io:format("~ts ~ts  ~ts~n", [case lyn_ui_kit:installed(Cfg, N) of true -> "[x]"; false -> "[ ]" end, string:pad(N, 12), D])
        || #{<<"name">> := N, <<"description">> := D} <- lyn_ui_kit:catalog()],
    ok.

cmd_ui_add(#{words := Words} = Opts) ->
    Cfg = config(Opts),
    Force = maps:get(force, Opts, false),
    Names = case maps:get(all, Opts, false) of
        true -> [N || #{<<"name">> := N} <- lyn_ui_kit:catalog(), Force orelse not lyn_ui_kit:installed(Cfg, N)];
        false when Words =:= [] -> stop("say which component, or --all: ~ts ui:list shows them", [lyn_starter:command()]);
        false -> [unicode:characters_to_binary(W) || W <- Words]
    end,
    Names =:= [] andalso io:format("Every component is there already (--force writes them again)~n"),
    try [io:format("Added ~ts~n", [lyn_ui_kit:add(N, Cfg, Force)]) || N <- Names], ok
    catch error:{ui_kit, Why} -> stop("~ts", [string:replace(Why, "tick Overwrite to", "--force can")])
    end.

cmd_queue_failed(Opts) ->
    _ = app(Opts),
    case lyn_queue:failed(50) of
        [] -> io:format("No failed jobs~n");
        Jobs ->
            [io:format("~p  ~ts  ~ts  ~ts (attempts: ~p): ~ts~n", [Id, calendar:system_time_to_rfc3339(At, [{offset, "Z"}]), Queue, Job, N, Why])
                || #{<<"id">> := Id, <<"name">> := Job, <<"queue">> := Queue, <<"attempts">> := N, <<"error_message">> := Why, <<"failed_at">> := At} <- Jobs],
            ok
    end.

cmd_queue_work(Opts) ->
    _ = app(Opts),
    lyn_queue:work(Opts).

%% The app in the folder that was named, or in this one
app(Opts) ->
    Cfg = config(Opts),
    _ = lyn_project:load(Cfg),
    lyn_activity:keep_in(Cfg),
    Cfg.

%% The options of a command, as `--port 80` or `--port=80`. One that the command doesn't have stops it before it does
%% anything: a misspelled --prod must not start a development server.
parse_opts([], _, _, #{words := Words} = Acc) -> Acc#{words => lists:reverse(Words)};
parse_opts(["--" ++ _ = Arg | Rest], Command, Allowed, Acc) ->
    {Name, Given} = case string:split(Arg, "=") of [N, V] -> {N, V}; [N] -> {N, none} end,
    Key = maps:get(Name, #{"--port" => port, "--host" => host, "--out" => out, "--queue" => queue, "--steps" => steps, "--fields" => fields,
                           "--ext" => ext, "--preset" => preset, "--minimal" => preset, "--api" => preset, "--saas" => preset,
                           "--prod" => prod, "--virtual" => virtual, "--auth" => auth, "--public" => public, "--force" => force, "--all" => all}, none),
    lists:member(Key, Allowed) orelse unknown_option(Arg, Command, Allowed),
    Flag = lists:member(Key, [prod, virtual, auth, public, force, all]) orelse (Key =:= preset andalso Name =/= "--preset"),
    case {Flag, Given, Rest} of
        {true, none, _} when Key =:= preset -> parse_opts(Rest, Command, Allowed, preset(Name, lists:nthtail(2, Name), Acc));
        {true, none, _} -> parse_opts(Rest, Command, Allowed, Acc#{Key => true});
        {true, _, _} -> stop("~ts takes no value (see ~ts help)", [Name, lyn_starter:command()]);
        {false, none, [Value | Rest1]} when hd(Value) =/= $- -> parse_opts(Rest1, Command, Allowed, value(Key, Name, Value, Acc));
        {false, none, _} -> stop("the value of ~ts is missing (see ~ts help)", [Name, lyn_starter:command()]);
        {false, _, _} -> parse_opts(Rest, Command, Allowed, value(Key, Name, Given, Acc))
    end;
parse_opts(["-" ++ _ = Arg | _], Command, Allowed, _) -> unknown_option(Arg, Command, Allowed);
parse_opts([Word | Rest], "make:crud" = Command, Allowed, #{words := [_ | _] = Words} = Acc) ->
    case re:run(Word, "^[A-Za-z_][A-Za-z0-9_]*:[A-Za-z:]*\\z", [{capture, none}]) of
        match -> parse_opts(Rest, Command, Allowed, Acc#{columns => maps:get(columns, Acc, []) ++ [unicode:characters_to_binary(Word)]});
        nomatch -> parse_opts(Rest, Command, Allowed, Acc#{words => [Word | Words]})
    end;
parse_opts([Word | Rest], Command, Allowed, #{words := Words} = Acc) ->
    parse_opts(Rest, Command, Allowed, Acc#{words => [Word | Words]}).

-spec unknown_option(string(), string(), [atom()]) -> no_return().
unknown_option(Arg, Command, Allowed) ->
    There = [case O of preset -> "--preset, --minimal, --api, --saas"; _ -> "--" ++ atom_to_list(O) end || O <- Allowed],
    io:format(standard_error, "lyne: there is no option ~ts for ~ts; ~ts (see ~ts help)~n", [hd(string:split(Arg, "=")), Command,
        case There of [] -> "it has none"; _ -> ["it has ", lists:join(", ", There)] end, lyn_starter:command()]),
    halt(2).

preset(Said, Name, Acc) ->
    Preset = unicode:characters_to_binary(Name),
    lists:member(Preset, lyn_starter:presets()) orelse stop("there is no preset ~ts; there are ~ts", [Name, lists:join(", ", lyn_starter:presets())]),
    maps:get(preset, Acc, Preset) =:= Preset orelse stop("~ts and ~ts are two presets: choose one", [maps:get(preset, Acc), Said]),
    Acc#{preset => Preset}.

value(preset, Name, Value, Acc) -> preset(Name, Value, Acc);
value(ext, _, Value, Acc) -> Acc#{ext => extension(Value)};
value(out, _, Value, Acc) -> Acc#{out => Value};
value(Key, Name, Value, Acc) when Key =:= port; Key =:= steps ->
    try list_to_integer(Value) of
        N when N >= 0, Key =:= steps orelse N < 65536 -> Acc#{Key => N};
        _ -> stop("~ts=~ts isn't possible", [Name, Value])
    catch error:badarg -> stop("~ts takes a number, not ~ts", [Name, Value])
    end;
value(Key, _, Value, Acc) -> Acc#{Key => unicode:characters_to_binary(Value)}.

%% (before anything is written)
extension(Text) ->
    Ext = unicode:characters_to_binary(string:trim(Text, leading, ".")),
    lists:member(Ext, lyn_source_file:extensions()) orelse stop("--ext is lyne or lerl", []),
    Ext.

%% The page or component of that name: the file that is there, with either extension, or the one to write
source_file(Folder, Slug, Opts) ->
    lyn_source_file:target(app_folder(Folder, Opts), Slug, (config(Opts))#lyn_config.extension).

print_help() ->
    io:format(
        "Lyn Erlang (~s): server-first reactive JSX for Erlang/OTP~n~n"
        "Usage: lyne <command> [options] [the app's folder]~n~n"
        "  new <folder>              Make an app with sign-up and sign-in. --minimal: pages only; --api: a JSON API;~n"
        "                            --saas: with projects and settings; --ext=lerl: source files end in .lerl~n"
        "  dev [--port=8080]         Serve it while you develop: hot reloading and Studio~n"
        "  serve [--port=8080]       Serve it without them (--prod for production; --host=0.0.0.0)~n"
        "  check                     Compile and check all source files~n"
        "  build [--out=dist]        Browser files and a server script for production~n"
        "  migrate                   Run the migrations that haven't run~n"
        "  migrate:rollback          Roll back the last batch (--steps=2: the last two)~n"
        "  migrate:status            Which migrations have run~n"
        "  make:page <name>          Write a page~n"
        "  make:component <name>     Write a component~n"
        "  make:model <name>         Write a model~n"
        "  make:migration <name>     Write a migration~n"
        "  make:crud <model>         Write a page that lists, adds, edits and deletes rows, and the table's migration~n"
        "                            (--fields=name:string,price:float --virtual --auth --public --force)~n"
        "  ui:list                   The components of the UI kit~n"
        "  ui:add <names>            Copy components into the app (--all, --force)~n"
        "  schedule:list             The scheduled tasks~n"
        "  schedule:run              Run those that are due, once~n"
        "  schedule:work             Run them as they become due~n"
        "  queue:work                Run jobs as they come (--queue=mail)~n"
        "  queue:failed              The jobs that failed~n"
        "  services:start            Start the services of lyn.json~n"
        "  lsp                       The language server for editors~n"
        "  version                   Versions of Lyn and OTP~n",
        [?LYN_VERSION]
    ).

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).
