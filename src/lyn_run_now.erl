-module(lyn_run_now).

%% Runs one scheduled task for Lyn Studio's Run now, in an Erlang of its own that loads the app as `lyne schedule:run`
%% does. So a task that ends its program (`halt/1`), crashes or takes all memory doesn't take the server along; nobody is
%% signed in there; a transaction it leaves open is rolled back; and it goes on when Studio stops waiting, or the page is
%% closed, or the server is stopped.
%%
%% The process that waits for that program isn't the request's: it lives as long as the task, and gives what the task
%% prints to the server's log.

-include("lyn.hrl").

-export([run/2, run/3]).
%% What the other Erlang does
-export([child/0, outcome/3]).

%% How long Studio waits for the end of a task
-define(WAIT_MS, 30000).
-define(FILE_VAR, "LYN_RUN_NOW").
-define(RUNNING, <<"Not run: it is still running">>).

-type result() :: #{status := ran | failed | skipped | running, ms := number() | null, error := binary() | null}.

-spec run(#lyn_config{}, binary()) -> result().
run(Cfg, Name) -> run(Cfg, Name, ?WAIT_MS).

-spec run(#lyn_config{}, binary(), non_neg_integer()) -> result().
run(Cfg, Name, WaitMs) ->
    Me = self(),
    %% (not linked: the visitor may go away)
    {Runner, Ref} = spawn_monitor(fun() -> runner(Cfg, Name, Me) end),
    receive
        {Runner, Result} -> demonitor(Ref, [flush]), Result;
        {'DOWN', Ref, process, Runner, Why} -> result(failed, null, lyn_mask:reason(exit, Why))
    after WaitMs ->
        demonitor(Ref, [flush]),
        %% (it may have answered just now)
        receive {Runner, Result} -> Result after 0 -> result(running, null, null) end
    end.

result(Status, Ms, Error) -> #{status => Status, ms => Ms, error => Error}.

runner(Cfg, Name, Asker) ->
    %% One at a time of each task in this server, without starting a program to find out. (The program takes a lock for
    %% the other servers of this folder.) The name is free again when this process is gone.
    Answer = case global:register_name({?MODULE, Name}, self()) of
        no -> result(skipped, null, ?RUNNING);
        yes ->
            Dir = own_folder(),
            try start(Cfg, Name, filename:join(Dir, "run.json"))
            after file:del_dir_r(Dir)
            end
    end,
    %% (free before the answer is there: the next one may be asked for right away)
    _ = global:whereis_name({?MODULE, Name}) =:= self() andalso global:unregister_name({?MODULE, Name}),
    Asker ! {self(), Answer}.

%% A new folder that only this user can read
own_folder() ->
    Base = case os:getenv("TMPDIR") of T when is_list(T), T =/= "" -> T; _ -> "/tmp" end,
    Dir = filename:join(filename:absname(Base), "lyn-run-now-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12), lowercase))),
    ok = file:make_dir(Dir),
    ok = file:change_mode(Dir, 8#700),
    Dir.

start(#lyn_config{root = Root}, Name, File) ->
    ok = file:write_file(File, lyn_json:encode(#{<<"root">> => filename:absname(Root), <<"task">> => Name})),
    Otp = filename:absname(code:lib_dir()),
    Paths = [filename:absname(P) || P <- code:get_path(), P =/= ".", string:prefix(filename:absname(P), Otp) =:= nomatch],
    Port = open_port({spawn_executable, lyn_erl:program()}, [
        {args, ["-boot", "no_dot_erlang", "-noshell", "-noinput", "-pa"] ++ Paths ++ ["-s", atom_to_list(?MODULE), "child"]},
        {env, [{?FILE_VAR, File}, {"ERL_CRASH_DUMP_BYTES", "0"} | lyn_erl:environment()]},
        binary, exit_status, stderr_to_stdout, in, use_stdio, hide
    ]),
    Code = follow(Port, <<>>),
    case file:read_file(File) of
        {ok, Json} ->
            case lyn_json:decode_safe(Json) of
                {ok, #{<<"status">> := <<"ran">>, <<"ms">> := Ms}} -> result(ran, Ms, null);
                {ok, #{<<"status">> := <<"failed">>, <<"ms">> := Ms, <<"error">> := Error}} -> result(failed, Ms, Error);
                {ok, #{<<"status">> := <<"skipped">>}} -> result(skipped, null, ?RUNNING);
                {ok, Unfinished} ->
                    %% (it can't give back its lock against overlapping itself: without this the task would be "still
                    %% running" until the lock is void)
                    [lyn_schedule:release_lock(Name, Until) || #{<<"lock">> := Until} <- [Unfinished], is_integer(Until)],
                    result(failed, null, iolist_to_binary(["The task ended its process (exit code ", integer_to_binary(Code), ")"]));
                _ -> result(failed, null, <<"The task failed">>)
            end;
        _ -> result(failed, null, <<"The task failed">>)
    end.

%% What the task prints is for the server's log, in whole lines
follow(Port, Rest) ->
    receive
        {Port, {data, Data}} ->
            Text = <<Rest/binary, Data/binary>>,
            case binary:matches(Text, <<"\n">>) of
                [] when byte_size(Text) < 65536 -> follow(Port, Text);
                [] -> log(Text), follow(Port, <<>>);
                Ends ->
                    {At, 1} = lists:last(Ends),
                    log(binary:part(Text, 0, At)),
                    follow(Port, binary:copy(binary:part(Text, At + 1, byte_size(Text) - At - 1)))
            end;
        {Port, {exit_status, Code}} ->
            Rest =:= <<>> orelse log(Rest),
            Code
    end.

log(Text) ->
    _ = try io:put_chars(user, [lyn_json:sanitize_utf8(Text), $\n]) catch _:_ -> ok end,
    ok.

%% ---------------------------------------------------------------------------------------------
%% In the other Erlang

child() ->
    File = os:getenv(?FILE_VAR),
    os:unsetenv(?FILE_VAR),
    %% What is printed goes to the server, and nowhere once that is gone: the task goes on without it
    [begin
         whereis(Name) =:= undefined orelse unregister(Name),
         register(Name, lyn_erl:printer({fd, Fd, Fd}))
     end || {Name, Fd} <- [{user, 1}, {standard_error, 2}]],
    group_leader(whereis(user), self()),
    {ok, Json} = file:read_file(File),
    #{<<"root">> := Root, <<"task">> := Task} = lyn_json:decode(Json),
    note(File, outcome(Root, Task, File)),
    halt(0).

%% What becomes of the task in the app that is in this folder
-spec outcome(binary(), binary(), file:filename()) -> map().
outcome(Root, Task, File) ->
    try
        {ok, _} = application:ensure_all_started(lyn),
        Cfg = (lyn_config:load_file(unicode:characters_to_list(Root)))#lyn_config{hot_reload = false, studio = false},
        _ = lyn_project:load(Cfg),
        run_task(Cfg, Task, File)
    catch
        throw:{lyn_compile_error, Err} -> failed([<<"The app doesn't compile: ">>, lyn_compile_error:format(Err)]);
        error:{lyn_config_error, Why} -> failed(Why);
        Class:Why -> failed([<<"The app doesn't start: ">>, lyn_mask:reason(Class, Why)])
    end.

%% (written whole before it has its name: a program that is killed leaves the note before it)
note(File, Note) ->
    case file:write_file(File ++ ".new", lyn_json:encode(Note)) of
        ok -> _ = file:rename(File ++ ".new", File), ok;
        %% (the server was stopped, and the folder is gone)
        _ -> ok
    end.

failed(Why) -> #{<<"status">> => <<"failed">>, <<"ms">> => null, <<"error">> => lyn_mask:message(Why)}.

run_task(Cfg, Name, File) ->
    lyn_activity:keep_in(Cfg),
    case lyn_activity:once(lyn_activity:dir(Cfg), lyn_activity:task_key(Name)) of
        busy -> #{<<"status">> => <<"skipped">>};
        {ok, Release} ->
            try lyn_schedule:run_now(Name, fun(Until) -> note(File, #{<<"lock">> => Until}) end) of
                skipped -> #{<<"status">> => <<"skipped">>};
                not_found -> failed(<<"The task isn't there when the app is started for it: register it in the module that lyn.json names as \"bootstrap\"">>);
                {Status, Ms, Error} -> #{<<"status">> => atom_to_binary(Status), <<"ms">> => Ms, <<"error">> => Error}
            after Release()
            end
    end.
