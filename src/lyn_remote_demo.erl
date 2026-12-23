-module(lyn_remote_demo).

%% Compiles and renders a component from a GitHub repository together with its demo, for Studio's Online Explorer.
%%
%% That is somebody else's code, so it never runs in the dev server, which holds the app's secrets, its database and
%% its code. It runs in an Erlang of its own (lyn_erl, started for this one page) that gets:
%%
%%   - no functions but those that compute and those that build a page (`check/1`). What may be called is a list; the rest
%%     is refused before any of it runs: files, programs (os:cmd/1, ports), connections and Erlang's distribution, native
%%     code (erlang:load_nif/2, -on_load), processes, messages, and every call whose module or function is a name that
%%     the code makes up while it runs (apply/3, M:F()). This holds on every system;
%%   - the system's sandbox on top of it: macOS's (profile/3), or on Linux Landlock and a filter of system calls
%%     (c_src/lyn_sqlite_port.c). No network, no program but Erlang itself, no file but Erlang's, Lyn's, the system's
%%     libraries and the demo's own source, and nothing written. On a system without one no demo runs;
%%   - a folder of its own, removed afterwards, as its HOME, TMPDIR and current folder. It can only read there, and a file
%%     it wrote anywhere would have no room for a byte (`ulimit -f 0`): no library to load, nothing left behind. The page
%%     comes back through a pipe, after a mark that only this Erlang and the other one's own code know, never from a file;
%%   - only the environment variables in ?ENVIRONMENT: nothing from .env, no keys, no tokens;
%%   - a limit on its time, output and memory; the whole process group is killed when it goes over;
%%   - one run at a time per demo.
%%
%% This is not a container: the program runs as the same user, on the same system. So Studio asks before it runs code
%% from a repository other than the default one, and the browser gets the page in a sandboxed frame (headers/0, and `<iframe sandbox="allow-scripts">`) with no
%% access to Studio or the app.

-include("lyn.hrl").

-export([render/3, render/4, headers/0]).
%% What the other Erlang does
-export([child/0, made/2, document/2, check/1, environment/2, profile/3, command/3]).

%% Milliseconds, and bytes of output
-define(LIMITS, #{time => 10000, output => 5000000}).
-define(ENVIRONMENT, ["LANG", "LC_ALL", "LC_CTYPE", "TZ", "LD_LIBRARY_PATH", "SYSTEMROOT"]).
-define(MARK, "LYN_DEMO_MARK").
-define(SANDBOX, "/usr/bin/sandbox-exec").
%% What Erlang's own programs read on Linux: libraries (also those of Nix and Guix), the time zone, the processors
-define(LINUX_FILES, ["/lib", "/lib64", "/usr/lib", "/usr/lib64", "/usr/local/lib", "/nix/store", "/gnu/store", "/etc/ld.so.cache", "/etc/ssl/openssl.cnf",
                      "/etc/localtime", "/usr/share/zoneinfo", "/dev/urandom", "/dev/random", "/proc/cpuinfo", "/sys/devices/system/cpu"]).
%% The exit code of `lyn_sqlite_port --confined` when the system has no sandbox
-define(CANT_CONFINE, 77).
-define(MODULE_NAME, <<"lyn_studio_demo">>).

%% For whatever a demo answers: an origin of its own, also when the URL is opened by itself
headers() ->
    #{
        <<"cache-control">> => <<"no-store">>,
        <<"content-security-policy">> => <<"sandbox allow-scripts; frame-ancestors 'self'; form-action 'none'; base-uri 'none'">>,
        <<"referrer-policy">> => <<"no-referrer">>,
        <<"x-content-type-options">> => <<"nosniff">>,
        <<"x-frame-options">> => <<"SAMEORIGIN">>
    }.

%% The HTML page of a demo. Fails with `error({ui_kit, Message})`, a message for Studio, when it can't be compiled or
%% rendered, or goes over a limit.
-spec render(binary(), binary(), binary()) -> binary().
render(Component, Demo, Title) -> render(Component, Demo, Title, #{}).

-spec render(binary(), binary(), binary(), #{time => pos_integer(), output => pos_integer()}) -> binary().
render(Component, Demo, Title, Limits0) ->
    Limits = maps:merge(?LIMITS, Limits0),
    Lock = {{?MODULE, crypto:hash(sha256, [Component, 0, Demo])}, self()},
    %% (tries again after a random time, at most 8 seconds later than the one before)
    global:set_lock(Lock, [node()], 5) orelse fail(<<"This demo is still running. Try again in a moment.">>),
    try
        Dir = own_folder(),
        try
            ok = file:write_file(filename:join(Dir, "demo.lyne"), source(Component, Demo)),
            ok = file:write_file(filename:join(Dir, "title.txt"), Title),
            ok = file:change_mode(Dir, 8#500),
            run(Dir, Limits)
        after
            _ = file:change_mode(Dir, 8#700),
            _ = file:del_dir_r(Dir)
        end
    after
        global:del_lock(Lock, [node()])
    end.

-spec fail(iodata()) -> no_return().
fail(Message) -> error({ui_kit, unicode:characters_to_binary(Message)}).

%% Both files as one: the demo uses the component by its name
source(Component, Demo) ->
    Body = fun(S) -> re:replace(S, <<"^\\s*-module\\([^)]*\\)\\.[ \\t]*\\R?">>, <<>>, [multiline, global, {return, binary}]) end,
    <<"-module(", ?MODULE_NAME/binary, ").\n\n", (Body(Component))/binary, "\n\n", (Body(Demo))/binary, "\n">>.

%% A new folder that only this user can read
own_folder() ->
    Base = case os:getenv("TMPDIR") of T when is_list(T), T =/= "" -> T; _ -> "/tmp" end,
    Dir = filename:join(filename:absname(Base), "lyn-demo-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12), lowercase))),
    ok = file:make_dir(Dir),
    ok = file:change_mode(Dir, 8#700),
    Dir.

run(Dir, #{time := Time} = Limits) ->
    Mark = binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(16), lowercase)),
    {Program, Args} = command(os:type(), Dir, Time),
    Port = open_port({spawn_executable, Program}, [
        {args, Args}, {cd, Dir}, {env, environment(Dir, Mark)},
        binary, exit_status, stderr_to_stdout, in, use_stdio, hide
    ]),
    Pid = case erlang:port_info(Port, os_pid) of {os_pid, P} -> P; undefined -> none end,
    try wait(Port, erlang:monotonic_time(millisecond) + Time, Limits, []) of
        {Status, Said} ->
            case answer(Said, list_to_binary(Mark), maps:get(output, Limits)) of
                {page, Html} -> Html;
                {error, Why} -> fail([<<"The demo doesn't work: ">>, tidy(Why, Dir)]);
                too_long -> fail([<<"The demo was stopped: it ">>, printed(maps:get(output, Limits))]);
                none when Status =:= ?CANT_CONFINE -> fail(tidy(Said, Dir));
                none ->
                    %% (Erlang itself ended: out of memory, killed by a limit)
                    Why = case string:trim(binary:part(Said, 0, min(4000, byte_size(Said)))) of
                        <<>> -> io_lib:format("its program ended with code ~p", [Status]);
                        Text -> Text
                    end,
                    fail([<<"The demo doesn't work: ">>, tidy(iolist_to_binary(Why), Dir)])
            end
    catch
        throw:{over, What} -> fail([<<"The demo was stopped: it ">>, What])
    after
        %% The program is the leader of a process group of its own (Erlang starts it that way). What it left running
        %% goes too.
        Pid =/= none andalso os:cmd("kill -9 -" ++ integer_to_list(Pid) ++ " 2>/dev/null"),
        try port_close(Port) catch error:badarg -> ok end,
        flush(Port)
    end.

%% The program to start and its arguments. (The shell sets what Erlang can't: processor time, no file that has anything
%% in it, no core dump.) Always in a sandbox: there is no way around it for a system without one.
-spec command({atom(), atom()}, file:filename(), pos_integer()) -> {string(), [string()]}.
command({win32, _}, _, _) -> fail(<<"Demos run on macOS and Linux only: this system has no sandbox for them">>);
command(System, Dir, Time) ->
    Script = "ulimit -t " ++ integer_to_list(Time div 1000 + 5) ++ "; ulimit -f 0; ulimit -c 0; exec \"$0\" \"$@\"",
    Erlang = [lyn_erl:program() | arguments()],
    Folders = [Dir, ebin() | [filename:join(package_root(), F) || F <- ["runtime", "priv"]]],
    Command = case System of
        %% (always there on macOS: without it, no demo runs)
        {unix, darwin} -> [?SANDBOX, "-p", profile(lyn_erl:programs(), Folders, lyn_erl:root()) | Erlang];
        _ ->
            {ok, Confined} = lyn_package:file(["priv", "lyn_sqlite_port"]),
            Libraries = [F || F <- string:split(os:getenv("LD_LIBRARY_PATH", ""), ":", all), F =/= ""],
            [filename:absname(Confined), "--confined", lyn_erl:root() | Folders] ++ ?LINUX_FILES ++ Libraries ++ ["-x" | lyn_erl:programs()] ++ ["--" | Erlang]
    end,
    {"/bin/sh", ["-c", Script | Command]}.

%% What macOS lets the other Erlang do: a list, everything else is refused. No network at all, so neither Studio's own
%% API nor another Erlang node; no Mach services; nothing is written.
-spec profile([file:filename()], [file:filename()], file:filename()) -> string().
profile(Programs, Folders0, Root) ->
    %% (Homebrew's, MacPorts' and the system's libraries: the crypto module needs OpenSSL)
    Libraries = ["/opt/homebrew/opt", "/opt/homebrew/lib", "/opt/homebrew/Cellar", "/usr/local/opt", "/usr/local/lib", "/usr/local/Cellar",
                 "/opt/local/lib", "/usr/lib", "/System", "/private/var/db/dyld", "/usr/share/zoneinfo", "/private/var/db/timezone"],
    Folders = lists:usort(lists:append([[F, real(F)] || F <- [Root | Folders0]])),
    Files = ["/", "/dev/null", "/dev/urandom", "/dev/random", "/private/etc/localtime"],
    Above = lists:usort(lists:append([above(F) || F <- Folders ++ Libraries ++ Programs]) ++ ["/etc", "/tmp", "/var"]),
    List = fun(Kind, Paths) -> [[" (", Kind, $\s, quoted(P), $)] || P <- Paths] end,
    unicode:characters_to_list([
        "(version 1)\n(deny default)\n",
        "(allow process-exec*", List("literal", lists:usort(lists:append([[P, real(P)] || P <- Programs]))), ")\n",
        "(allow process-fork)\n(allow signal (target same-sandbox))\n(allow sysctl-read)\n",
        "(allow file-read-metadata", List("literal", Above), ")\n",
        "(allow file-read*", List("literal", Files), List("subpath", Folders ++ Libraries), ")\n",
        "(allow file-write-data (literal \"/dev/null\"))\n"
    ]).

quoted(Path) -> [$", [case C of $" -> "\\\""; $\\ -> "\\\\"; _ -> C end || C <- Path], $"].

above(Path) ->
    case filename:dirname(Path) of
        Path -> [];
        Up -> [Up | above(Up)]
    end.

%% The path without links: the sandbox goes by it
real(Path) -> real(filename:split(filename:absname(Path)), "", 40).

real([], Done, _) -> Done;
real([".." | Rest], Done, Links) -> real(Rest, filename:dirname(Done), Links);
real([Part | Rest], Done, Links) ->
    Here = filename:join(Done, Part),
    case file:read_link_all(Here) of
        {ok, To} when Links > 0 -> real(filename:split(filename:absname(unicode:characters_to_list(To), Done)) ++ Rest, "", Links - 1);
        _ -> real(Rest, Here, Links)
    end.

%% What came out of the pipe, after the mark: is it a page or a message, how long, and the text. What the demo printed
%% before it is left out.
answer(Said, Mark, Max) ->
    case binary:split(Said, Mark) of
        [_, <<Kind, Size:64, _/binary>>] when Size > Max, (Kind =:= $p orelse Kind =:= $e) -> too_long;
        [_, <<$p, Size:64, Html:Size/binary>>] -> {page, Html};
        [_, <<$e, Size:64, Why:Size/binary>>] -> {error, Why};
        _ -> none
    end.

wait(Port, Until, #{time := Time, output := Max} = Limits, Said) ->
    receive
        {Port, {data, Data}} ->
            All = [Said | Data],
            %% (the mark and what is after it aren't the demo's)
            iolist_size(All) > Max + 1000 andalso throw({over, printed(Max)}),
            wait(Port, Until, Limits, All);
        {Port, {exit_status, Status}} -> {Status, iolist_to_binary(Said)}
    after max(0, Until - erlang:monotonic_time(millisecond)) ->
        throw({over, io_lib:format("took longer than ~p seconds", [round(Time / 100) / 10])})
    end.

printed(Max) -> io_lib:format("made more than ~p bytes", [Max]).

flush(Port) ->
    receive {Port, _} -> flush(Port) after 0 -> ok end.

tidy(Text, Dir) -> string:trim(without_folder(lyn_json:sanitize_utf8(Text), Dir)).

%% A message that names the temporary folder says nothing to who reads it
without_folder(Text, Dir) ->
    binary:replace(Text, [unicode:characters_to_binary(Dir ++ "/"), <<"/private">>], <<>>, [global]).

%% No .erlang file, no distribution, one scheduler; at most 512 MB for all its memory and 128 MB for one process.
%% (+JMsingle: on Linux, Erlang's compiler to machine code keeps its code in a file in memory, larger than `ulimit -f`
%% allows; not with this)
arguments() ->
    [F || erlang:system_info(emu_flavor) =:= jit, F <- ["+JMsingle", "true"]] ++
    ["+S", "1:1", "+SDio", "1", "+hmax", "16777216", "+MMscs", "512", "-boot", "no_dot_erlang", "-noshell", "-noinput",
     "-pa", ebin(), "-s", atom_to_list(?MODULE), "child"].

ebin() -> filename:absname(filename:join(code:lib_dir(lyn), "ebin")).

environment(Dir, Mark) ->
    Own = maps:merge(maps:from_list(lyn_erl:environment()),
                     #{"HOME" => Dir, "TMPDIR" => Dir, "PATH" => "/usr/bin:/bin", "ERL_CRASH_DUMP_BYTES" => "0",
                       "LYN_PACKAGE_ROOT" => package_root(), ?MARK => Mark}),
    Given = [Name || {Name, _} <- os:env(), not lists:member(string:uppercase(Name), ?ENVIRONMENT), not is_map_key(Name, Own)],
    [{Name, false} || Name <- Given] ++ maps:to_list(Own).

package_root() ->
    {ok, File} = lyn_package:file(["runtime", "dist", "lyn.js"]),
    lists:foldl(fun(_, F) -> filename:dirname(F) end, filename:absname(File), [file, dist, runtime]).

%% ---------------------------------------------------------------------------------------------
%% In the other Erlang

child() ->
    Mark = os:getenv(?MARK),
    os:unsetenv(?MARK),
    {ok, Source} = file:read_file("demo.lyne"),
    {ok, Title} = file:read_file("title.txt"),
    {Kind, Text} = made(Source, Title),
    Out = open_port({fd, 1, 1}, [out, binary]),
    port_command(Out, [Mark, Kind, <<(byte_size(Text)):64>>, Text]),
    %% (waits until all of it is out)
    halt(0, [{flush, true}]).

%% The page ($p) or why there is none ($e). What the demo prints goes nowhere.
-spec made(binary(), binary()) -> {$p | $e, binary()}.
made(Source, Title) ->
    Nowhere = lyn_erl:printer(none),
    {_, Ref} = spawn_monitor(fun() ->
        group_leader(Nowhere, self()),
        exit({made, try
            {$p, iolist_to_binary(document(Source, Title))}
        catch
            throw:{lyn_compile_error, Err} -> {$e, lyn_compile_error:format(Err)};
            error:{ui_kit, Message} -> {$e, Message};
            Class:Reason -> {$e, unicode:characters_to_binary(io_lib:format("~p: ~0tP", [Class, Reason, 30]))}
        end})
    end),
    receive
        {'DOWN', Ref, process, _, {made, Made}} -> Made;
        {'DOWN', Ref, process, _, killed} -> {$e, <<"it needs too much memory">>};
        {'DOWN', Ref, process, _, Why} -> {$e, unicode:characters_to_binary(io_lib:format("~0tP", [Why, 30]))}
    end.

%% Compiles, checks what it would call, and renders its component `demo` (or its last one)
-spec document(binary(), binary()) -> binary().
document(Source, Title) ->
    Compiled = lyn_file_compiler:compile_source(Source, #{file => <<"demo.lyne">>}),
    check(lyn_file_compiler:forms(Compiled)),
    {ok, Mod} = lyn_file_compiler:load_compiled(Compiled),
    Names = [N || #{name := N} <- maps:get(components, maps:get(meta, Compiled))],
    Names =:= [] andalso fail(<<"The demo has no component">>),
    Name = case lists:member(<<"demo">>, Names) of true -> <<"demo">>; false -> lists:last(Names) end,
    Cfg = #lyn_config{hot_reload = false, navigation = <<"mpa">>, debug = false},
    Html = lyn_page_renderer:render_component_document(Mod, Name, Title, #lyn_req{}, Cfg),
    %% (no padding of the browser's in Studio's frame)
    binary:replace(Html, <<"<body>">>, <<"<body style=\"margin:0;padding:16px;background:#f8fafc;font-family:ui-sans-serif,system-ui,sans-serif\">">>).

%% ---------------------------------------------------------------------------------------------
%% What a demo may call

%% Modules that only compute, or build the page
-define(MODULES, [array, base64, binary, calendar, dict, gb_sets, gb_trees, io_lib, json, lists, maps, math, orddict, ordsets, proplists,
                  queue, rand, re, sets, string, unicode, uri_string,
                  lyn_component_context, lyn_context, lyn_html, lyn_json, lyn_page, lyn_raw_html, lyn_ui]).
%% The functions of other modules
-define(FUNCTIONS, #{
    lyn => [can, classes, context, csrf_token, e_checked, e_key, e_prevent, e_stop, e_value, escape, head, mcall, meta, prop, provide,
            raw, title, to_bin, user, version, z_index, z_index_current, z_index_next, z_index_release],
    lyn_component_registry => [mark_used, next_id, render, to_pascal],
    io => [format, fwrite, put_chars],
    timer => [hms, hours, minutes, seconds, sleep],
    crypto => [hash, strong_rand_bytes]
}).
%% Erlang's own functions, with or without `erlang:` before them (and all that ask or convert: is_..., ..._to_...)
-define(BIFS, [abs, adler32, append, binary_part, bit_size, byte_size, ceil, convert_time_unit, crc32, date, element, error, exit, float, floor,
               get, hd, insert_element, delete_element, iolist_size, length, localtime, make_ref, make_tuple, map_get, map_size, max, md5, min,
               monotonic_time, now, phash2, put, round, self, setelement, size, split_binary, system_time, throw, time, time_offset, tl, trunc,
               tuple_size, unique_integer, universaltime]).

%% Fails for a module (as compiled to Erlang, its abstract code) that would call something else while it renders.
%% Server functions that no component calls are never run here, so they may be anything.
-spec check([erl_parse:abstract_form()]) -> ok.
check(Forms) ->
    [fail([<<"A demo can't have -">>, atom_to_binary(A), <<"(...)">>]) || {attribute, _, A, _} <- Forms, lists:member(A, [on_load, nifs])],
    [fail(<<"A demo can't change how it is compiled">>)
     || {attribute, _, compile, Options} <- Forms, O <- lists:flatten([Options]), not lists:member(O, [nowarn_unused_vars, nowarn_unused_function, nowarn_shadow_vars])],
    Functions = maps:from_list([{{N, A}, Clauses} || {function, _, N, A, Clauses} <- Forms]),
    Imported = maps:from_list([{FA, Mod} || {attribute, _, import, {Mod, List}} <- Forms, FA <- List]),
    Env = {Functions, Imported},
    Roots = [FA || {N, _} = FA <- maps:keys(Functions), string:prefix(atom_to_list(N), "__lyn_") =/= nomatch],
    %% (`#item{}` runs the defaults of the record's fields, which stand in no function)
    Defaults = lists:append([calls(Fields, Env, []) || {attribute, _, record, {_, Fields}} <- Forms]),
    reach(Roots ++ Defaults, #{}, Env).

reach([], _, _) -> ok;
reach([FA | Rest], Seen, Env) when is_map_key(FA, Seen) -> reach(Rest, Seen, Env);
reach([FA | Rest], Seen, {Functions, _} = Env) ->
    reach(calls(maps:get(FA, Functions), Env, []) ++ Rest, Seen#{FA => true}, Env).

%% The module's own functions that a piece of code calls or makes a fun of
calls({call, _, {remote, _, M, F}, Args}, Env, Acc) -> outside(M, F, length(Args), calls(Args, Env, Acc));
calls({call, _, {atom, _, F}, Args}, Env, Acc) -> own(F, length(Args), Env, calls(Args, Env, Acc));
calls({'fun', _, {function, M, F, A}}, _, Acc) -> outside(M, F, A, Acc);
calls({'fun', _, {function, F, A}}, Env, Acc) -> own(F, A, Env, Acc);
calls({remote, _, M, F}, _, Acc) -> outside(M, F, 0, Acc);
%% (a message to one of Erlang's own processes can have it start a program: `kernel_safe_sup ! {'$gen_call', ...}`)
calls({op, _, '!', _, _}, _, _) -> outside({atom, 0, erlang}, {atom, 0, '!'}, 2, []);
calls(Code, Env, Acc) when is_tuple(Code) -> calls(tuple_to_list(Code), Env, Acc);
calls([Code | Rest], Env, Acc) -> calls(Rest, Env, calls(Code, Env, Acc));
calls(_, _, Acc) -> Acc.

own(F, A, {Functions, Imported}, Acc) ->
    case {is_map_key({F, A}, Functions), Imported} of
        {true, _} -> [{F, A} | Acc];
        {_, #{{F, A} := Mod}} -> outside({atom, 0, Mod}, {atom, 0, F}, A, Acc);
        _ -> outside({atom, 0, erlang}, {atom, 0, F}, A, Acc)
    end.

outside({atom, _, M}, {atom, _, F}, A, Acc) ->
    case lists:member(M, ?MODULES) orelse lists:member(F, maps:get(M, ?FUNCTIONS, [])) orelse (M =:= erlang andalso harmless(F)) of
        true -> Acc;
        false -> fail(io_lib:format("The demo calls ~tp:~tp/~p. Studio runs only demos that build a page: no files, programs, "
                                    "connections, processes or database", [M, F, case A of {integer, _, N} -> N; _ -> A end]))
    end;
outside(_, _, _, _) ->
    fail(<<"The demo calls a function by a name that it makes up while it runs. Studio runs only demos whose calls it can check first">>).

harmless(F) ->
    Name = atom_to_binary(F),
    lists:member(F, ?BIFS) orelse string:prefix(Name, <<"is_">>) =/= nomatch
        orelse (binary:match(Name, <<"_to_">>) =/= nomatch andalso not lists:member(F, [binary_to_term, list_to_pid, list_to_port, list_to_ref])).
