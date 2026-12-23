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
    main/1,
    generate_crud_for_table/2
]).

main([]) ->
    print_help();
main(Args) ->
    try run(Args)
    catch throw:{lyn_compile_error, Err} ->
        Errors = lyn_compile_error:all(Err),
        [io:format(standard_error, "ERROR: ~ts~n", [lyn_compile_error:format(E)]) || E <- Errors],
        io:format(standard_error, "lyne: ~p error(s); nothing was started.~n", [length(Errors)]),
        halt(1)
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
run(["schedule:run" | _]) ->
    Cfg = lyn_config:load_file(caller_cwd()),
    _ = lyn_project:load(Cfg),
    Res = lyn_schedule:run_due(),
    io:format("Executed ~p scheduled tasks~n", [length(Res)]);
run(["schedule:work" | _]) ->
    Cfg = lyn_config:load_file(caller_cwd()),
    _ = lyn_project:load(Cfg),
    lyn_schedule:work();
run(["services:start" | _]) ->
    Cfg = lyn_config:load_file(caller_cwd()),
    {ok, Started} = lyn_service:start_all(Cfg),
    maps:foreach(fun(K, #{url := U}) -> io:format("[lyn-service] ~s -> ~s~n", [K, U]) end, Started),
    timer:sleep(infinity);
run(["lsp" | _]) ->
    lyn_lsp:start();
run([Other | _]) ->
    io:format(standard_error, "Unknown command: ~s~n", [Other]),
    print_help(),
    halt(1).

caller_cwd() ->
    case os:getenv("LYN_CALLER_CWD") of
        false -> {ok, D} = file:get_cwd(), D;
        "" -> {ok, D} = file:get_cwd(), D;
        D -> D
    end.

cmd_new(Dir0, Opts) ->
    Dir = filename:absname(Dir0, caller_cwd()),
    ok = filelib:ensure_dir(filename:join([Dir, "ui", "pages", "x"])),
    ok = filelib:ensure_dir(filename:join([Dir, "public", "x"])),
    ok = filelib:ensure_dir(filename:join([Dir, "database", "migrations", "x"])),
    AppName = unicode:characters_to_binary(filename:basename(Dir)),
    ok = write_new(filename:join(Dir, "lyn.json"), lyn_json:encode_pretty(#{
        <<"name">> => AppName,
        <<"sources">> => [<<"ui">>],
        <<"pages">> => <<"ui/pages">>,
        <<"public">> => <<"public">>,
        <<"cache">> => <<".lyn-cache">>,
        <<"navigation">> => <<"spa">>,
        <<"database">> => <<"database/app.sqlite">>
    })),
    _ = file:write_file(filename:join(Dir, ".gitignore"), <<"/.lyn-cache/\n/dist/\n/storage/\n/database/*.sqlite*\n.env\n">>, [exclusive]),
    ok = write_new(filename:join([Dir, "ui", "pages", "layout.lyne"]),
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
    ok = write_new(filename:join([Dir, "ui", "pages", "index.lyne"]),
        <<"-page(\"/\").\n\n"
          "index() ->\n"
          "    Qty = state(2),\n"
          "    <main class=\"app\">\n"
          "        <h1>Welcome to Lyn Erlang</h1>\n"
          "        <p>Server-first reactive JSX with zero Node.js build step.</p>\n"
          "        <div class=\"counter\">\n"
          "            <button disabled={Qty =:= 0} onClick={fun() -> Qty := Qty - 1 end}>-</button>\n"
          "            <span>{Qty}</span>\n"
          "            <button onClick={fun() -> Qty := Qty + 1 end}>+</button>\n"
          "        </div>\n"
          "        <p>Total: ${Qty * 25}</p>\n"
          "    </main>.\n">>),
    ok = write_new(filename:join([Dir, "public", "style.css"]),
        <<"body{font-family:system-ui,sans-serif;background:#080812;color:#f1f5f9;margin:0;padding:40px}\n"
          ".app{max-width:640px;margin:0 auto;background:#10101d;border:1px solid #29283b;border-radius:14px;padding:32px}\n"
          ".counter{display:flex;gap:14px;align-items:center;margin:20px 0}\n"
          "button{background:#7952ed;color:#fff;border:0;border-radius:8px;padding:8px 16px;font-size:18px;cursor:pointer}\n"
          "button:disabled{opacity:.4;cursor:not-allowed}\n">>),
    _ = Opts,
    io:format("Created Lyn Erlang app in ~s~nNext steps:~n  cd ~s~n  lyne dev~n", [Dir, Dir0]).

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
    lyn_http_server:start(Project).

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
            io:format("Checked ~p .lyne files: 0 problems.~n", [Total]);
        _ ->
            io:format(standard_error, "Checked ~p .lyne files: ~p error(s).~n", [Total, length(Errors)]),
            halt(1)
    end.

%% Build BOTH browser assets AND a self-contained runnable production server script (`dist/server`)!
cmd_build(Opts) ->
    Dir = maps:get(dir, Opts, caller_cwd()),
    OutDir = filename:absname(maps:get(out, Opts, "dist"), Dir),
    Cfg = lyn_config:load_file(Dir),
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
        fun(#{module := Mod, erl_code := ErlCode}) ->
            ErlPath = filename:join([OutDir, "ebin", atom_to_list(Mod) ++ ".erl"]),
            ok = file:write_file(ErlPath, ErlCode),
            {ok, _} = compile:file(ErlPath, [{outdir, filename:join(OutDir, "ebin")}, nowarn_unused_vars, nowarn_unused_function, nowarn_shadow_vars]),
            _ = file:delete(ErlPath)
        end,
        maps:get(compiled, Project)
    ),
    %% 3. Write standalone runnable production server launcher (`dist/server`)
    PkgRoot = case os:getenv("LYN_PACKAGE_ROOT") of false -> ""; V -> V end,
    ServerScript = iolist_to_binary([
        <<"#!/usr/bin/env bash\nset -euo pipefail\n">>,
        <<"DIR=\"$(cd \"$(dirname \"${BASH_SOURCE[0]}\")\" && pwd)\"\n">>,
        <<"APP_ROOT=\"$(cd \"$DIR/..\" && pwd)\"\n">>,
        <<"LYN_ROOT=\"${LYN_PACKAGE_ROOT:-">>, list_to_binary(PkgRoot), <<"}\"\n">>,
        <<"export LYN_ENV=prod\n">>,
        <<"export LYN_HOT=0\n">>,
        <<"export LYN_STUDIO=0\n">>,
        <<"export LYN_CALLER_CWD=\"$APP_ROOT\"\n">>,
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
    io:format("Built ~p modules + browser assets + runnable server into ~s~n", [length(maps:get(compiled, Project)), OutDir]).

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
            io:format("  [~s] ~s (batch ~p)~n", [case R of true -> "x"; false -> " " end, N, B])
        end,
        Rows
    ).

cmd_make_page(Name, Opts) ->
    Dir = maps:get(dir, Opts, caller_cwd()),
    Slug = scaffold_name(Name),
    Path = filename:join([Dir, "ui", "pages", Slug ++ ".lyne"]),
    ok = filelib:ensure_dir(Path),
    ok = write_new(Path, iolist_to_binary([
        <<"-page(\"/">>, Slug, <<"\").\n\n">>,
        Slug, <<"() ->\n    <main>\n        <h1>">>, Slug, <<"</h1>\n    </main>.\n">>
    ])),
    io:format("Created ~s~n", [Path]).

cmd_make_component(Name, Opts) ->
    Dir = maps:get(dir, Opts, caller_cwd()),
    Slug = scaffold_name(Name),
    Path = filename:join([Dir, "ui", "components", Slug ++ ".lyne"]),
    ok = filelib:ensure_dir(Path),
    ok = write_new(Path, iolist_to_binary([
        <<"-component.\n\n">>,
        Slug, <<"(Props) ->\n    <div>{maps:get(<<\"label\">>, Props, <<\"\">>)}</div>.\n">>
    ])),
    io:format("Created ~s~n", [Path]).

cmd_make_model(Name, Opts) ->
    Dir = maps:get(dir, Opts, caller_cwd()),
    Slug = scaffold_name(Name),
    Path = filename:join([Dir, "lib", Slug ++ "_model.erl"]),
    ok = filelib:ensure_dir(Path),
    Table = list_to_binary(Slug ++ "s"),
    Cols = table_columns(Table, Dir),
    Stamps = lists:member(<<"created_at">>, Cols) andalso lists:member(<<"updated_at">>, Cols),
    Fillable = lists:join(<<", ">>, [[<<"<<\"">>, C, <<"\">>">>] || C <- Cols, not lists:member(C, [<<"id">>, <<"created_at">>, <<"updated_at">>, <<"deleted_at">>])]),
    ok = write_new(Path, iolist_to_binary([
        <<"-module(">>, Slug, <<"_model).\n-export([model/0]).\n\n">>,
        <<"%% `fillable`: the columns that create/2 and update/3 write. Leave out what a form must not set (role, owner, price).\n">>,
        <<"model() ->\n    lyn_model:define(#{\n        table => <<\"">>, Table, <<"\">>,\n        fillable => [">>, Fillable, <<"],\n        timestamps => ">>,
        atom_to_binary(Stamps), <<"\n    }).\n">>
    ])),
    io:format("Created ~s~n", [Path]).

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
    Dir = maps:get(dir, Opts, caller_cwd()),
    {{Y, Mo, D}, {H, Mi, S}} = calendar:universal_time(),
    Ts = io_lib:format("~4..0B_~2..0B_~2..0B_~2..0B~2..0B~2..0B", [Y, Mo, D, H, Mi, S]),
    File = lists:flatten(Ts) ++ "_" ++ scaffold_name(Name) ++ ".sql",
    Path = filename:join([Dir, "database", "migrations", File]),
    ok = filelib:ensure_dir(Path),
    ok = write_new(Path, <<"-- up\nCREATE TABLE IF NOT EXISTS items (\n  id INTEGER PRIMARY KEY AUTOINCREMENT,\n  name TEXT NOT NULL,\n  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP\n);\n\n-- down\nDROP TABLE IF EXISTS items;\n">>),
    io:format("Created ~s~n", [Path]).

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

cmd_make_crud(Table, Opts) ->
    Cfg = lyn_config:load_file(maps:get(dir, Opts, caller_cwd())),
    _ = lyn_db:connect(lyn_config:resolve_path(Cfg, Cfg#lyn_config.db_path)),
    try io:format("Generated CRUD page ~ts~n", [generate_crud_for_table(list_to_binary(Table), Cfg)])
    catch error:{crud, Why} ->
        io:format(standard_error, "lyne: ~ts~n", [Why]),
        halt(1)
    end.

%% A page that lists, adds and deletes rows of a table, for users with the permission `<table>.manage`
generate_crud_for_table(Table0, #lyn_config{} = Cfg) ->
    Table = to_bin(Table0),
    _ = lists:member(Table, lyn_db:tables()) andalso re:run(Table, <<"^[a-z][a-z0-9_]*\\z">>) =/= nomatch
        orelse error({crud, <<"There is no table of that name (lower case letters, digits and _)">>}),
    {KeptOff, Shown} = lists:partition(fun(#{<<"name">> := N}) -> is_kept_off(N) end, [C || #{<<"name">> := N} = C <- lyn_db:columns(Table), N =/= <<"id">>]),
    FirstCol = case Shown of
        [#{<<"name">> := H} | _] -> H;
        [] when KeptOff =/= [] -> error({crud, <<"Every column of the table besides id holds secrets or rights, by its name: write its page yourself">>});
        [] -> error({crud, <<"The table has no column besides id">>})
    end,
    Path = filename:join([binary_to_list(Cfg#lyn_config.root), "ui", "pages", binary_to_list(Table) ++ ".lyne"]),
    _ = filelib:is_file(Path) andalso error({crud, <<"ui/pages/", Table/binary, ".lyne is there already">>}),
    ok = filelib:ensure_dir(Path),
    Guard = <<"-permission(<<\"", Table/binary, ".manage\">>).\n">>,
    Code = iolist_to_binary([
        <<"-module(">>, Table, <<"_crud).\n\n">>,
        <<"%% Every function checks the permission itself: a browser can call them without the page.\n">>,
        <<"%% Give it to a role: lyn_permissions:define_role(<<\"editor\">>, [<<\"">>, Table, <<".manage\">>]).\n\n">>,
        <<"%% Only what the page shows goes to the browser. lyn_json:exact: whole numbers that a browser would round are texts\n"
          "%% there, an id too, and find their row.\n">>,
        <<"list_rows() ->\n    Rows = lyn_query:get(lyn_query:order_by(lyn_query:from(<<\"">>, Table, <<"\">>), <<\"id\">>, <<\"DESC\">>)),\n"
          "    lyn_json:exact([maps:with([<<\"id\">>, <<\"">>, FirstCol, <<"\">>], R) || R <- Rows]).\n\n">>,
        kept_off(KeptOff),
        <<"-rpc.\n">>, Guard, <<"create_row(Val) ->\n    lyn_query:insert(lyn_query:from(<<\"">>, Table, <<"\">>), #{<<\"">>, FirstCol, <<"\">> => Val}),\n    list_rows().\n\n">>,
        <<"-rpc.\n">>, Guard, <<"delete_row(Id) ->\n    lyn_query:delete(lyn_query:where(lyn_query:from(<<\"">>, Table, <<"\">>), <<\"id\">>, Id)),\n    list_rows().\n\n">>,
        <<"-page(\"/">>, Table, <<"\").\n">>, Guard,
        Table, <<"_page() ->\n">>,
        <<"    Rows = state(list_rows()),\n">>,
        <<"    Draft = state(<<\"\">>),\n">>,
        <<"    <main>\n">>,
        <<"        <h1>">>, Table, <<"</h1>\n">>,
        <<"        <form onSubmit={fun(E) -> E.preventDefault(), Rows := create_row(Draft), Draft := <<\"\">> end}>\n">>,
        <<"            <input value={Draft} onInput={fun(E) -> Draft := E.target.value end} placeholder=\"New ", FirstCol/binary, "...\" />\n">>,
        <<"            <button type=\"submit\">Add</button>\n">>,
        <<"        </form>\n">>,
        <<"        <ul>{[ <li key={maps:get(<<\"id\">>, R)}>{maps:get(<<\"">>, FirstCol, <<"\">>, R, <<\"\">>)} <button onClick={fun() -> Rows := delete_row(maps:get(<<\"id\">>, R)) end}>Delete</button></li> || R <- Rows ]}</ul>\n">>,
        <<"    </main>.\n">>
    ]),
    ok = file:write_file(Path, Code),
    list_to_binary(Path).

%% The columns that the page leaves out, and what a new row needs
kept_off([]) -> <<>>;
kept_off(Columns) ->
    Named = [{re:replace(N, <<"[^A-Za-z0-9_ ]">>, <<"_">>, [global, {return, binary}]),
              maps:get(<<"notnull">>, C, 0) =:= 1 andalso not is_binary(maps:get(<<"dflt_value">>, C, undefined))} || #{<<"name">> := N} = C <- Columns],
    [<<"%% Left out, as they hold secrets or rights: ">>,
     lists:join(<<", ">>, [[N, case Needed of true -> <<" (can't be empty)">>; false -> <<>> end] || {N, Needed} <- Named]), <<".\n">>,
     case lists:keymember(true, 2, Named) of
         true -> <<"%% A new row needs a value for what can't be empty: set it in create_row, as in <<\"name\">> => Value.\n">>;
         false -> <<>>
     end].

%% By its name the column holds a secret (a password's hash, a token), or it decides who may do what (role, is_admin)
is_kept_off(Name) ->
    Letters = re:replace(Name, <<"[^A-Za-z0-9]">>, <<>>, [global, {return, binary}]),
    re:run(Letters, <<"password|passwd|pwd|passphrase|secret|token|apikey|privatekey|credential|authorization|creditcard|cardnumber|cvv">>, [caseless, {capture, none}]) =:= match
        orelse re:run(Name, <<"(?<![A-Za-z])ssn(?![a-z])|(?:^|_)(?:salt|otp)(?:_|\\z)|^roles?\\z|^is_?(?:admin|staff|superuser)\\z|^admin\\z|permissions?\\z">>, [caseless, {capture, none}]) =:= match.

cmd_queue_work(Opts) ->
    Cfg = lyn_config:load_file(maps:get(dir, Opts, caller_cwd())),
    _ = lyn_project:load(Cfg),
    lyn_queue:work(Opts).

parse_opts(Args) ->
    parse_opts(Args, #{}).
parse_opts([], Acc) -> Acc;
parse_opts(["--prod" | Rest], Acc) -> parse_opts(Rest, Acc#{prod => true});
parse_opts(["--port", P | Rest], Acc) -> parse_opts(Rest, Acc#{port => list_to_integer(P)});
parse_opts(["--port=" ++ P | Rest], Acc) -> parse_opts(Rest, Acc#{port => list_to_integer(P)});
parse_opts(["--host", H | Rest], Acc) -> parse_opts(Rest, Acc#{host => list_to_binary(H)});
parse_opts(["--host=" ++ H | Rest], Acc) -> parse_opts(Rest, Acc#{host => list_to_binary(H)});
parse_opts(["--out", O | Rest], Acc) -> parse_opts(Rest, Acc#{out => O});
parse_opts(["--out=" ++ O | Rest], Acc) -> parse_opts(Rest, Acc#{out => O});
parse_opts(["--queue", Q | Rest], Acc) -> parse_opts(Rest, Acc#{queue => list_to_binary(Q)});
parse_opts(["--steps", S | Rest], Acc) -> parse_opts(Rest, Acc#{steps => list_to_integer(S)});
parse_opts([Dir | Rest], Acc) ->
    case Dir of
        "-" ++ _ ->
            %% A misspelled --prod must not start a development server
            io:format(standard_error, "lyne: there is no option ~ts, or its value is missing (see lyne help)~n", [Dir]),
            halt(2);
        _ -> parse_opts(Rest, Acc#{dir => filename:absname(Dir, caller_cwd())})
    end.

print_help() ->
    io:format(
        "Lyn Erlang (~s) — Server-first reactive JSX for Erlang/OTP~n~n"
        "Usage: lyne <command> [options]~n~n"
        "Commands:~n"
        "  new <dir>                 Create a new Lyn Erlang project~n"
        "  dev [--port=8080]         Start dev server with HMR & Studio~n"
        "  serve [--port=8080]       Start HTTP server (--prod for production)~n"
        "  check [dir]               Compile and check all .lyne files~n"
        "  build [dir] [--out=dist]  Build browser assets + runnable server script~n"
        "  migrate                   Run pending database migrations~n"
        "  migrate:rollback          Roll back the last migration batch~n"
        "  migrate:status            Show migration status~n"
        "  make:page <name>          Scaffold a .lyne page~n"
        "  make:component <name>     Scaffold a .lyne component~n"
        "  make:model <name>         Scaffold a model module~n"
        "  make:migration <name>     Scaffold a SQL migration~n"
        "  make:crud <table>         Generate a live CRUD page from a DB table~n"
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
