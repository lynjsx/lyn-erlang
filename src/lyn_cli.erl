-module(lyn_cli).

%% Complete `lyne` Command-Line Interface:
%%   new <dir> [--preset=...]      Create a new Lyn Erlang app
%%   dev [--port=N]                Start dev server with HMR + Studio
%%   serve [--port=N] [--prod]     Start server (production mode when --prod)
%%   check [dir]                   Compile & validate all .lyne files
%%   build [dir] [--out=dist]      Build browser assets + standalone runnable server script
%%   migrate / migrate:rollback / migrate:status
%%   make:page / make:component / make:model / make:migration / make:crud
%%   queue:work / schedule:run / schedule:work / services:start / lsp / version / help

-include("lyn.hrl").

-export([
    main/1
]).

main([]) ->
    print_help();
main(Args) ->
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

run(["help" | _]) ->
    print_help();
run(["--help" | _]) ->
    print_help();
run(["-h" | _]) ->
    print_help();
run(["version" | _]) ->
    io:format("Lyn Erlang v~s (OTP ~s)~n", [?LYN_VERSION, erlang:system_info(otp_release)]);
run(["--version" | _]) ->
    io:format("Lyn Erlang v~s (OTP ~s)~n", [?LYN_VERSION, erlang:system_info(otp_release)]);
run(["new", "--ext", E, Dir | Rest]) ->
    run(["new", Dir, "--ext", E | Rest]);
run(["new", "-" ++ _ = Option, Dir | Rest]) ->
    run(["new", Dir, Option | Rest]);
run(["new", Dir | Rest]) ->
    cmd_new(Dir, parse_opts(Rest));
run(["dev" | Rest]) ->
    cmd_serve(parse_opts(Rest), true);
run(["serve" | Rest]) ->
    cmd_serve(parse_opts(Rest), false);
run(["check" | Rest]) ->
    cmd_check(Rest);
run(["build" | Rest]) ->
    cmd_build(parse_opts(Rest));
run(["migrate" | Rest]) ->
    cmd_migrate(parse_opts(Rest));
run(["migrate:rollback" | Rest]) ->
    cmd_migrate_rollback(parse_opts(Rest));
run(["migrate:status" | Rest]) ->
    cmd_migrate_status(parse_opts(Rest));
run(["make:page", Name | Rest]) ->
    cmd_make_page(Name, parse_opts(Rest));
run(["make:component", Name | Rest]) ->
    cmd_make_component(Name, parse_opts(Rest));
run(["make:model", Name | Rest]) ->
    cmd_make_model(Name, parse_opts(Rest));
run(["make:migration", Name | Rest]) ->
    cmd_make_migration(Name, parse_opts(Rest));
run(["make:crud", Table | Rest]) ->
    cmd_make_crud(Table, parse_opts(Rest));
run(["queue:work" | Rest]) ->
    cmd_queue_work(parse_opts(Rest));
run(["schedule:run" | Rest]) ->
    _ = app(parse_opts(Rest)),
    Res = lyn_schedule:run_due(),
    Failed = [io:format(standard_error, "~ts failed: ~ts~n", [N, lyn_mask:reason(C, R)]) || {error, N, {C, R}} <- Res],
    io:format("Executed ~p scheduled tasks~n", [length(Res) - length(Failed)]),
    Failed =:= [] orelse halt(1);
run(["schedule:work" | Rest]) ->
    _ = app(parse_opts(Rest)),
    lyn_schedule:work();
run(["services:start" | Rest]) ->
    Opts = parse_opts(Rest),
    Cfg = lyn_config:load_file(maps:get(dir, Opts, caller_cwd())),
    {ok, Started} = lyn_service:start_all(Cfg),
    maps:foreach(fun(K, #{url := U}) -> io:format("[lyn-service] ~ts -> ~ts~n", [K, U]) end, Started),
    [io:format("[lyn-service] ~ts runs at ~ts, on another computer: not started here~n", [K, lyn_service:remote_url(K)])
        || K <- maps:keys(Cfg#lyn_config.services), not is_map_key(K, Started)],
    timer:sleep(infinity);
run(["lsp" | _]) ->
    lyn_lsp:start();
run([Other | _]) ->
    io:format(standard_error, "Unknown command: ~ts~n", [Other]),
    print_help(),
    halt(1).

caller_cwd() ->
    case os:getenv("LYN_CALLER_CWD") of
        false -> {ok, D} = file:get_cwd(), D;
        "" -> {ok, D} = file:get_cwd(), D;
        D -> D
    end.

%% The standard layout of every Lyn port (docs/project-structure.md)
cmd_new(Dir0, Opts) ->
    Dir = filename:absname(Dir0, caller_cwd()),
    %% As in every port: a new folder, or an empty one; never into a project or someone's files
    case file:list_dir(Dir) of
        {ok, [_ | _]} -> stop("~ts is there already and isn't empty: choose another folder", [Dir]);
        {error, enotdir} -> stop("~ts is a file", [Dir]);
        _ -> ok
    end,
    case filelib:ensure_path(Dir) of
        ok -> ok;
        {error, Why} -> stop("can't make ~ts: ~ts", [Dir, file:format_error(Why)])
    end,
    [ok = filelib:ensure_path(filename:join([Dir | F])) || F <- [["ui", "pages"], ["ui", "components"], ["public"],
                                                                ["database", "migrations"], ["app"]]],
    AppName = app_name(filename:basename(Dir)),
    Ext = maps:get(ext, Opts, hd(lyn_source_file:extensions())),
    Source = fun(Folder, Name) -> filename:join([Dir, "ui", Folder, Name ++ "." ++ binary_to_list(Ext)]) end,
    ok = write_new(filename:join(Dir, "lyn.json"), project_json(AppName, Ext)),
    _ = file:write_file(filename:join(Dir, ".env"), iolist_to_binary([
        <<"APP_ENV=dev\n">>,
        <<"APP_KEY=">>, binary:encode_hex(crypto:strong_rand_bytes(32), lowercase), <<"\n">>,
        <<"APP_NAME=\"">>, AppName, <<"\"\n">>,
        <<"# The SQLite database lyn.json names; LYN_DB_PATH points at another file\n">>,
        <<"# LYN_DB_PATH=database/app.sqlite\n">>
    ]), [exclusive]),
    _ = file:write_file(filename:join(Dir, ".gitignore"),
                        <<".env\n/.lyn-cache/\n/dist/\n/storage/\n/database/*.sqlite\n/database/*.sqlite-*\nerl_crash.dump\n">>, [exclusive]),
    _ = file:write_file(filename:join([Dir, "database", "migrations", ".gitkeep"]), <<>>, [exclusive]),
    ok = write_new(filename:join([Dir, "app", "bootstrap.erl"]),
        <<"-module(bootstrap).\n\n"
          "%% Runs once when the app starts, before the first request: connect databases, configure auth, the Admin\n"
          "%% Console (lyn_admin:configure/1), permissions (lyn_permissions:define/2), queues and schedules here.\n"
          "%% Without a connection here, the first query opens lyn.json's \"database\" (database/app.sqlite).\n"
          "-export([init/1]).\n\n"
          "init(_Cfg) ->\n"
          "    ok.\n">>),
    ok = write_new(Source("components", "counter"),
        <<"-component.\n\n"
          "counter(Props) ->\n"
          "    Count = state(maps:get(<<\"start\">>, Props, 0)),\n"
          "    <div class=\"counter\">\n"
          "        <button disabled={Count =:= 0} onClick={fun() -> Count := Count - 1 end}>-</button>\n"
          "        <span>{Count}</span>\n"
          "        <button onClick={fun() -> Count := Count + 1 end}>+</button>\n"
          "    </div>.\n">>),
    ok = write_new(Source("pages", "layout"),
        <<"-layout.\n\n"
          "layout(#{<<\"children\">> := Children, <<\"title\">> := Title}) ->\n"
          "    <html lang=\"en\">\n"
          "        <head>\n"
          "            <meta charset=\"utf-8\" />\n"
          "            <meta name=\"viewport\" content=\"width=device-width, initial-scale=1\" />\n"
          "            <title>{Title}</title>\n"
          "            <link rel=\"stylesheet\" href=\"/style.css\" />\n"
          "        </head>\n"
          "        <body>{Children}</body>\n"
          "    </html>.\n">>),
    ok = write_new(Source("pages", "index"),
        <<"-page(\"/\").\n\n"
          "index() ->\n"
          "    <main class=\"app\">\n"
          "        <h1>Welcome to Lyn Erlang</h1>\n"
          "        <p>Server-first reactive JSX with zero Node.js build step.</p>\n"
          "        <Counter start={2} />\n"
          "    </main>.\n">>),
    ok = write_new(filename:join([Dir, "public", "style.css"]),
        <<"body{font-family:system-ui,sans-serif;background:#080812;color:#f1f5f9;margin:0;padding:40px}\n"
          ".app{max-width:640px;margin:0 auto;background:#10101d;border:1px solid #29283b;border-radius:14px;padding:32px}\n"
          ".counter{display:flex;gap:14px;align-items:center;margin:20px 0}\n"
          "button{background:#7952ed;color:#fff;border:0;border-radius:8px;padding:8px 16px;font-size:18px;cursor:pointer}\n"
          "button:disabled{opacity:.4;cursor:not-allowed}\n">>),
    io:format("Created Lyn Erlang app in ~ts~nNext steps:~n  cd ~ts~n  lyne dev~n", [Dir, Dir0]).

%% "my-shop" is "My Shop"
app_name(Base) ->
    Words = [W || W <- string:lexemes(unicode:characters_to_binary(Base), "-_ ."), W =/= <<>>],
    case Words of
        [] -> <<"Lyn App">>;
        _ -> iolist_to_binary(lists:join(<<" ">>, [string:titlecase(W) || W <- Words]))
    end.

%% Every standard key, in the standard order
project_json(Name, Ext) ->
    iolist_to_binary([
        <<"{\n">>,
        <<"    \"name\": ">>, lyn_json:encode(Name), <<",\n">>,
        <<"    \"sources\": [\"ui\"],\n">>,
        <<"    \"pages\": \"ui/pages\",\n">>,
        <<"    \"components\": \"ui/components\",\n">>,
        <<"    \"extension\": \"">>, Ext, <<"\",\n">>,
        <<"    \"public\": \"public\",\n">>,
        <<"    \"cache\": \".lyn-cache\",\n">>,
        <<"    \"navigation\": \"spa\",\n">>,
        <<"    \"bootstrap\": \"app/bootstrap.erl\",\n">>,
        <<"    \"database\": \"database/app.sqlite\",\n">>,
        <<"    \"migrations\": \"database/migrations\",\n">>,
        <<"    \"port\": 8080\n">>,
        <<"}\n">>
    ]).

cmd_serve(Opts, IsDev) ->
    %% Before the settings are read: production has other defaults, and refuses some things that development allows
    _ = case maps:get(prod, Opts, false) of true -> os:putenv("LYN_ENV", "prod"); false -> ok end,
    Cfg0 = lyn_config:load_file(maps:get(dir, Opts, caller_cwd())),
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

cmd_check(Args) ->
    Dir = case Args of [D | _] -> filename:absname(D, caller_cwd()); [] -> caller_cwd() end,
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
    Dir = maps:get(dir, Opts, caller_cwd()),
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
    Cfg = lyn_config:load_file(maps:get(dir, Opts, caller_cwd())),
    _ = lyn_db:connect(lyn_config:resolve_path(Cfg, Cfg#lyn_config.db_path)),
    Res = lyn_migrator:migrate(lyn_config:resolve_path(Cfg, Cfg#lyn_config.migrations_dir)),
    io:format("Migrated batch ~p: ~p~n", [maps:get(batch, Res), maps:get(applied, Res)]).

cmd_migrate_rollback(Opts) ->
    Cfg = lyn_config:load_file(maps:get(dir, Opts, caller_cwd())),
    _ = lyn_db:connect(lyn_config:resolve_path(Cfg, Cfg#lyn_config.db_path)),
    Res = lyn_migrator:rollback(lyn_config:resolve_path(Cfg, Cfg#lyn_config.migrations_dir), maps:get(steps, Opts, 1)),
    io:format("Rolled back: ~p~n", [maps:get(rolled_back, Res)]).

cmd_migrate_status(Opts) ->
    Cfg = lyn_config:load_file(maps:get(dir, Opts, caller_cwd())),
    _ = lyn_db:connect(lyn_config:resolve_path(Cfg, Cfg#lyn_config.db_path)),
    Rows = lyn_migrator:status(lyn_config:resolve_path(Cfg, Cfg#lyn_config.migrations_dir)),
    lists:foreach(
        fun(#{name := N, ran := R, batch := B}) ->
            io:format("  [~s] ~ts (batch ~p)~n", [case R of true -> "x"; false -> " " end, N, B])
        end,
        Rows
    ).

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
    Dir = maps:get(dir, Opts, caller_cwd()),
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
    File = lyn_migrator:file_name(scaffold_name(Name)),
    Path = filename:join(app_folder(#lyn_config.migrations_dir, Opts), File),
    ok = filelib:ensure_dir(Path),
    ok = write_new(Path, <<"-- up\nCREATE TABLE IF NOT EXISTS items (\n  id INTEGER PRIMARY KEY AUTOINCREMENT,\n  name TEXT NOT NULL,\n  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP\n);\n\n-- down\nDROP TABLE IF EXISTS items;\n">>),
    io:format("Created ~ts~n", [Path]).

%% The folder that lyn.json names for this kind of file: what is made there is what the app reads
app_folder(Key, Opts) ->
    Cfg = lyn_config:load_file(maps:get(dir, Opts, caller_cwd())),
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

%% lyne make:crud <model> [--fields=title:string,done:bool] [--virtual] [--auth] [--force]: the same generator as
%% Studio's CRUD tab (lyn_crud)
cmd_make_crud(Model, Opts) ->
    Cfg = lyn_config:load_file(maps:get(dir, Opts, caller_cwd())),
    _ = lyn_db:connect(lyn_config:resolve_path(Cfg, Cfg#lyn_config.db_path)),
    try lyn_crud:generate(unicode:characters_to_binary(Model), Cfg, maps:with([fields, virtual, auth, force], Opts)) of
        #{path := Path, route := Route, mode := Mode} = R ->
            io:format("Generated ~ts (~ts) at ~ts~n", [Path, Mode, Route]),
            case maps:get(migration, R, undefined) of
                undefined -> ok;
                M -> io:format("Wrote the migration ~ts: run lyne migrate~n", [M])
            end
    catch error:{crud, Why} ->
        io:format(standard_error, "lyne: ~ts~n", [Why]),
        halt(1)
    end.

cmd_queue_work(Opts) ->
    _ = app(Opts),
    lyn_queue:work(Opts).

%% The app in the folder that was named, or in this one
app(Opts) ->
    Cfg = lyn_config:load_file(maps:get(dir, Opts, caller_cwd())),
    _ = lyn_project:load(Cfg),
    lyn_activity:keep_in(Cfg),
    Cfg.

parse_opts(Args) ->
    parse_opts(Args, #{}).
parse_opts([], Acc) -> Acc;
parse_opts(["--prod" | Rest], Acc) -> parse_opts(Rest, Acc#{prod => true});
parse_opts(["--port", P | Rest], Acc) -> parse_opts(Rest, Acc#{port => list_to_integer(P)});
parse_opts(["--port=" ++ P | Rest], Acc) -> parse_opts(Rest, Acc#{port => list_to_integer(P)});
parse_opts(["--host", H | Rest], Acc) -> parse_opts(Rest, Acc#{host => unicode:characters_to_binary(H)});
parse_opts(["--host=" ++ H | Rest], Acc) -> parse_opts(Rest, Acc#{host => unicode:characters_to_binary(H)});
parse_opts(["--out", O | Rest], Acc) -> parse_opts(Rest, Acc#{out => O});
parse_opts(["--out=" ++ O | Rest], Acc) -> parse_opts(Rest, Acc#{out => O});
parse_opts(["--queue", Q | Rest], Acc) -> parse_opts(Rest, Acc#{queue => unicode:characters_to_binary(Q)});
parse_opts(["--steps", S | Rest], Acc) -> parse_opts(Rest, Acc#{steps => list_to_integer(S)});
parse_opts(["--fields", F | Rest], Acc) -> parse_opts(Rest, Acc#{fields => unicode:characters_to_binary(F)});
parse_opts(["--fields=" ++ F | Rest], Acc) -> parse_opts(Rest, Acc#{fields => unicode:characters_to_binary(F)});
parse_opts(["--virtual" | Rest], Acc) -> parse_opts(Rest, Acc#{virtual => true});
parse_opts(["--auth" | Rest], Acc) -> parse_opts(Rest, Acc#{auth => true});
parse_opts(["--ext", E | Rest], Acc) -> parse_opts(Rest, Acc#{ext => extension(E)});
parse_opts(["--ext=" ++ E | Rest], Acc) -> parse_opts(Rest, Acc#{ext => extension(E)});
parse_opts(["--force" | Rest], Acc) -> parse_opts(Rest, Acc#{force => true});
parse_opts([Dir | Rest], Acc) ->
    case Dir of
        "-" ++ _ ->
            %% A misspelled --prod must not start a development server
            io:format(standard_error, "lyne: there is no option ~ts, or its value is missing (see lyne help)~n", [Dir]),
            halt(2);
        _ -> parse_opts(Rest, Acc#{dir => filename:absname(Dir, caller_cwd())})
    end.

%% (before anything is written)
extension(Text) ->
    Ext = unicode:characters_to_binary(string:trim(Text, leading, ".")),
    lists:member(Ext, lyn_source_file:extensions()) orelse stop("--ext is lyne or lerl", []),
    Ext.

%% The page or component of that name: the file that is there, with either extension, or the one to write
source_file(Folder, Slug, Opts) ->
    lyn_source_file:target(app_folder(Folder, Opts), Slug, (lyn_config:load_file(maps:get(dir, Opts, caller_cwd())))#lyn_config.extension).

print_help() ->
    io:format(
        "Lyn Erlang (~s) — Server-first reactive JSX for Erlang/OTP~n~n"
        "Usage: lyne <command> [options]~n~n"
        "Commands:~n"
        "  new <dir> [--ext=lerl]    Create a new Lyn Erlang project (source files end in .lyne, or in .lerl)~n"
        "  dev [--port=8080]         Start dev server with HMR & Studio~n"
        "  serve [--port=8080]       Start HTTP server (--prod for production)~n"
        "  check [dir]               Compile and check all source files~n"
        "  build [dir] [--out=dist]  Build browser assets + runnable server script~n"
        "  migrate                   Run pending database migrations~n"
        "  migrate:rollback          Roll back the last migration batch~n"
        "  migrate:status            Show migration status~n"
        "  make:page <name>          Scaffold a page~n"
        "  make:component <name>     Scaffold a component~n"
        "  make:model <name>         Scaffold a model module~n"
        "  make:migration <name>     Scaffold a SQL migration~n"
        "  make:crud <model>         Generate a CRUD page (--fields=a:string,b:int --virtual --auth --force)~n"
        "  queue:work                Run the durable background job worker~n"
        "  schedule:run              Run due cron tasks once~n"
        "  schedule:work             Run the cron scheduler daemon~n"
        "  services:start            Start configured microservice processes~n"
        "  lsp                       Start the .lyne Language Server (stdio)~n"
        "  version                   Print Lyn Erlang version~n",
        [?LYN_VERSION]
    ).

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).
