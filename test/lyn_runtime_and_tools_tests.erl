-module(lyn_runtime_and_tools_tests).
-include_lib("eunit/include/eunit.hrl").

live_pubsub_and_polling_test() ->
    application:ensure_all_started(lyn),
    {ok, Evs} = lyn_test:assert_live_published(<<"tasks">>, fun() ->
        lyn_live:publish(<<"tasks">>, #{<<"action">> => <<"created">>})
    end),
    ?assertEqual(1, length(Evs)),
    Client = lyn_test:new(<<"examples/board">>),
    %% A visitor who has no grant for the channel doesn't hear what happens there
    ok = lyn_test:assert_status(lyn_test:get(Client, <<"/_lyn/live?channels=tasks&since=0">>), 403),
    lyn_live:allow_channel(<<"tasks">>, fun(_User, _Channel) -> true end),
    R = lyn_test:get(Client, <<"/_lyn/live?channels=tasks&since=0">>),
    ok = lyn_test:assert_status(R, 200),
    ?assertEqual(true, maps:get(<<"ok">>, maps:get(json, R))).

studio_and_admin_endpoints_test() ->
    application:ensure_all_started(lyn),
    try lyn_db:close() catch _:_ -> ok end,
    Client = lyn_test:new(<<"examples/board">>),
    %% Studio accessible on localhost in dev
    S1 = lyn_test:get(Client, <<"/_lyn/studio">>),
    ok = lyn_test:assert_status(S1, 200),
    ok = lyn_test:assert_see(S1, <<"Lyn Studio">>),
    %% Studio blocked from non-localhost IP
    S2 = lyn_test:get(Client, <<"/_lyn/studio">>, #{remote_ip => <<"203.0.113.5">>}),
    ok = lyn_test:assert_status(S2, 403),
    %% Studio overview API
    S3 = lyn_test:get(Client, <<"/_lyn/studio/api/overview">>),
    ok = lyn_test:assert_status(S3, 200),
    ?assertMatch(#{<<"framework">> := #{<<"id">> := <<"lyn-erlang">>}, <<"features">> := [_ | _]}, maps:get(json, S3)),
    Admin = #{headers => #{<<"x-lyn-admin">> => <<"1">>}},
    os:unsetenv("LYN_ADMIN_PASSWORD"),
    %% With nothing to sign in with, Admin is open to this computer only
    ok = lyn_test:assert_status(lyn_test:get(Client, <<"/_lyn/admin">>), 200),
    ok = lyn_test:assert_status(lyn_test:get(Client, <<"/_lyn/admin">>, #{remote_ip => <<"203.0.113.5">>}), 403),
    ok = lyn_test:assert_status(lyn_test:get(Client, <<"/_lyn/admin/api/schema">>, Admin), 200),
    %% A password asks for it
    SignIn = fun(Pass) ->
        lyn_test:post_json(Client, <<"/_lyn/admin/api/login">>, #{<<"email">> => <<"admin">>, <<"password">> => Pass}, Admin)
    end,
    os:putenv("LYN_ADMIN_PASSWORD", "a-long-admin-password"),
    try
        A1 = lyn_test:get(Client, <<"/_lyn/admin">>),
        ok = lyn_test:assert_status(A1, 200),
        ok = lyn_test:assert_see(A1, <<"Sign In \x{2014}"/utf8>>),
        ok = lyn_test:assert_status(lyn_test:get(Client, <<"/_lyn/admin/api/schema">>, Admin), 401),
        ok = lyn_test:assert_status(SignIn(<<"admin">>), 401),
        A3 = SignIn(<<"a-long-admin-password">>),
        ok = lyn_test:assert_status(A3, 200),
        A4 = lyn_test:get(maps:get(client, A3), <<"/_lyn/admin">>),
        ok = lyn_test:assert_status(A4, 200),
        ok = lyn_test:assert_see(A4, <<"Lyn Admin">>),
        ok = lyn_test:assert_status(lyn_test:get(maps:get(client, A3), <<"/_lyn/admin/api/schema">>, Admin), 200)
    after
        os:unsetenv("LYN_ADMIN_PASSWORD"),
        lyn_rate_limit:reset(<<"lyn_admin_login:127.0.0.1">>)
    end.

lsp_protocol_handlers_test() ->
    {reply, InitResp, St1} = lyn_lsp:handle_message(#{<<"method">> => <<"initialize">>, <<"id">> => 1}, #{docs => #{}}),
    ?assertEqual(1, maps:get(<<"id">>, InitResp)),
    {notify, GoodDiag, St2} = lyn_lsp:handle_message(#{
        <<"method">> => <<"textDocument/didOpen">>,
        <<"params">> => #{<<"textDocument">> => #{<<"uri">> => <<"file:///t.lyne">>, <<"text">> => <<"ok_view() -> <p>Hi</p>.\n">>}}
    }, St1),
    ?assertEqual([], maps:get(<<"diagnostics">>, maps:get(<<"params">>, GoodDiag))),
    {notify, BadDiag, _} = lyn_lsp:handle_message(#{
        <<"method">> => <<"textDocument/didOpen">>,
        <<"params">> => #{<<"textDocument">> => #{<<"uri">> => <<"file:///bad.lyne">>, <<"text">> => <<"broken() -> <div><p></div>.\n">>}}
    }, St2),
    ?assert(length(maps:get(<<"diagnostics">>, maps:get(<<"params">>, BadDiag))) >= 1),
    {reply, CompResp, _} = lyn_lsp:handle_message(#{<<"method">> => <<"textDocument/completion">>, <<"id">> => 2}, St2),
    ?assert(length(maps:get(<<"result">>, CompResp)) >= 10),
    ?assertNotEqual(undefined, lyn_lsp:hover_doc(<<"state">>)).

cli_new_check_and_build_test() ->
    %% Building the new app reads its .env (APP_KEY ...) into this node's environment and runs its bootstrap, which says how
    %% users are loaded and what a role may do: put it all back after
    Saved = [{N, os:getenv(N)} || N <- ["APP_ENV", "APP_KEY", "APP_NAME"]],
    TmpDir = lyn_test:tmp_dir("cli"),
    try
        lyn_cli:main(["new", TmpDir]),
        Res = lyn_project:check_all(TmpDir),
        ?assertEqual([], maps:get(errors, Res)),
        ?assertEqual(7, maps:get(total, Res)),
        lyn_cli:main(["build", TmpDir]),
        ?assert(filelib:is_regular(filename:join([TmpDir, "dist", "server"]))),
        ?assert(filelib:is_regular(filename:join([TmpDir, "dist", "assets", "lyn.js"]))),
        ?assert(filelib:is_regular(filename:join([TmpDir, "dist", "manifest.json"])))
    after
        [case V of false -> os:unsetenv(N); _ -> os:putenv(N, V) end || {N, V} <- Saved],
        lyn_auth:set_user_loader(undefined),
        lyn_permissions:clear(),
        _ = file:del_dir_r(TmpDir)
    end.

board_and_site_demos_end_to_end_test() ->
    application:ensure_all_started(lyn),
    %% Board demo
    BC = lyn_test:new(<<"examples/board">>),
    BRes = lyn_test:get(BC, <<"/">>),
    ok = lyn_test:assert_status(BRes, 200),
    ok = lyn_test:assert_see(BRes, <<"Sprint board">>),
    {ok, #{<<"result">> := DomRes}} = lyn_test:browser_eval(maps:get(body, BRes), <<"
        const btns = document.querySelectorAll('.toolbar button');
        btns[1].click();
        await flush();
        return document.querySelector('.card .title').textContent.trim();
    ">>),
    ?assertNotEqual(nomatch, binary:match(DomRes, <<"Invoice export">>)),
    %% Site demo
    SC = lyn_test:new(<<"examples/site">>),
    ok = lyn_test:assert_status(lyn_test:get(SC, <<"/">>), 200),
    ok = lyn_test:assert_status(lyn_test:get(SC, <<"/about">>), 200),
    ok = lyn_test:assert_status(lyn_test:get(SC, <<"/products?sort=price">>), 200),
    ok = lyn_test:assert_status(lyn_test:get(SC, <<"/products/green-tea">>), 200),
    ok = lyn_test:assert_status(lyn_test:get(SC, <<"/products/tea">>), 302),
    ok = lyn_test:assert_status(lyn_test:get(SC, <<"/missing">>), 404).

%% Lyn's own files are found next to its code, from whatever folder an app starts
package_files_from_another_folder_test() ->
    {ok, Here} = file:get_cwd(),
    Dir = lyn_test:tmp_dir("elsewhere"),
    ok = filelib:ensure_path(Dir),
    Root = os:getenv("LYN_PACKAGE_ROOT"),
    true = os:unsetenv("LYN_PACKAGE_ROOT"),
    ok = file:set_cwd(Dir),
    try
        [?assertMatch({F, {ok, _}}, {F, lyn_package:file(F)}) || F <- [["runtime", "dist", "lyn.js"], ["runtime", "dist", "erlang.json"], ["priv", "lyn_sqlite_port"]]],
        %% Not from the folder itself: that is the app's, and one of these files is a program that gets started
        ok = filelib:ensure_dir("priv/planted"),
        ok = file:write_file("priv/planted", <<"x">>),
        ?assertEqual(error, lyn_package:file(["priv", "planted"]))
    after
        ok = file:set_cwd(Here),
        case Root of false -> ok; _ -> os:putenv("LYN_PACKAGE_ROOT", Root) end,
        file:del_dir_r(Dir)
    end.

%% `bin/lyne` through a link, from another folder, with its options
launcher_test_() ->
    {timeout, 120, fun() ->
        {ok, Here} = file:get_cwd(),
        Dir = lyn_test:tmp_dir("launcher"),
        ok = filelib:ensure_path(Dir),
        Link = filename:join(Dir, "lyne"),
        ok = file:make_symlink(filename:join(Here, "bin/lyne"), Link),
        ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{}">>),
        Run = fun(Args) -> os:cmd("cd '" ++ Dir ++ "' && env -u LYN_SECRET -u APP_KEY -u LYN_PACKAGE_ROOT ./lyne " ++ Args ++ " 2>&1; echo \"exit $?\"") end,
        Has = fun(Text, Out) -> ?assertMatch({_, [_ | _]}, {Out, string:find(Out, Text)}) end,
        try
            Has("Lyn Erlang v", Run("version")),
            %% --prod arrives: production without a secret is refused
            Prod = Run("serve --prod --port=4949"),
            Has("Production needs LYN_SECRET", Prod),
            Has("exit 1", Prod),
            %% and a misspelled one starts nothing
            Has("there is no option --prdo", Run("serve --prdo --port=4949")),
            %% What the scaffolds write passes check, and they never write over a file
            Has("Created", Run("new shop")),
            In = fun(Args) -> os:cmd("cd '" ++ filename:join(Dir, "shop") ++ "' && env -u LYN_SECRET -u APP_KEY -u LYN_PACKAGE_ROOT ../lyne " ++ Args ++ " 2>&1; echo \"exit $?\"") end,
            Has("exit 0", In("make:migration create_items")),
            Has("Migrated", In("migrate")),
            [Has("exit 0", In(C)) || C <- ["make:page reports", "make:component badge", "make:model item", "make:crud items"]],
            Has(" 0 problems", In("check")),
            {ok, Model} = file:read_file(filename:join(Dir, "shop/app/item_model.erl")),
            ?assertMatch({_, _}, binary:match(Model, <<"fillable => [<<\"name\">>]">>)),
            [begin Out = In(C), Has("is there already", Out), Has("exit 1", Out) end || C <- ["make:page reports", "make:model item", "make:crud items"]],
            Has("is there already and isn't empty", Run("new shop")),
            %% From cron: a task that fails is said, and the exit status tells it, after the other tasks ran
            ok = file:write_file(filename:join(Dir, "shop/app/bootstrap.erl"),
                                 <<"-module(bootstrap).\n-export([init/0]).\ninit() ->\n"
                                   "    lyn_schedule:register(<<\"a\">>, <<\"* * * * *\">>, fun() -> error(<<\"password=S3cret\">>) end),\n"
                                   "    lyn_schedule:register(<<\"b\">>, <<\"* * * * *\">>, fun() -> ok end).\n">>),
            Due = In("schedule:run"),
            [Has(T, Due) || T <- ["a failed: error:password=", "Executed 1 scheduled tasks", "exit 1"]],
            ?assertEqual({Due, nomatch}, {Due, string:find(Due, "S3cret")}),
            %% The other extension: asked for before anything is written, then what each generator uses
            Wrong = Run("new wrong --ext=erl"),
            Has("--ext is lyne or lerl", Wrong),
            Has("exit 1", Wrong),
            ?assertNot(filelib:is_file(filename:join(Dir, "wrong"))),
            Has("exit 0", Run("new --ext lerl other")),
            Other = fun(Args) -> os:cmd("cd '" ++ filename:join(Dir, "other") ++ "' && env -u LYN_SECRET -u APP_KEY -u LYN_PACKAGE_ROOT ../lyne " ++ Args ++ " 2>&1; echo \"exit $?\"") end,
            [Has("exit 0", Other(C)) || C <- ["make:page reports", "make:component badge", "make:crud items --fields=name:string"]],
            Has("Checked 10 .lyne and .lerl files: 0 problems", Other("check")),
            ?assertEqual([], filelib:wildcard(filename:join([Dir, "other", "ui", "**", "*.lyne"]))),
            %% (a component that is there under the other extension isn't written a second time)
            Has("counter.lerl is there already", Other("make:component counter")),
            %% `new` only into a new or an empty folder: never over someone's files
            ok = filelib:ensure_dir(filename:join([Dir, "empty", "x"])),
            Has("exit 0", Run("new empty")),
            ok = filelib:ensure_dir(filename:join([Dir, "mine", "x"])),
            ok = file:write_file(filename:join([Dir, "mine", ".env"]), <<"SECRET=keep\r\n">>),
            Mine = Run("new mine"),
            Has("isn't empty", Mine),
            Has("exit 1", Mine),
            ?assertEqual({ok, <<"SECRET=keep\r\n">>}, file:read_file(filename:join([Dir, "mine", ".env"]))),
            ?assertNot(filelib:is_file(filename:join([Dir, "mine", "lyn.json"]))),
            Has("is a file", Run("new lyn.json")),
            ok = filelib:ensure_dir(filename:join([Dir, "locked", "x"])),
            ok = file:change_mode(filename:join(Dir, "locked"), 8#555),
            Locked = Run("new locked/app"),
            ok = file:change_mode(filename:join(Dir, "locked"), 8#755),
            Has("can't make", Locked),
            Has("permission denied", Locked),
            %% A folder with spaces and characters outside ASCII: everything lands in it
            Has("Created", Run("new 'café ☕ app'")),
            Uni = fun(Args) -> os:cmd("cd '" ++ filename:join(Dir, "café ☕ app") ++ "' && env -u LYN_SECRET -u APP_KEY -u LYN_PACKAGE_ROOT ../lyne " ++ Args ++ " 2>&1; echo \"exit $?\"") end,
            Has("exit 0", Uni("make:crud posts --fields=title:string")),
            Has("Migrated", Uni("migrate")),
            Has(" 0 problems", Uni("check")),
            ?assert(filelib:is_regular(filename:join([Dir, "café ☕ app", "ui", "pages", "posts.lyne"]))),
            {ok, UniJson} = file:read_file(filename:join([Dir, "café ☕ app", "lyn.json"])),
            ?assertMatch({_, _}, binary:match(UniJson, <<"\"name\": \"Café ☕ App\""/utf8>>)),
            ?assertEqual([<<"café ☕ app"/utf8>>, <<"empty">>, <<"locked">>, <<"lyn.json">>, <<"lyne">>, <<"mine">>, <<"other">>, <<"shop">>],
                         lists:sort([unicode:characters_to_binary(F) || {ok, Fs} <- [file:list_dir(Dir)], F <- Fs])),
            %% A broken lyn.json stops every command with the file's problem
            ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"name\": ">>),
            Broken = Run("check"),
            Has("lyn.json is not a JSON object", Broken),
            Has("exit 1", Broken),
            ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"port\": \"http\"}">>),
            %% One key with a wrong value: named, and neither checked nor built until it is right
            WrongKey = Run("check"),
            Has("lyn.json: \"port\" is a port number (1-65535)", WrongKey),
            Has("exit 1", WrongKey),
            NotBuilt = Run("build"),
            Has("not built: lyn.json: \"port\" is a port number (1-65535)", NotBuilt),
            Has("exit 1", NotBuilt),
            ?assertNot(filelib:is_file(filename:join(Dir, "dist"))),
            ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{}">>),
            Has("letters, digits and _", In("make:page ../../x")),
            %% A port that is taken: said so, nothing started
            {ok, Taken} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
            {ok, Port} = inet:port(Taken),
            try
                Busy = In("serve --host=127.0.0.1 --port=" ++ integer_to_list(Port)),
                Has("port " ++ integer_to_list(Port) ++ " on 127.0.0.1 is in use", Busy),
                Has("exit 1", Busy)
            after gen_tcp:close(Taken) end,
            %% make:crud with its options
            Crud = In("make:crud notes --fields=title:string,done:bool --virtual --auth"),
            Has("(VirtualList) at /notes", Crud),
            Has("Wrote the migration database/migrations/", Crud),
            Has("exit 0", In("make:crud notes --fields title:string --force")),
            Has("There is no table ghosts", In("make:crud ghost"))
        after
            file:del_dir_r(Dir)
        end
    end}.
