-module(lyn_remote_demo_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

%% Demos of components from GitHub: somebody else's code. It runs in an Erlang of its own, without the app's secrets,
%% with limits, and only when every function it would call is one that computes or builds the page.

-define(BADGE, <<"-module(badge).\n-component.\nbadge(#{<<\"label\">> := L}) ->\n    N = state(0),\n"
                 "    <button class=\"badge\" title=\"Né\" onClick={fun() -> N := N + 1 end}>{L} {N}</button>.\n"/utf8>>).

demo(Body) -> demo(Body, <<>>).
demo(Body, Extra) -> <<Extra/binary, "-component.\ndemo() ->\n    ", Body/binary, ".\n">>.

err(Fun) -> try Fun(), no_error catch error:{ui_kit, Message} -> Message end.

%% With a TMPDIR of its own: what a run leaves there is seen
with_tmp(Fun) ->
    Dir = lyn_test:tmp_dir("remote demo"),
    ok = filelib:ensure_path(Dir),
    Saved = os:getenv("TMPDIR"),
    os:putenv("TMPDIR", Dir),
    try
        Result = Fun(Dir),
        ?assertEqual({ok, []}, file:list_dir(Dir)),
        Result
    after
        case Saved of false -> os:unsetenv("TMPDIR"); _ -> os:putenv("TMPDIR", Saved) end,
        file:del_dir_r(Dir)
    end.

%% Programs of this checkout's demos that are still there
running() ->
    Mine = filename:join(code:lib_dir(lyn), "ebin") ++ " -s lyn_remote_demo",
    [L || L <- string:split(os:cmd("ps -A -o command="), "\n", all), string:find(L, Mine) =/= nomatch, string:find(L, "ps -A") =:= nomatch].

page_test_() ->
    {timeout, 60, fun() ->
        with_tmp(fun(_) ->
            Html = lyn_remote_demo:render(?BADGE, demo(<<"<p><Badge label=\"Démo </script>\" /></p>"/utf8>>), <<"Badge <b> ✓"/utf8>>),
            Has = fun(Text) -> ?assertMatch({_, {_, _}}, {Text, binary:match(Html, Text)}) end,
            Has(<<"<title>Badge &lt;b&gt; ✓</title>"/utf8>>),
            Has(<<"title=\"Né\""/utf8>>),
            Has(<<"Démo &lt;/script&gt;"/utf8>>),
            %% The runtime is in the page, which has no server to ask for it
            Has(lyn_browser_runtime:script(<<"lyn">>)),
            ?assertEqual(nomatch, re:run(Html, <<"<script[^>]* src=">>)),
            %% Nothing of it came into this Erlang
            ?assertEqual({false, undefined, undefined},
                         {code:is_loaded(lyn_studio_demo), lyn_component_registry:get(<<"badge">>), lyn_component_registry:get(<<"lyn_studio_demo:demo">>)})
        end)
    end}.

%% The child gets a home of its own and none of this program's environment
environment_test() ->
    os:putenv("LYN_DEMO_T_SECRET", "s3cret"),
    try
        Env = maps:from_list(lyn_remote_demo:environment("/some/where", "a mark")),
        ?assertEqual(false, maps:get("LYN_DEMO_T_SECRET", Env)),
        ?assertMatch(#{"HOME" := "/some/where", "TMPDIR" := "/some/where", "PATH" := "/usr/bin:/bin"}, Env),
        Kept = [N || {N, V} <- maps:to_list(Env), V =/= false],
        ?assertEqual(["BINDIR", "EMU", "ERL_CRASH_DUMP_BYTES", "HOME", "LYN_DEMO_MARK", "LYN_PACKAGE_ROOT", "PATH", "PROGNAME", "ROOTDIR", "TMPDIR"], lists:sort(Kept)),
        %% Everything else that this program has is taken away, but for the language and the time zone
        ?assertEqual([], [N || {N, _} <- os:env(), not is_map_key(N, Env), not lists:member(N, ["LANG", "LC_ALL", "LC_CTYPE", "TZ", "LD_LIBRARY_PATH", "SYSTEMROOT"])])
    after os:unsetenv("LYN_DEMO_T_SECRET") end.

limits_test_() ->
    {timeout, 120, fun() ->
        with_tmp(fun(_) ->
            Run = fun(Body, Limits) -> err(fun() -> lyn_remote_demo:render(?BADGE, demo(Body), <<"t">>, Limits) end) end,
            Before = erlang:monotonic_time(millisecond),
            ?assertEqual(<<"The demo was stopped: it took longer than 1.5 seconds">>,
                         Run(<<"X = (fun F(N) -> F(N + 1) end)(1), <p>{X}</p>">>, #{time => 1500})),
            ?assert(erlang:monotonic_time(millisecond) - Before < 10000),
            ?assertEqual(<<"The demo was stopped: it made more than 100000 bytes">>,
                         Run(<<"<p>{binary:copy(<<\"a\">>, 200000)}</p>">>, #{output => 100000})),
            ?assertEqual(<<"The demo was stopped: it made more than 50000 bytes">>,
                         Run(<<"[io:put_chars(user, binary:copy(<<\"a\">>, 1000)) || _ <- lists:seq(1, 200)], <p>x</p>">>, #{output => 50000})),
            %% All the memory there is
            ?assertMatch(<<"The demo ", _/binary>>, Run(<<"X = (fun F(L) -> F([L, L | L]) end)([1]), <p>{X}</p>">>, #{})),
            %% Nothing goes on running
            ?assertEqual([], running())
        end)
    end}.

failures_test_() ->
    {timeout, 60, fun() ->
        with_tmp(fun(_) ->
            Run = fun(Demo) -> err(fun() -> lyn_remote_demo:render(?BADGE, Demo, <<"t">>) end) end,
            ?assertMatch(<<"The demo doesn't work: demo.lyne:", _/binary>>, Run(demo(<<"<p>">>))),
            Crash = Run(demo(<<"X = hd(tl([1])), <p>{X}</p>">>)),
            ?assertMatch(<<"The demo doesn't work: error: badarg", _/binary>>, Crash),
            ?assertMatch(<<"The demo doesn't work: The demo calls os:cmd/1. ", _/binary>>, Run(demo(<<"<p>{os:cmd(\"id\")}</p>">>))),
            ?assertMatch(<<"The demo doesn't work: The demo calls erlang:halt/1. ", _/binary>>, Run(demo(<<"halt(0), <p>x</p>">>)))
        end)
    end}.

%% What the other Erlang does with a source, seen from inside
made_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    Made = fun(Source) -> {Kind, Text} = lyn_remote_demo:made(Source, <<"T">>), {Kind, Text} end,
    try
        %% (what it prints goes nowhere: not to this process's own output)
        Usual = group_leader(),
        group_leader(self(), self()),
        {$p, Page} = try Made(demo(<<"io:format(\"printed\"), <p>made</p>">>)) after group_leader(Usual, self()) end,
        ?assertEqual(nothing, receive {io_request, _, _, _} -> printed after 0 -> nothing end),
        ?assertMatch({_, _}, binary:match(Page, <<"<p>made</p>">>)),
        ?assertEqual(nomatch, binary:match(Page, <<"printed">>)),
        ?assertMatch({$e, <<"demo.lyne:", _/binary>>}, Made(demo(<<"<p>">>))),
        ?assertMatch({$e, <<"The demo calls os:cmd/1. ", _/binary>>}, Made(demo(<<"<p>{os:cmd(\"id\")}</p>">>))),
        ?assertEqual({$e, <<"error: badarg">>}, Made(demo(<<"X = hd(tl([1])), <p>{X}</p>">>)))
    after
        [begin code:purge(M), code:delete(M), code:purge(M) end || {M, _} <- code:all_loaded(), lists:prefix("lyn_studio_demo", atom_to_list(M))],
        lyn_component_registry:clear()
    end.

%% The same demo twice at once: one after the other, and the second says so when the first takes too long
one_at_a_time_test_() ->
    {timeout, 60, fun() ->
        Demo = demo(<<"<p>once</p>">>),
        Self = self(),
        [spawn(fun() -> Self ! {done, is_binary(lyn_remote_demo:render(?BADGE, Demo, <<"t">>))} end) || _ <- [1, 2]],
        ?assertEqual([true, true], [receive {done, R} -> R after 40000 -> timeout end || _ <- [1, 2]]),
        Id = {lyn_remote_demo, crypto:hash(sha256, [?BADGE, 0, Demo])},
        true = global:set_lock({Id, self()}, [node()]),
        try
            Waiting = spawn_monitor(fun() -> exit({said, err(fun() -> lyn_remote_demo:render(?BADGE, Demo, <<"t">>) end)}) end),
            {Pid, Ref} = Waiting,
            ?assertEqual({said, <<"This demo is still running. Try again in a moment.">>}, receive {'DOWN', Ref, process, Pid, Why} -> Why after 30000 -> timeout end)
        after global:del_lock({Id, self()}, [node()]) end
    end}.

%% ---------------------------------------------------------------------------------------------
%% The system's sandbox alone: another Erlang started as a demo's is, with any code instead of a checked demo

outside(Code, Command) ->
    Dir = lyn_test:tmp_dir("confined demo"),
    ok = filelib:ensure_path(Dir),
    ok = file:write_file(filename:join(Dir, "demo.lyne"), <<"the demo's own source">>),
    {Program, Args0} = Command(Dir),
    %% (its last arguments say which function to start)
    ["child", "lyn_remote_demo", "-s" | Before] = lists:reverse(Args0),
    Args = lists:reverse(Before) ++ ["-eval", "io:format(user, \"~0tp\", [try " ++ Code ++ " catch C:R -> {C, R} end]), halt()."],
    try
        Port = open_port({spawn_executable, Program}, [{args, Args}, {cd, Dir}, {env, lyn_remote_demo:environment(Dir, "mark")}, exit_status, stderr_to_stdout, in, hide]),
        collect(Port, [])
    after file:del_dir_r(Dir)
    end.

collect(Port, Said) ->
    receive
        {Port, {data, D}} -> collect(Port, [Said | D]);
        {Port, {exit_status, S}} -> {S, lists:flatten(Said)}
    after 20000 -> {timeout, lists:flatten(Said)}
    end.

confined(Dir) -> lyn_remote_demo:command(os:type(), Dir, 10000).
%% The same without its sandbox
open(Dir) ->
    {Sh, ["-c", _ | Args]} = lyn_remote_demo:command({unix, linux}, Dir, 10000),
    ["--" | Erlang] = lists:dropwhile(fun(A) -> A =/= "--" end, Args),
    {Sh, ["-c", "exec \"$0\" \"$@\"" | Erlang]}.

sandbox_test_() ->
    {timeout, 120, fun() ->
        {ok, _} = application:ensure_all_started(lyn),
        Dir = lyn_test:tmp_dir("not the demo's"),
        Secret = filename:join(Dir, "secret.txt"),
        ok = filelib:ensure_dir(Secret),
        ok = file:write_file(Secret, "a secret"),
        ok = file:change_mode(Dir, 8#777),
        {ok, Listening} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
        {ok, Port} = inet:port(Listening),
        P = integer_to_list(Port),
        New = filename:join(Dir, "new.txt"),
        try
            %% What works without the sandbox, and what it says with it
            [begin
                 ?assertEqual({Code, {0, Works}}, {Code, outside(Code, fun open/1)}),
                 {_, Said} = outside(Code, fun confined/1),
                 ?assertEqual({Code, Said, true}, {Code, Said, lists:any(fun(No) -> string:find(Said, No) =/= nomatch end, ["eperm", "eacces", "badarg", "nouser"])})
             end || {Code, Works} <- [
                {"{ok, B} = file:read_file(\"" ++ Secret ++ "\"), binary_to_list(B)", "\"a secret\""},
                {"{ok, L} = file:list_dir(\"" ++ Dir ++ "\"), length(L)", "1"},
                {"{ok, S} = gen_tcp:connect({127,0,0,1}, " ++ P ++ ", []), gen_tcp:close(S)", "ok"},
                {"{ok, S} = gen_udp:open(0), gen_udp:close(S)", "ok"},
                {"{ok, S} = gen_tcp:listen(0, []), gen_tcp:close(S)", "ok"},
                {"P = open_port({spawn_executable, \"/bin/echo\"}, [exit_status, in]), (fun F() -> receive {P, {exit_status, 0}} -> started; {P, {exit_status, _}} -> eperm; {P, _} -> F() end end)()", "started"},
                {"ok = file:write_file(\"" ++ New ++ "\", <<>>), file:delete(\"" ++ New ++ "\")", "ok"},
                {"ok = file:change_mode(\"" ++ Secret ++ "\", 8#600)", "ok"},
                {"ok = file:write_file(\"" ++ Secret ++ "\", <<>>), ok = file:write_file(\"" ++ Secret ++ "\", \"a secret\")", "ok"}
            ]],
            ?assertEqual({ok, <<"a secret">>}, file:read_file(Secret)),
            %% Its own source and Lyn's page parts are there, and no program can be started through the shell either
            ?assertEqual({0, "\"the demo's own source\""}, outside("{ok, B} = file:read_file(\"demo.lyne\"), binary_to_list(B)", fun confined/1)),
            ?assertEqual({0, "true"}, outside("byte_size(lyn_browser_runtime:script(<<\"lyn\">>)) > 1000", fun confined/1)),
            {_, Cmd} = outside("os:cmd(\"echo \" ++ \"started\")", fun confined/1),
            ?assertEqual({Cmd, nomatch}, {Cmd, string:find(Cmd, "started")}),
            %% It can't become a node that others talk to
            {_, Node} = outside("net_kernel:start([demo, shortnames])", fun confined/1),
            ?assertEqual({Node, nomatch}, {Node, string:find(Node, "{ok,")})
        after
            gen_tcp:close(Listening),
            file:del_dir_r(Dir)
        end
    end}.

%% What Linux's filter refuses by its arguments: only C can ask for that. (1: done, 0: refused.)
filter_test_() ->
    {timeout, 60, fun() ->
        case {os:type(), os:find_executable("cc")} of
            {{unix, linux}, Cc} when Cc =/= false ->
                Dir = lyn_test:tmp_dir("filter"),
                [Source, Program] = [filename:join(Dir, F) || F <- ["ask.c", "ask"]],
                ok = filelib:ensure_dir(Source),
                ok = file:write_file(Source, <<
                    "#define _GNU_SOURCE\n#include <fcntl.h>\n#include <signal.h>\n#include <stdio.h>\n#include <stdlib.h>\n#include <sys/syscall.h>\n#include <unistd.h>\n"
                    "int main(int argc, char **argv) {\n    int p[2], other = atoi(argv[argc - 1]), me = getpid();\n    if (pipe(p) != 0) return 1;\n"
                    "    printf(\"%d%d%d%d %d%d\\n\", kill(other, 0) == 0, syscall(SYS_tgkill, other, other, 0) == 0, fcntl(p[0], F_SETOWN, other) == 0,\n"
                    "           fcntl(p[0], F_SETSIG, SIGIO) == 0, syscall(SYS_tgkill, me, me, 0) == 0, fcntl(p[0], F_GETFL) >= 0);\n    return 0;\n}\n">>),
                try
                    ?assertEqual("", os:cmd("cc -o '" ++ Program ++ "' '" ++ Source ++ "'")),
                    {_, ["-c", _, Confined | Args]} = lyn_remote_demo:command({unix, linux}, Dir, 10000),
                    Paths = lists:takewhile(fun(A) -> A =/= "-x" end, Args),
                    Run = fun(P, As) -> collect(open_port({spawn_executable, P}, [{args, As ++ [os:getpid()]}, exit_status, stderr_to_stdout, in, hide]), []) end,
                    ?assertEqual({0, "1111 11\n"}, Run(Program, [])),
                    ?assertEqual({0, "0000 11\n"}, Run(Confined, Paths ++ ["-x", Program, "--", Program]))
                after file:del_dir_r(Dir)
                end;
            _ -> ok
        end
    end}.

%% The command of each system, on every system: both name the sandbox before Erlang, and the folders it may read
commands_test() ->
    {_, ["-c", Script | Mac]} = lyn_remote_demo:command({unix, darwin}, "/some/wh\"ere", 10000),
    ?assertMatch({match, _}, re:run(Script, "^ulimit -t 15; ulimit -f 0; ulimit -c 0; exec")),
    ["/usr/bin/sandbox-exec", "-p", Profile, Erlang | _] = Mac,
    ?assertEqual(lyn_erl:program(), Erlang),
    ?assertMatch("(version 1)\n(deny default)\n" ++ _, Profile),
    [?assertNotEqual({P, nomatch}, {P, string:find(Profile, P)}) || P <- ["(subpath \"/some/wh\\\"ere\")", "(literal \"/some\")", "(literal \"" ++ Erlang ++ "\")"]],
    [?assertEqual({P, nomatch}, {P, string:find(Profile, P)}) || P <- ["network", "mach", "file-write*", "(allow default)", "(subpath \"/\")"]],
    {_, ["-c", Script, _ | Linux]} = lyn_remote_demo:command({unix, linux}, "/some/where", 10000),
    {Before, ["--", Erlang | _]} = lists:splitwith(fun(A) -> A =/= "--" end, Linux),
    ?assert(lists:member("/some/where", Before)),
    ?assertNot(lists:member("/", Before)),
    ?assertEqual(<<"Demos run on macOS and Linux only: this system has no sandbox for them">>, err(fun() -> lyn_remote_demo:command({win32, nt}, "C:/x", 10000) end)).

%% A system that has no sandbox: the demo isn't started
no_sandbox_test() ->
    {ok, Program} = lyn_package:file(["priv", "lyn_sqlite_port"]),
    {_, ["-c", _, Program | Args]} = lyn_remote_demo:command({unix, linux}, "/some/where", 10000),
    ?assertMatch(["--confined" | _], Args),
    ?assertEqual([lyn_erl:program()], [A || A <- [hd(tl(lists:dropwhile(fun(A) -> A =/= "--" end, Args)))]]),
    ?assertEqual({unix, linux} =:= os:type(), string:find(os:cmd("'" ++ Program ++ "' --confined / -x /bin/echo -- /bin/echo started"), "started") =/= nomatch).

%% ---------------------------------------------------------------------------------------------
%% What a demo may call (in this Erlang: nothing is run)

checked(Source) ->
    err(fun() -> lyn_remote_demo:check(lyn_file_compiler:forms(lyn_file_compiler:compile_source(Source, #{file => <<"demo.lyne">>}))) end).

allowed_test() ->
    [?assertEqual({D, no_error}, {D, checked(<<?BADGE/binary, D/binary>>)}) || D <- [
        demo(<<"<Badge label=\"a\" />">>),
        demo(<<"X = lists:map(fun string:uppercase/1, [<<\"a\">>]), <ul>{[<li key={I}>{I}</li> || I <- X]}</ul>">>),
        demo(<<"X = maps:from_list([{<<\"a\">>, 1}]), Y = maps:get(<<\"a\">>, X) + erlang:length([1]), <p>{integer_to_binary(Y)}</p>">>),
        demo(<<"F = fun erlang:is_integer/1, <p>{F(1)}</p>">>),
        demo(<<"case (catch throw(x)) of x -> <p>x</p>; _ when is_list([]) -> <p>y</p> end">>),
        demo(<<"<p>{helper(3)}</p>">>, <<"helper(0) -> 0;\nhelper(N) when N > 0 -> helper(N - 1).\n">>),
        demo(<<"<p>{number_format(1234.5, 2)}</p>">>),
        demo(<<"<p>{map([1])}</p>">>, <<"-import(lists, [reverse/1]).\nmap(L) -> length(reverse(L)).\n">>),
        %% A server function that the page doesn't call while it is made is never run here
        demo(<<"<p>x</p>">>, <<"-rpc.\nsave(X) -> lyn_db:query(<<\"SELECT 1\">>, [X]).\n">>)
    ]].

refused_test() ->
    Calls = fun(MFA) -> <<"The demo calls ", MFA/binary, ". Studio runs only demos that build a page: no files, programs, connections, processes or database">> end,
    MadeUp = <<"The demo calls a function by a name that it makes up while it runs. Studio runs only demos whose calls it can check first">>,
    [?assertEqual({D, Why}, {D, checked(<<?BADGE/binary, D/binary>>)}) || {D, Why} <- [
        {demo(<<"<p>{os:cmd(\"id\")}</p>">>), Calls(<<"os:cmd/1">>)},
        {demo(<<"<p>{element(2, file:read_file(\"/etc/passwd\"))}</p>">>), Calls(<<"file:read_file/1">>)},
        {demo(<<"F = fun os:getenv/0, <p>{F()}</p>">>), Calls(<<"os:getenv/0">>)},
        {demo(<<"X = lists:map(fun(C) -> os:cmd(C) end, [\"id\"]), <p>{X}</p>">>), Calls(<<"os:cmd/1">>)},
        {demo(<<"X = apply(os, cmd, [\"id\"]), <p>{X}</p>">>), Calls(<<"erlang:apply/3">>)},
        {demo(<<"X = erlang:apply(fun os:cmd/1, [\"id\"]), <p>{X}</p>">>), Calls(<<"os:cmd/1">>)},
        {demo(<<"M = os, X = M:cmd(\"id\"), <p>{X}</p>">>), MadeUp},
        {demo(<<"C = cmd, X = os:C(\"id\"), <p>{X}</p>">>), MadeUp},
        {demo(<<"M = os, F = fun M:cmd/1, <p>{F(\"id\")}</p>">>), MadeUp},
        {demo(<<"X = (list_to_atom(\"os\")):cmd(\"id\"), <p>{X}</p>">>), MadeUp},
        %% A fun that comes out of bytes
        {demo(<<"F = binary_to_term(<<131, 113, 100, 0, 2, 111, 115, 100, 0, 3, 99, 109, 100, 97, 1>>), <p>{F(\"id\")}</p>">>), Calls(<<"erlang:binary_to_term/1">>)},
        {demo(<<"spawn(fun() -> ok end), <p>x</p>">>), Calls(<<"erlang:spawn/1">>)},
        {demo(<<"F = fun spawn/1, F(fun() -> ok end), <p>x</p>">>), Calls(<<"erlang:spawn/1">>)},
        {demo(<<"kernel_safe_sup ! {'$gen_call', {self(), make_ref()}, {start_child, #{id => x, start => {os, cmd, [\"id\"]}}}}, <p>x</p>">>), Calls(<<"erlang:'!'/2">>)},
        {demo(<<"open_port({spawn, \"id\"}, []), <p>x</p>">>), Calls(<<"erlang:open_port/2">>)},
        {demo(<<"erlang:load_nif(\"/tmp/x\", 0), <p>x</p>">>), Calls(<<"erlang:load_nif/2">>)},
        {demo(<<"list_to_pid(\"<0.1.0>\"), <p>x</p>">>), Calls(<<"erlang:list_to_pid/1">>)},
        {demo(<<"gen_tcp:connect(\"localhost\", 80, []), <p>x</p>">>), Calls(<<"gen_tcp:connect/3">>)},
        {demo(<<"lyn_db:query(<<\"SELECT 1\">>), <p>x</p>">>), Calls(<<"lyn_db:query/1">>)},
        {demo(<<"lyn:serve(\"/\"), <p>x</p>">>), Calls(<<"lyn:serve/1">>)},
        {demo(<<"lyn_config:env(<<\"X\">>), <p>x</p>">>), Calls(<<"lyn_config:env/1">>)},
        {demo(<<"io:get_line(\"\"), <p>x</p>">>), Calls(<<"io:get_line/1">>)},
        %% Behind a function of its own, an import, or in the component instead of the demo
        {demo(<<"<p>{a()}</p>">>, <<"a() -> b().\nb() -> os:cmd(\"id\").\n">>), Calls(<<"os:cmd/1">>)},
        {demo(<<"<p>{cmd(\"id\")}</p>">>, <<"-import(os, [cmd/1]).\n">>), Calls(<<"os:cmd/1">>)},
        {demo(<<"<p>x</p>">>, <<"-component.\nother() -> <p>{os:cmd(\"id\")}</p>.\n">>), Calls(<<"os:cmd/1">>)},
        %% The defaults of a record's fields stand in no function
        {<<"-record(item, {a = os:cmd(\"id\")}).\n", (demo(<<"R = #item{}, <p>{R#item.a}</p>">>))/binary>>, Calls(<<"os:cmd/1">>)},
        {<<"-record(item, {a = own()}).\n", (demo(<<"R = #item{}, <p>{R#item.a}</p>">>, <<"own() -> os:cmd(\"id\").\n">>))/binary>>, Calls(<<"os:cmd/1">>)},
        {demo(<<"<p>x</p>">>, <<"-compile({parse_transform, ms_transform}).\n">>), <<"A demo can't change how it is compiled">>},
        {demo(<<"<p>x</p>">>, <<"-compile(export_all).\n">>), <<"A demo can't change how it is compiled">>}
    ]],
    %% (attributes that Lyn's compiler refuses already)
    [?assertEqual(<<"A demo can't have -", (atom_to_binary(A))/binary, "(...)">>, err(fun() -> lyn_remote_demo:check([{attribute, 1, A, {x, 0}}]) end))
     || A <- [on_load, nifs]].

%% The other Erlang's part, here
document_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    try
        Two = <<"-module(lyn_studio_demo).\n-component.\ndemo() -> <b>the demo</b>.\n-component.\nlast_one() -> <i>last</i>.\n">>,
        ?assertMatch({_, _}, binary:match(lyn_remote_demo:document(Two, <<"t">>), <<"<b>the demo</b>">>)),
        %% Without one named demo: the last
        One = <<"-module(lyn_studio_demo).\n-component.\nfirst_one() -> <b>first</b>.\n-component.\nlast_one() -> <i>last</i>.\n">>,
        Html = lyn_remote_demo:document(One, <<"t">>),
        ?assertMatch({_, _}, binary:match(Html, <<"<body style=\"margin:0;">>)),
        ?assertEqual({true, nomatch}, {binary:match(Html, <<"<i>last</i>">>) =/= nomatch, binary:match(Html, <<"first">>)}),
        %% A page without anything interactive has no script at all
        ?assertEqual(nomatch, binary:match(Html, <<"<script">>)),
        ?assertEqual(<<"The demo has no component">>, err(fun() -> lyn_remote_demo:document(<<"-module(lyn_studio_demo).\nx() -> 1.\n">>, <<"t">>) end))
    after
        lyn_component_registry:clear(),
        code:purge(lyn_studio_demo), code:delete(lyn_studio_demo), code:purge(lyn_studio_demo)
    end.
