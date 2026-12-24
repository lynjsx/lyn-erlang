-module(lyn_first_install_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% What somebody does first: `lyne new` with each preset, the steps it prints, signing up, a CRUD page, migrations. The
%% steps are run as they are printed, by a shell, in a throwaway folder.

%% A folder for the test, with this node's environment as it was afterwards (loading an app reads its .env)
with_base(Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    Saved = [{N, os:getenv(N)} || N <- ["APP_ENV", "APP_KEY", "APP_NAME", "LYN_COMMAND", "LYN_CALLER_CWD"]],
    Base = lyn_test:tmp_dir("first é"),
    ok = filelib:ensure_path(Base),
    try Fun(Base)
    after
        forget(),
        [case V of false -> os:unsetenv(N); _ -> os:putenv(N, V) end || {N, V} <- Saved],
        ok = file:del_dir_r(Base)
    end.

%% (the next app in this node has its own database, users and roles)
forget() ->
    lyn_auth:set_user_loader(undefined),
    try lyn_db:close() catch _:_ -> ok end,
    lyn_state:clear_req(),
    lyn_auth:set_user_loader(undefined),
    lyn_permissions:clear(),
    lyn_rate_limit:reset(),
    [os:unsetenv(N) || N <- ["APP_ENV", "APP_KEY", "APP_NAME"]],
    lyn_state:delete_global(project, current).

cli(Args) -> lyn_crud_tests:capture(fun() -> lyn_cli:main(Args) end).
has(Text, Out) -> ?assertMatch({_, {_, _}}, {Out, binary:match(Out, Text)}).
hasnt(Text, Out) -> ?assertEqual({Out, nomatch}, {Out, binary:match(Out, Text)}).

lyne() -> filename:absname("bin/lyne").

%% A shell's answer: {exit code, all that was said}
shell(Dir, Command) -> shell(Dir, Command, []).
shell(Dir, Command, Env) ->
    Clean = [{N, false} || N <- ["APP_ENV", "APP_KEY", "APP_NAME", "LYN_COMMAND", "LYN_CALLER_CWD", "LYN_PACKAGE_ROOT"]],
    Port = open_port({spawn_executable, "/bin/sh"}, [{args, ["-c", Command]}, {cd, Dir}, {env, Clean ++ Env}, exit_status, binary, stderr_to_stdout]),
    ended(Port, <<>>).

ended(Port, Acc) ->
    receive
        {Port, {data, D}} -> ended(Port, <<Acc/binary, D/binary>>);
        {Port, {exit_status, S}} -> {S, Acc}
    after 120000 -> error({still_running, Acc}) end.

until(Port, Text, Acc) ->
    case binary:match(Acc, Text) of
        nomatch -> receive {Port, {data, D}} -> until(Port, Text, <<Acc/binary, D/binary>>); {Port, {exit_status, S}} -> error({ended, S, Acc}) after 60000 -> error({not_said, Text, Acc}) end;
        _ -> Acc
    end.

free_port() ->
    {ok, S} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, P} = inet:port(S),
    ok = gen_tcp:close(S),
    integer_to_list(P).

steps(Out) ->
    [_, After] = binary:split(Out, <<"Next steps:\n">>),
    [binary:part(L, 2, byte_size(L) - 2) || <<"  ", _/binary>> = L <- binary:split(After, <<"\n">>, [global])].

%% ---------------------------------------------------------------------------------------------
%% The printed steps

%% Copied into a shell as they are, from the folder `new` was started in, they end in a page that answers
printed_steps_test_() ->
    {timeout, 300, fun() -> with_base(fun(Base) ->
        [begin
             Name = "it's my app" ++ Option,
             {0, Out} = shell(Base, unicode:characters_to_list(iolist_to_binary([lyn_starter:shell(lyne()), " new ", lyn_starter:shell(Name), " ", Option]))),
             Steps = steps(Out),
             ?assertMatch(<<"cd 'it'\\''s my app", _/binary>>, hd(Steps)),
             ?assertEqual(<<"dev">>, lists:last(binary:split(lists:last(Steps), <<" ">>, [global]))),
             Port = free_port(),
             Server = open_port({spawn_executable, "/bin/sh"}, [{args, ["-c", unicode:characters_to_list(iolist_to_binary(["set -e\n", lists:join("\n", lists:droplast(Steps)), "\nexec ", lists:last(Steps)]))]},
                                                              {cd, Base}, {env, [{"PORT", Port}, {"LYN_COMMAND", false}, {"LYN_CALLER_CWD", false}, {"LYN_PACKAGE_ROOT", false}]}, exit_status, binary, stderr_to_stdout]),
             {os_pid, Pid} = erlang:port_info(Server, os_pid),
             try
                 has(list_to_binary("Studio: http://127.0.0.1:" ++ Port ++ "/_lyn/studio"), until(Server, <<"/_lyn/admin">>, <<>>)),
                 {ok, {{_, 200, _}, _, Body}} = httpc:request("http://127.0.0.1:" ++ Port ++ Path),
                 has(Text, unicode:characters_to_binary(Body)),
                 {ok, {{_, 200, _}, _, _}} = httpc:request("http://127.0.0.1:" ++ Port ++ "/_lyn/studio")
             after
                 os:cmd("kill " ++ integer_to_list(Pid)),
                 ended(Server, <<>>)
             end
         end || {Option, Path, Text} <- [{"", "/register", <<"Sign up">>}, {" --minimal", "/", <<"Welcome to">>}, {" --api", "/api/items", <<"[]">>}, {" --saas", "/login", <<"Sign in">>}]]
    end) end}.

%% By its name when that is this program, also through a link, and by its path when `lyne` is another program or none
name_on_the_path_test_() ->
    {timeout, 120, fun() -> with_base(fun(Base) ->
        Bin = filename:join(Base, "bin"),
        ok = filelib:ensure_path(Bin),
        ok = file:make_symlink(lyne(), filename:join(Bin, "lyne")),
        Path = [{"PATH", Bin ++ ":" ++ os:getenv("PATH")}, {"HOME", Base}],
        {0, A} = shell(Base, "lyne new a", Path),
        ?assertEqual([<<"cd a">>, <<"lyne migrate">>, <<"lyne dev">>], steps(A)),
        ok = file:delete(filename:join(Bin, "lyne")),
        ok = file:write_file(filename:join(Bin, "lyne"), <<"#!/bin/sh\necho another\n">>),
        ok = file:change_mode(filename:join(Bin, "lyne"), 8#755),
        {0, B} = shell(Base, unicode:characters_to_list(iolist_to_binary([lyn_starter:shell(lyne()), " new b --minimal"])), Path),
        ?assertEqual([<<"cd b">>, <<(lyn_starter:shell(lyne()))/binary, " dev">>], steps(B)),
        {ok, Left} = file:list_dir(Base),
        ?assertEqual(["a", "b", "bin"], lists:sort(Left))
    end) end}.

%% What is wrong is said in one line, and nothing is written
refusals_test_() ->
    {timeout, 300, fun() -> with_base(fun(Base) ->
        L = unicode:characters_to_list(lyn_starter:shell(lyne())),
        ok = filelib:ensure_path(filename:join(Base, "full")),
        ok = file:write_file(filename:join([Base, "full", "mine"]), <<"x">>),
        {ok, Before} = file:list_dir(Base),
        [begin
             {Code, Out} = shell(Base, L ++ " " ++ Args),
             ?assertEqual({Args, case Text of <<"there is no option", _/binary>> -> 2; _ -> 1 end, 1}, {Args, Code, length(binary:split(string:trim(Out), <<"\n">>, [global]))}),
             has(Text, Out)
         end || {Args, Text} <- [
             {"mak:page x", <<"there is no command mak:page (see ">>}, {"new x --blog", <<"there is no option --blog for new; it has --ext">>}, {"new x -q", <<"there is no option -q for new">>},
             {"new x --preset=blog", <<"there is no preset blog; there are default, minimal, api, saas">>}, {"new x --api --saas", <<"are two presets">>},
             {"new x --saas=1", <<"--saas takes no value">>}, {"new x --ext", <<"the value of --ext is missing">>}, {"new", <<"new my-app">>}, {"new x y", <<"new takes less than this: x y">>},
             {"new full", <<"isn't empty">>}, {"new full/mine", <<"is a file">>}, {"make:page", <<"make:page needs a name">>},
             {"dev --port=abc", <<"--port takes a number, not abc">>}, {"dev --port=70000", <<"--port=70000 isn't possible">>}, {"check --prod", <<"there is no option --prod for check; it has none">>},
             {"check nowhere", <<"there is no folder ">>}, {"dev nowhere", <<"there is no folder ">>}
             | [{C, <<"There is no lyn.json in ">>} || C <- ["check", "dev", "serve", "build", "migrate", "migrate:status", "migrate:rollback", "make:page x", "make:component x", "make:model x",
                                                             "make:migration x", "make:crud x --fields=a:string", "ui:list", "ui:add --all", "schedule:list", "schedule:run", "queue:failed", "queue:work"]]
         ]],
        {ok, After} = file:list_dir(Base),
        ?assertEqual(Before, After)
    end) end}.

%% A computer without Erlang, or with an old one, is told what it needs
needs_test_() ->
    {timeout, 60, fun() -> with_base(fun(Base) ->
        Copy = filename:join(Base, "lyn"),
        [ok = filelib:ensure_path(filename:join(Base, D)) || D <- ["lyn/bin", "none", "old"]],
        {ok, _} = file:copy(lyne(), filename:join(Copy, "bin/lyne")),
        [ok = file:make_symlink(os:find_executable(T), filename:join([Base, D, T])) || D <- ["none", "old"], T <- ["bash", "dirname", "readlink", "find", "cat", "rm", "mkdir", "sleep"]],
        ok = file:write_file(filename:join(Base, "old/erl"), <<"#!/bin/sh\nprintf 25\n">>),
        ok = file:change_mode(filename:join(Base, "old/erl"), 8#755),
        [begin
             {1, Out} = shell(Base, "bash lyn/bin/lyne new my-app", [{"PATH", filename:join(Base, D)}]),
             has(Text, Out),
             has(<<"sudo add-apt-repository">>, Out),
             ?assertNot(filelib:is_dir(filename:join(Base, "my-app")))
         end || {D, Text} <- [{"none", <<"needs Erlang/OTP 27 or newer, and erl isn't there">>}, {"old", <<"needs Erlang/OTP 27 or newer, and this is 25">>}]]
    end) end}.

%% ---------------------------------------------------------------------------------------------
%% The presets

files_test() ->
    with_base(fun(Base) ->
        [begin
             Dir = filename:join(Base, binary_to_list(Preset) ++ Ext),
             _ = cli(["new", Dir, "--preset", binary_to_list(Preset), "--ext=" ++ Ext]),
             {ok, #{mode := Mode}} = {ok, mode(filename:join(Dir, ".env"))},
             ?assertEqual(8#600, Mode band 8#777),
             ?assertEqual({Preset, []}, {Preset, maps:get(errors, lyn_project:check_all(Dir))}),
             ?assertEqual([], [F || F <- filelib:wildcard("**", Dir), lists:suffix(case Ext of "lyne" -> ".lerl"; _ -> ".lyne" end, F)]),
             {ok, Ignore} = file:read_file(filename:join(Dir, ".gitignore")),
             [?assert(lists:member(L, binary:split(Ignore, <<"\n">>, [global]))) || L <- [<<".env">>, <<"/.lyn-cache/">>, <<"/dist/">>, <<"/build/">>, <<"/storage/">>, <<"/database/*.sqlite">>]],
             forget()
         end || Preset <- lyn_starter:presets(), Ext <- ["lyne", "lerl"]],
        %% A folder with .git only is a new one
        ok = filelib:ensure_path(filename:join(Base, "cloned/.git")),
        has(<<"Created">>, cli(["new", filename:join(Base, "cloned"), "--minimal"])),
        %% A name that would be code in the page or in .env isn't taken over
        Odd = filename:join(Base, "a\"{1}$(x)"),
        _ = cli(["new", Odd]),
        ?assertEqual([], maps:get(errors, lyn_project:check_all(Odd))),
        {ok, Env} = file:read_file(filename:join(Odd, ".env")),
        has(<<"APP_NAME=\"A{1}(x)\"\n">>, Env)
    end).

mode(File) ->
    {ok, Info} = file:read_file_info(File),
    #{mode => element(8, Info)}.

rpc(Client, Page, Fn, Args) ->
    Res = #{body := Body} = lyn_test:rpc(Client, <<"lyne_ui_pages_", Page/binary, ":", Fn/binary>>, Args),
    {maps:get(client, Res, Client), maps:get(status, Res), lyn_json:decode(Body)}.

signed_up(Dir, Name, Email) ->
    {C, 200, #{<<"ok">> := true, <<"result">> := #{<<"ok">> := true}}} = rpc(lyn_test:new(Dir), <<"register">>, <<"sign_up">>, [Name, Email, <<"long enough">>]),
    C.

sign_up_and_in_test() ->
    with_base(fun(Base) ->
        Dir = filename:join(Base, "shop"),
        _ = cli(["new", Dir]),
        has(<<"_create_users.sql">>, cli(["migrate", Dir])),
        C0 = lyn_test:new(Dir),
        ?assertMatch(#{status := 302}, lyn_test:get(C0, <<"/dashboard">>)),
        Home = lyn_test:get(C0, <<"/">>),
        ok = lyn_test:assert_see(Home, <<"href=\"/register\"">>),
        ok = lyn_test:assert_see(Home, <<"<title>Shop</title>">>),
        ok = lyn_test:assert_see(lyn_test:get(C0, <<"/login">>), <<"<title>Sign in</title>">>),
        %% What sign-up refuses
        [begin
             {_, 200, #{<<"result">> := R}} = rpc(C0, <<"register">>, <<"sign_up">>, Args),
             ?assertMatch({Args, #{<<"ok">> := false, <<"message">> := <<_, _/binary>>}}, {Args, R})
         end || Args <- [[<<"Al">>, <<"al@example.com">>, <<"short">>], [<<"  ">>, <<"al@example.com">>, <<"long enough">>], [<<"Al">>, <<"no address">>, <<"long enough">>], [1, null, #{}]]],
        ?assertEqual([], lyn_db:query(<<"SELECT id FROM users">>)),
        Al = signed_up(Dir, <<" Al ">>, <<" Al@Example.com">>),
        ok = lyn_test:assert_see(lyn_test:get(Al, <<"/dashboard">>), <<"Hello Al">>),
        [#{<<"email">> := <<"al@example.com">>, <<"role">> := <<"member">>, <<"password_hash">> := <<"pbkdf2_sha256$", _/binary>>}] = lyn_db:query(<<"SELECT * FROM users">>),
        {_, 200, #{<<"result">> := #{<<"ok">> := false}}} = rpc(C0, <<"register">>, <<"sign_up">>, [<<"Eve">>, <<"AL@example.com">>, <<"another password">>]),
        ?assertMatch([#{<<"name">> := <<"Al">>}], lyn_db:query(<<"SELECT * FROM users">>)),
        %% Sign-in: the same answer for a wrong password and for nobody
        lyn_rate_limit:reset(),
        [?assertMatch({_, 200, #{<<"result">> := #{<<"ok">> := false, <<"message">> := <<"Wrong email or password">>}}}, rpc(C0, <<"login">>, <<"sign_in">>, Args))
            || Args <- [[<<"al@example.com">>, <<"wrong">>], [<<"nobody@example.com">>, <<"long enough">>], [null, 1]]],
        {In, 200, #{<<"result">> := #{<<"ok">> := true}}} = rpc(C0, <<"login">>, <<"sign_in">>, [<<"al@example.com">>, <<"long enough">>]),
        ok = lyn_test:assert_status(lyn_test:get(In, <<"/dashboard">>), 200),
        %% Tries are limited
        Codes = [element(2, rpc(C0, <<"login">>, <<"sign_in">>, [null, null])) || _ <- lists:seq(1, 12)],
        ?assertEqual(429, lists:last(Codes)),
        %% Sign-out ends the session, and a removed account has none
        Out = lyn_test:rpc(In, <<"lyne_ui_components_sign_out:end_session">>, []),
        ok = lyn_test:assert_status(Out, 200),
        ?assertMatch(#{status := 302}, lyn_test:get(maps:get(client, Out, In), <<"/dashboard">>)),
        _ = lyn_db:execute(<<"DELETE FROM users">>),
        ?assertMatch(#{status := 302}, lyn_test:get(Al, <<"/dashboard">>))
    end).

%% In --saas each person has their own projects, and nothing answers without a sign-in
saas_test() ->
    with_base(fun(Base) ->
        Dir = filename:join(Base, "saas"),
        _ = cli(["new", Dir, "--saas"]),
        _ = cli(["migrate", Dir]),
        Nobody = lyn_test:new(Dir),
        [?assertMatch({P, #{status := 302}}, {P, lyn_test:get(Nobody, P)}) || P <- [<<"/projects">>, <<"/settings">>, <<"/dashboard">>]],
        [?assertMatch({F, {_, 401, _}}, {F, rpc(Nobody, Page, F, A)}) || {Page, F, A} <- [
            {<<"projects">>, <<"add_project">>, [<<"x">>, <<"free">>]}, {<<"projects">>, <<"remove_project">>, [1]},
            {<<"settings">>, <<"save_name">>, [<<"x">>]}, {<<"settings">>, <<"save_password">>, [<<"a">>, <<"b">>]}]],
        Al = signed_up(Dir, <<"Al">>, <<"al@example.com">>),
        Bo = signed_up(Dir, <<"Bo">>, <<"bo@example.com">>),
        {_, 200, #{<<"result">> := [#{<<"id">> := Id, <<"name">> := <<"Al's">>}]}} = rpc(Al, <<"projects">>, <<"add_project">>, [<<"Al's">>, <<"pro">>]),
        ?assertMatch({_, 200, #{<<"result">> := [#{<<"name">> := <<"Bo's">>}]}}, rpc(Bo, <<"projects">>, <<"add_project">>, [<<"Bo's">>, <<"free">>])),
        ?assertMatch({_, 422, _}, rpc(Bo, <<"projects">>, <<"add_project">>, [<<"x">>, <<"gold">>])),
        ?assertMatch({_, 200, #{<<"result">> := [#{<<"name">> := <<"Bo's">>}]}}, rpc(Bo, <<"projects">>, <<"remove_project">>, [Id])),
        Page = lyn_test:get(Al, <<"/projects">>),
        ok = lyn_test:assert_see(Page, <<"Al&#039;s">>),
        ok = lyn_test:assert_dont_see(Page, <<"Bo&#039;s">>),
        ?assertMatch({_, 200, #{<<"result">> := []}}, rpc(Al, <<"projects">>, <<"remove_project">>, [Id])),
        %% Settings change the account of whoever is signed in
        ?assertMatch({_, 200, #{<<"result">> := <<"Saved">>}}, rpc(Al, <<"settings">>, <<"save_name">>, [<<"Alma">>])),
        ?assertMatch({_, 422, _}, rpc(Al, <<"settings">>, <<"save_name">>, [<<" ">>])),
        ?assertMatch({_, 422, #{<<"error">> := <<"The current password is wrong">>}}, rpc(Al, <<"settings">>, <<"save_password">>, [<<"wrong">>, <<"a new password">>])),
        ?assertMatch({_, 422, _}, rpc(Al, <<"settings">>, <<"save_password">>, [<<"long enough">>, <<"short">>])),
        ?assertMatch({_, 200, _}, rpc(Al, <<"settings">>, <<"save_password">>, [<<"long enough">>, <<"a new password">>])),
        ?assertMatch({_, 200, #{<<"result">> := #{<<"ok">> := true}}}, rpc(Nobody, <<"login">>, <<"sign_in">>, [<<"al@example.com">>, <<"a new password">>])),
        ?assertEqual([<<"Alma">>, <<"Bo">>], [N || #{<<"name">> := N} <- lyn_db:query(<<"SELECT name FROM users ORDER BY id">>)])
    end).

%% The forms in the browser: what they send, and what they show of the answer
forms_test() ->
    with_base(fun(Base) ->
        Dir = filename:join(Base, "forms"),
        _ = cli(["new", Dir, "--saas"]),
        _ = cli(["migrate", Dir]),
        In = signed_up(Dir, <<"Al">>, <<"al@example.com">>),
        Try = fun(Client, Path, Fill, Answer) ->
            #{status := 200, body := Html} = lyn_test:get(Client, Path),
            {ok, #{<<"result">> := Result}} = lyn_test:browser_eval(Html, iolist_to_binary([<<"
                const sent = [], went = [];
                window.fetch = globalThis.fetch = async (url, o) => {
                    sent.push(JSON.parse(o.body));
                    const text = JSON.stringify({ ok: true, result: ">>, lyn_json:encode(Answer), <<" });
                    return { ok: true, status: 200, headers: { get: () => 'application/json' }, text: async () => text, json: async () => JSON.parse(text) };
                };
                window.location.assign = (to) => went.push(to);
                const inputs = [...document.querySelectorAll('form')[0].querySelectorAll('input')];
                for (const [i, v] of ">>, lyn_json:encode(Fill), <<".entries()) { inputs[i].value = v; inputs[i].dispatchEvent(new Event('input', { bubbles: true })); await flush(); }
                document.querySelectorAll('form')[0].dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
                for (let i = 0; i < 5; i++) { await flush(); await new Promise((r) => setTimeout(r, 5)); }
                return [sent.map((s) => [s.fn, s.args]), went, document.querySelector('main').textContent];
            ">>])),
            Result
        end,
        Nobody = lyn_test:new(Dir),
        ?assertMatch([[[<<"lyne_ui_pages_register:sign_up">>, [<<"Al">>, <<"a@b.co">>, <<"long enough">>]]], [<<"/dashboard">>], _],
                     Try(Nobody, <<"/register">>, [<<"Al">>, <<"a@b.co">>, <<"long enough">>], #{<<"ok">> => true})),
        [[[<<"lyne_ui_pages_login:sign_in">>, [<<"a@b.co">>, <<"wrong">>]]], [], Said] =
            Try(Nobody, <<"/login">>, [<<"a@b.co">>, <<"wrong">>], #{<<"ok">> => false, <<"message">> => <<"Wrong email or password">>}),
        has(<<"Wrong email or password">>, Said),
        [[[<<"lyne_ui_pages_projects:add_project">>, [<<"Tea">>, <<"free">>]]], [], Rows] =
            Try(In, <<"/projects">>, [<<"Tea">>], [#{<<"id">> => 1, <<"name">> => <<"Tea house">>, <<"plan">> => <<"free">>}]),
        has(<<"Tea house">>, Rows),
        [[[<<"lyne_ui_pages_settings:save_name">>, [<<"Alma">>]]], [], Saved] = Try(In, <<"/settings">>, [<<"Alma">>], <<"Saved">>),
        has(<<"Saved">>, Saved)
    end).

api_test() ->
    with_base(fun(Base) ->
        Dir = filename:join(Base, "api"),
        _ = cli(["new", Dir, "--api"]),
        _ = cli(["migrate", Dir]),
        C = lyn_test:new(Dir),
        ok = lyn_test:assert_status(lyn_test:get(C, <<"/">>), 200),
        #{status := 201, body := Made} = lyn_test:post_json(C, <<"/api/items">>, #{<<"name">> => <<"Tea">>}),
        #{<<"id">> := Id} = lyn_json:decode(Made),
        ok = lyn_test:assert_status(lyn_test:post_json(C, <<"/api/items">>, #{}), 422),
        ok = lyn_test:assert_see(lyn_test:get(C, <<"/api/items">>), <<"Tea">>),
        ok = lyn_test:assert_see(lyn_test:get(C, <<"/api/items/", (integer_to_binary(Id))/binary>>), <<"Tea">>),
        ok = lyn_test:assert_status(lyn_test:get(C, <<"/api/items/99">>), 404)
    end).

%% The first pages of README.md and docs/getting-started.md, pasted into a new app
guides_first_page_test() ->
    with_base(fun(Base) ->
        Dir = filename:join(Base, "guide"),
        _ = cli(["new", Dir]),
        [begin
             {ok, Text} = file:read_file(Guide),
             {match, [Code]} = re:run(Text, <<"```erlang\n(.*?)```">>, [dotall, {capture, [1], binary}]),
             ok = file:write_file(filename:join(Dir, File), Code)
         end || {Guide, File} <- [{"README.md", "ui/pages/index.lyne"}, {"docs/getting-started.md", "ui/pages/hello.lyne"}]],
        ?assertEqual([], maps:get(errors, lyn_project:check_all(Dir))),
        C = lyn_test:new(Dir),
        ok = lyn_test:assert_see(lyn_test:get(C, <<"/">>), <<"Total: ">>),
        ok = lyn_test:assert_see(lyn_test:get(C, <<"/hello">>), <<"Hello">>)
    end).

%% ---------------------------------------------------------------------------------------------
%% make:crud, and the way into its page that it prints

crud_test() ->
    with_base(fun(Base) ->
        Dir = filename:join(Base, "shop"),
        _ = cli(["new", Dir]),
        Out = cli(["make:crud", "LogEntry", "name:string", "price:float:nullable", Dir]),
        ?assertEqual([<<"lyne migrate">>, <<"lyne dev">>, <<"Open http://127.0.0.1:8080/log-entries">>], lists:sublist(steps(Out), 3)),
        has(<<"permission log_entries.manage">>, Out),
        has(<<"sign up at http://127.0.0.1:8080/register">>, Out),
        %% (made again before the migration has run: one migration is enough)
        Again = cli(["make:crud", "LogEntry", "--fields=name:string", "--force", Dir]),
        hasnt(<<"Wrote the migration">>, Again),
        has(<<"lyne migrate">>, Again),
        _ = cli(["migrate", Dir]),
        Al = signed_up(Dir, <<"Al">>, <<"you@example.com">>),
        ?assertMatch(#{status := 302}, lyn_test:get(lyn_test:new(Dir), <<"/log-entries">>)),
        ?assertMatch(#{status := 403}, lyn_test:get(Al, <<"/log-entries">>)),
        %% The first way in: the line for Studio's SQL Runner, as printed
        {match, [Sql]} = re:run(Out, <<"^  (UPDATE users .*)$">>, [multiline, {capture, [1], binary}]),
        #{changes := 1} = lyn_db:execute(Sql),
        ?assertMatch(#{status := 200}, lyn_test:get(Al, <<"/log-entries">>)),
        ?assertMatch({_, 200, #{<<"result">> := #{<<"items">> := [#{<<"name">> := <<"Tea">>}]}}}, rpc(Al, <<"log_entries">>, <<"save_row">>, [null, #{<<"name">> => <<"Tea">>}, 1])),
        %% The second: the line for app/bootstrap.erl, as printed
        _ = lyn_db:execute(<<"UPDATE users SET role = 'member'">>),
        ?assertMatch(#{status := 403}, lyn_test:get(Al, <<"/log-entries">>)),
        {match, [Line]} = re:run(Out, <<"^  (lyn_permissions:define_role.*)$">>, [multiline, {capture, [1], binary}]),
        Boot = filename:join(Dir, "app/bootstrap.erl"),
        {ok, Source} = file:read_file(Boot),
        ok = file:write_file(Boot, binary:replace(Source, <<"lyn_permissions:define_role(<<\"member\">>, []),">>, Line)),
        #{cookies := Cookies} = Al,
        ?assertMatch(#{status := 200}, lyn_test:get((lyn_test:new(Dir))#{cookies => Cookies}, <<"/log-entries">>)),
        %% The accounts are for admins: no line that lets everybody in
        Users = cli(["make:crud", "User", Dir]),
        has(<<"permission users.manage">>, Users),
        hasnt(<<"define_role">>, Users)
    end).

crud_public_test() ->
    with_base(fun(Base) ->
        Dir = filename:join(Base, "open"),
        _ = cli(["new", Dir, "--minimal"]),
        has(<<"This app has no page /login yet">>, cli(["make:crud", "secret", "--auth", "--fields", "name:string", Dir])),
        Out = cli(["make:crud", "tea", "--public", "--fields", "name:string", Dir]),
        has(<<"Everybody may open the page">>, Out),
        _ = cli(["migrate", Dir]),
        C = lyn_test:new(Dir),
        ok = lyn_test:assert_status(lyn_test:get(C, <<"/teas">>), 200),
        ?assertMatch({_, 200, _}, rpc(C, <<"teas">>, <<"save_row">>, [null, #{<<"name">> => <<"Oolong">>}, 1])),
        ?assertMatch({_, 401, _}, rpc(C, <<"secrets">>, <<"save_row">>, [null, #{<<"name">> => <<"x">>}, 1])),
        Cfg = lyn_config:load(Dir),
        [?assertMatch({_, {crud, <<_, _/binary>>}}, {Spec, try lyn_crud:generate(<<"cup">>, Cfg, #{fields => Spec}) catch error:E -> E end})
            || Spec <- [<<"name:strnig">>, <<"name:string:maybe">>, <<"name:string:nullable:x">>]],
        ?assertNot(filelib:is_file(filename:join(Dir, "ui/pages/cups.lyne")))
    end).

%% ---------------------------------------------------------------------------------------------
%% Migrations and the other commands

migration_order_test() ->
    with_base(fun(Base) ->
        Dir = filename:join(Base, "m"),
        _ = cli(["new", Dir, "--minimal"]),
        has(<<"There are no migrations in database/migrations yet">>, cli(["migrate", Dir])),
        has(<<"There are no migrations">>, cli(["migrate:status", Dir])),
        has(<<"Nothing to roll back">>, cli(["migrate:rollback", Dir])),
        %% Made in one second, and by the generator too: they keep the order
        [_ = cli(["make:migration", N, Dir]) || N <- ["create_zebras", "create_order_table", "add_x"]],
        _ = cli(["make:crud", "ant", "--fields=name:string", Dir]),
        Folder = filename:join(Dir, "database/migrations"),
        Names = [re:replace(N, <<"^\\d{4}_\\d\\d_\\d\\d_\\d{6}_">>, <<>>, [{return, binary}]) || N <- lyn_migrator:names(Folder)],
        ?assertEqual([<<"create_zebras.sql">>, <<"create_order_table.sql">>, <<"add_x.sql">>, <<"create_ants.sql">>], Names),
        has(<<"Migrated ">>, cli(["migrate", Dir])),
        ?assertEqual([], [<<"zebras">>, <<"order">>, <<"items">>, <<"ants">>] -- lyn_db:tables()),
        %% Rolled back stays rolled back, whatever command comes next
        has(<<"Rolled back ">>, cli(["migrate:rollback", Dir])),
        _ = cli(["schedule:list", Dir]),
        hasnt(<<"[x]">>, cli(["migrate:status", Dir])),
        %% The newest name's second + 1, over the end of a day and a year; a name with a day that there isn't is no error
        [begin
             F = filename:join(Base, "f" ++ integer_to_list(erlang:unique_integer([positive]))),
             ok = filelib:ensure_path(F),
             [ok = file:write_file(filename:join(F, G), <<>>) || G <- Given],
             ?assertEqual(Want, lyn_migrator:file_name(F, "x"))
         end || {Given, Want} <- [{["2999_12_31_235959_a.sql", "0001_old.sql", "x.erl"], "3000_01_01_000000_x.sql"}, {["2999_02_28_235959_a.erl"], "2999_03_01_000000_x.sql"},
                                  {["2999_02_31_000000_a.sql"], "2999_02_28_000001_x.sql"}]]
    end).

lists_test() ->
    with_base(fun(Base) ->
        Dir = filename:join(Base, "lists"),
        _ = cli(["new", Dir, "--minimal"]),
        os:putenv("LYN_CALLER_CWD", filename:join(Dir, "ui")),
        Tasks = lyn_schedule:tasks(),
        lyn_schedule:clear(),
        try
            has(<<"No scheduled tasks">>, cli(["schedule:list"])),
            has(<<"No scheduled tasks">>, cli(["schedule:run"])),
            has(<<"No failed jobs">>, cli(["queue:failed"])),
            ok = lyn_schedule:register(<<"nightly">>, <<"0 3 * * *">>, fun() -> ok end),
            has(<<"0 3 * * *  nightly">>, cli(["schedule:list"])),
            _ = lyn_queue:enqueue(<<"nobody">>, #{}, #{max_attempts => 1}),
            _ = lyn_queue:run_next(),
            has(<<"default  nobody (attempts: 1): ">>, cli(["queue:failed"])),
            %% The components, one by one and all; those that are there are kept
            has(<<"[ ] DataTable">>, cli(["ui:list"])),
            has(<<"pagination.lyne">>, cli(["ui:add", "Pagination"])),
            has(<<"[x] Pagination">>, cli(["ui:list"])),
            All = cli(["ui:add", "--all"]),
            has(<<"data_table.lyne">>, All),
            hasnt(<<"pagination.lyne">>, All),
            has(<<"Every component is there already">>, cli(["ui:add", "--all", Dir])),
            has(<<"pagination.lyne">>, cli(["ui:add", "--all", "--force"])),
            ?assertEqual([], maps:get(errors, lyn_project:check_all(Dir)))
        after
            lyn_schedule:clear(),
            [lyn_state:put_global(schedule_tasks, N, T) || #{name := N} = T <- Tasks]
        end
    end).

%% A page that says nothing about its title has the app's name: lyn.json's, .env's or its folder's
title_test() ->
    with_base(fun(Base) ->
        Dir = filename:join(Base, "tea-shop"),
        ok = filelib:ensure_path(filename:join(Dir, "ui/pages")),
        ok = file:write_file(filename:join(Dir, "ui/pages/index.lyne"), <<"-page(\"/\").\nindex() -> <p>x</p>.\n">>),
        Title = fun() -> forget(), {match, [T]} = re:run(maps:get(body, lyn_test:get(lyn_test:new(Dir), <<"/">>)), <<"<title>(.*?)</title>">>, [{capture, [1], binary}]), T end,
        ?assertEqual(<<"tea-shop">>, Title()),
        ok = file:write_file(filename:join(Dir, ".env"), <<"APP_NAME=\"Tea & Co\"\n">>),
        ?assertEqual(<<"Tea &amp; Co">>, Title()),
        ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"name\": \"Leaves\"}">>),
        ?assertEqual(<<"Leaves">>, Title())
    end).

%% Studio's mail list deletes the files that Lyn made there and no others
mail_files_test() ->
    with_base(fun(Base) ->
        Folder = filename:join(Base, "mail"),
        ok = filelib:ensure_path(Folder),
        Mine = ["notes.json", "0000000000000001.json", "0000000000000001-aaaa.json", "0000000000000001-aaaaaaaa.json.bak", "draft.tmp", "0123456789ab.tmp.json"],
        Lyns = ["0000000000000001-aaaaaaaa.json", "0123456789ab.tmp"],
        [begin
             F = filename:join(Folder, N),
             ok = file:write_file(F, <<"{}">>),
             ok = file:change_time(F, {{2020, 1, 1}, {0, 0, 0}})
         end || N <- Mine ++ Lyns],
        ?assertEqual([], lyn_activity:mails(Base)),
        {ok, Left} = file:list_dir(Folder),
        ?assertEqual(lists:sort(Mine), lists:sort(Left)),
        ok = lyn_activity:clear_mails(Base),
        {ok, Kept} = file:list_dir(Folder),
        ?assertEqual(lists:sort(Mine), lists:sort(Kept))
    end).
