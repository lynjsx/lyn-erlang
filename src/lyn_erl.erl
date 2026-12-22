-module(lyn_erl).

%% Starts another Erlang than this one, for what mustn't run here: the demo of a component from GitHub
%% (lyn_remote_demo), and a task that Studio's Run now starts (lyn_run_now). Without the `erl` script, which needs a shell
%% and its tools: erlexec gets from its environment what that script would work out.

-export([program/0, programs/0, environment/0, root/0, printer/1]).

root() -> filename:absname(code:root_dir()).

bin() -> filename:join([root(), "erts-" ++ erlang:system_info(version), "bin"]).

-spec program() -> file:filename().
program() -> filename:join(bin(), "erlexec").

%% All programs that an Erlang which starts no others is made of
-spec programs() -> [file:filename()].
programs() -> [filename:join(bin(), F) || F <- ["erlexec", "beam.smp", "erl_child_setup"]].

%% What erlexec needs to know, and without what was meant for this Erlang: a second one with its node name can't start
-spec environment() -> [{string(), string() | false}].
environment() ->
    [{"ROOTDIR", root()}, {"BINDIR", bin()}, {"EMU", "beam"}, {"PROGNAME", "erl"}]
        ++ [{Name, false} || Name <- ["ERL_FLAGS", "ERL_AFLAGS", "ERL_ZFLAGS", "ERL_ROOTDIR", "ERL_LIBS"], os:getenv(Name) =/= false].

%% In the other Erlang: a process that takes what is printed (a group leader, or `user`), and gives it to a port or drops
%% it. Unlike Erlang's own, it doesn't end the program when nobody reads the other end of the pipe any more.
-spec printer(none | {fd, 1 | 2, 1 | 2}) -> pid().
printer(To) ->
    spawn(fun() ->
        process_flag(trap_exit, true),
        printer_loop(case To of none -> none; _ -> open_port(To, [out, binary]) end)
    end).

printer_loop(Port) ->
    receive
        {io_request, From, As, Request} ->
            Reply = printed(Request, Port),
            From ! {io_reply, As, Reply},
            printer_loop(Port);
        {'EXIT', Port, _} -> printer_loop(none);
        _ -> printer_loop(Port)
    end.

printed({put_chars, _, Chars}, Port) -> out(Chars, Port);
printed({put_chars, _, M, F, A}, Port) ->
    try apply(M, F, A) of Chars -> out(Chars, Port) catch _:_ -> {error, F} end;
printed({requests, Requests}, Port) -> lists:foldl(fun(R, ok) -> printed(R, Port); (_, Error) -> Error end, ok, Requests);
printed({setopts, _}, _) -> ok;
printed(getopts, _) -> [{binary, true}, {encoding, unicode}];
printed(_, _) -> {error, enotsup}.

out(Chars, Port) ->
    case unicode:characters_to_binary(Chars) of
        Text when is_binary(Text) ->
            _ = Port =/= none andalso (try port_command(Port, Text) catch error:badarg -> false end),
            ok;
        _ -> {error, put_chars}
    end.
