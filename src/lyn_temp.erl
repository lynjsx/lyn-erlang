-module(lyn_temp).

%% Folders for programs that Lyn starts (a component's demo, a task of Studio's Run now): in the system's temporary
%% folder, for this user only, and named after the server that made them, so that whoever comes next can remove those of a
%% server that died.

-include_lib("kernel/include/file.hrl").

-export([folder/1, sweep/2]).

%% A program that was just started may still have to read its folder, although its server is gone
-define(YOUNG_SECONDS, 60).

%% A new folder that only this user can read, or why there is none
-spec folder(string()) -> {ok, file:filename()} | {error, binary()}.
folder(Kind) ->
    Base = base(),
    Name = ["lyn-", Kind, "-", os:getpid(), "-", server(), "-", hex(12)],
    Dir = filename:join(Base, lists:flatten(Name)),
    case file:make_dir(Dir) of
        ok ->
            ok = file:change_mode(Dir, 8#700),
            sweep(Kind, ?YOUNG_SECONDS),
            {ok, Dir};
        {error, Why} ->
            {error, unicode:characters_to_binary(["The temporary folder can't be written: ", file:format_error(Why)])}
    end.

base() ->
    filename:absname(case os:getenv("TMPDIR") of T when is_list(T), T =/= "" -> T; _ -> "/tmp" end).

%% Tells this server from an earlier one that had the same process number, as in a container
server() ->
    case persistent_term:get(?MODULE, undefined) of
        undefined -> persistent_term:put(?MODULE, hex(4)), persistent_term:get(?MODULE);
        Mark -> Mark
    end.

hex(Bytes) -> binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(Bytes), lowercase)).

%% Removes the folders of this kind that are older than so many seconds and whose server has ended
-spec sweep(string(), non_neg_integer()) -> ok.
sweep(Kind, Seconds) ->
    Base = base(),
    Names = case file:list_dir(Base) of {ok, L} -> L; _ -> [] end,
    Before = erlang:system_time(second) - Seconds,
    Old = [{filename:join(Base, N), Pid, Mark}
           || N <- Names, {match, [Pid, Mark]} <- [re:run(N, ["^lyn-", Kind, "-([0-9]{1,10})-([0-9a-f]{8})-[0-9a-f]{24}$"], [{capture, all_but_first, list}])],
              {ok, #file_info{type = directory, mtime = At}} <- [file:read_link_info(filename:join(Base, N), [{time, posix}])], At =< Before],
    Running = maps:from_list([{Pid, runs(Pid)} || Pid <- lists:usort([P || {_, P, _} <- Old])]),
    [begin
         %% (a demo's is closed while it runs)
         _ = file:change_mode(Dir, 8#700),
         file:del_dir_r(Dir)
     end || {Dir, Pid, Mark} <- Old, Mark =/= server(), Pid =:= os:getpid() orelse not maps:get(Pid, Running)],
    ok.

runs(Pid) -> string:trim(os:cmd("kill -0 " ++ Pid ++ " 2>/dev/null && echo runs")) =:= "runs".
