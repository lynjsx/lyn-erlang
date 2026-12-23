-module(lyn_temp_tests).
-include_lib("eunit/include/eunit.hrl").

%% The folders of programs that Lyn starts: what a server that was stopped left is removed by the next one, and nothing else

in_folder(Fun) ->
    Base = lyn_test:tmp_dir("temp"),
    ok = filelib:ensure_path(Base),
    Before = os:getenv("TMPDIR"),
    os:putenv("TMPDIR", Base),
    try Fun(Base)
    after
        case Before of false -> os:unsetenv("TMPDIR"); _ -> os:putenv("TMPDIR", Before) end,
        _ = file:change_mode(Base, 8#700),
        file:del_dir_r(Base)
    end.

left_by_a_dead_server_test() ->
    in_folder(fun(Base) ->
        Sleeper = open_port({spawn_executable, "/bin/sleep"}, [{args, ["60"]}, exit_status]),
        {os_pid, Alive} = erlang:port_info(Sleeper, os_pid),
        Dead = string:trim(os:cmd("echo $$")),
        {ok, Mine} = lyn_temp:folder("demo"),
        ["lyn", "demo", Pid, _, _] = string:split(filename:basename(Mine), "-", all),
        ?assertEqual(os:getpid(), Pid),
        Name = fun(Kind, P, M) -> "lyn-" ++ Kind ++ "-" ++ P ++ "-" ++ M ++ "-" ++ lists:duplicate(24, $a) end,
        Go = [Name("demo", Dead, "0a0a0a0a"), Name("demo", Pid, "0b0b0b0b")],
        Stay = [Name("demo", integer_to_list(Alive), "0a0a0a0a"), Name("run-now", Dead, "0a0a0a0a"), Name("demo", Dead, "0a0a0a0a") ++ "b", "lyn-demo-x", "other", filename:basename(Mine)],
        [begin
             ok = filelib:ensure_path(filename:join(Base, N)),
             ok = file:write_file(filename:join([Base, N, "a file"]), <<"x">>)
         end || N <- Go ++ Stay],
        %% (one that is closed, as a demo's is while it runs)
        ok = file:change_mode(filename:join(Base, hd(Go)), 8#500),
        %% A link of that name isn't followed
        Link = filename:join(Base, Name("demo", Dead, "0c0c0c0c")),
        ok = file:make_symlink(filename:join(Base, "other"), Link),
        %% Young ones stay: what was started may still have to read them
        {ok, Next} = lyn_temp:folder("demo"),
        Here = fun() -> {ok, L} = file:list_dir(Base), lists:sort(L) end,
        ?assertEqual(lists:sort(Go ++ Stay ++ [filename:basename(Link), filename:basename(Next)]), Here()),
        ok = lyn_temp:sweep("demo", 0),
        ?assertEqual(lists:sort(Stay ++ [filename:basename(Link), filename:basename(Next)]), Here()),
        ?assertEqual({ok, <<"x">>}, file:read_file(filename:join([Base, "other", "a file"]))),
        port_close(Sleeper),
        os:cmd("kill " ++ integer_to_list(Alive))
    end).

%% A temporary folder that can't be written: Studio says so, without a stack
closed_folder_test() ->
    in_folder(fun(Base) ->
        ok = file:change_mode(Base, 8#500),
        case file:write_file(filename:join(Base, "x"), <<>>) of
            %% (the superuser can)
            ok -> ok;
            _ ->
                Said = <<"The temporary folder can't be written: permission denied">>,
                ?assertEqual({error, Said}, lyn_temp:folder("demo")),
                ?assertError({ui_kit, Said}, lyn_remote_demo:render(<<"a() -> <p />.">>, <<"demo() -> <A />.">>, <<"A">>))
        end
    end).
