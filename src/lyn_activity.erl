-module(lyn_activity).

%% What Lyn Studio keeps itself so that its Activity tab has something to show: the last mails, and the last run of each
%% scheduled task. In files in the cache folder (`.lyn-cache/studio`), because mail is mostly sent by `lyne queue:work`
%% and tasks run in `lyne schedule:work`, which are other processes than the dev server.
%%
%% Mails hold sign-in and reset links and people's addresses, so nothing is kept unless all of this is so:
%%
%%   - it isn't production;
%%   - this program was started by one of Lyn's own commands or serves Studio (keep_in/1), and it isn't a test run;
%%   - `on.json` says so, for this machine and a time that isn't over. The dev server writes it when it starts, and each
%%     request that Studio answers makes it last 24 hours from then. A process without LYN_ENV can't tell where it is,
%%     and a folder copied to a server would go on collecting mail there.
%%
%% Keeping never changes what the app does: every failure here is silent, and no lock is waited for longer than 100 ms.
%% Who holds a lock is known to the system (priv/lyn_sqlite_port --lock), which takes it back when the process is gone.

-include("lyn.hrl").

-export([keep_in/1, start/1, renew/1, keeping/0, dir/1]).
-export([add_mail/1, mails/1, mail/2, clear_mails/1]).
-export([task_key/1, once/2, run_started/1, run_ended/3, runs/1]).
%% For tests: `for_test(true)` makes a test run keep things like the app does
-export([for_test/1]).

-define(KEEP_SECONDS, 86400).
-define(MAX_MAILS, 50).
-define(MAX_MAIL_BYTES, 8 * 1024 * 1024).
-define(MAX_BODY, 256 * 1024).
-define(MAX_TEXT, 1000).
-define(MAX_ITEMS, 100).
-define(LOCK_MS, 500). % enough on a busy computer; the task isn't held up for longer
-define(DIED, <<"The task's process ended before it finished">>).

%% ---------------------------------------------------------------------------------------------
%% Whether to keep anything

%% Studio's folder of this project
-spec dir(#lyn_config{}) -> file:filename().
dir(Cfg) -> filename:join(unicode:characters_to_list(lyn_config:resolve_path(Cfg, Cfg#lyn_config.cache_dir)), "studio").

%% This program keeps mails and runs in the project's cache folder, as long as keeping/0 finds that it may
-spec keep_in(#lyn_config{}) -> ok.
keep_in(Cfg) ->
    Dir = case lyn_config:is_prod(Cfg) of true -> undefined; false -> dir(Cfg) end,
    %% (a new value for a persistent_term makes every process look through its memory: not for nothing)
    persistent_term:get({?MODULE, dir}, undefined) =:= Dir orelse persistent_term:put({?MODULE, dir}, Dir),
    ok.

%% The dev server starts with Studio
-spec start(#lyn_config{}) -> ok.
start(Cfg) ->
    keep_in(Cfg),
    renew(Cfg),
    _ = prune(dir(Cfg)),
    ok.

%% Studio is in use here, for the next 24 hours. (Not where only a test, or something else than a server, asks it.)
-spec renew(#lyn_config{}) -> ok.
renew(Cfg) ->
    Dir = dir(Cfg),
    case persistent_term:get({?MODULE, dir}, undefined) =:= Dir andalso not test_run() andalso not lyn_config:is_prod(Cfg) of
        false -> ok;
        true ->
            Until = erlang:system_time(second) + ?KEEP_SECONDS,
            Machine = machine(),
            case on(Dir) of
                %% (a page of Studio makes several requests)
                {Machine, Known} when abs(Known - Until) < 60 -> ok;
                _ ->
                    _ = case folder(Dir) of
                        ok -> write(filename:join(Dir, "on.json"), #{<<"machine">> => Machine, <<"until">> => Until});
                        error -> error
                    end,
                    ok
            end
    end.

%% The folder to keep things in, or `undefined` when nothing is kept (which includes: any more)
-spec keeping() -> file:filename() | undefined.
keeping() ->
    Dir = persistent_term:get({?MODULE, dir}, undefined),
    case Dir =:= undefined orelse test_run() orelse in_production() of
        true -> undefined;
        false ->
            Now = erlang:system_time(second),
            Machine = machine(),
            case on(Dir) of
                %% Nobody looks at them any more
                {_, Until} when Until =< Now -> clear_mails(Dir), undefined;
                {Machine, _} -> case folder(Dir) of ok -> Dir; error -> undefined end;
                _ -> undefined
            end
    end.

in_production() ->
    case lyn_project:current() of
        #{config := Cfg} -> lyn_config:is_prod(Cfg);
        _ -> false
    end.

for_test(Keep) -> persistent_term:put({?MODULE, for_test}, Keep).

test_run() ->
    persistent_term:get({?MODULE, for_test}, false) =/= true
        andalso lists:any(fun(Name) -> whereis(Name) =/= undefined end, [eunit_server, ct_util_server, test_server]).

machine() ->
    {ok, Name} = inet:gethostname(),
    unicode:characters_to_binary(Name).

on(Dir) ->
    case read(filename:join(Dir, "on.json")) of
        #{<<"machine">> := Machine, <<"until">> := Until} when is_binary(Machine), is_integer(Until) -> {Machine, Until};
        _ -> none
    end.

%% ---------------------------------------------------------------------------------------------
%% Mails

%% Keeps a mail that was handed to a transport: #{from, to, subject, text, html, headers, transport, status, error}.
%% It cuts and masks what it is given, and does nothing when this program keeps none.
-spec add_mail(map()) -> ok.
add_mail(Mail) ->
    try
        case keeping() of
            undefined -> ok;
            Dir -> add_mail(Dir, Mail)
        end
    catch _:_ -> ok
    end.

add_mail(Dir, #{to := To, transport := Transport, status := Status} = M) ->
    Folder = filename:join(Dir, "mail"),
    ok = folder(Folder),
    Now = erlang:system_time(microsecond),
    {Text, CutText} = body(maps:get(text, M, <<>>)),
    {Html, CutHtml} = body(maps:get(html, M, <<>>)),
    ok = write(filename:join(Folder, stamp(Now) ++ ".json"), #{
        <<"sentAt">> => Now div 1000000,
        <<"from">> => or_null(short(maps:get(from, M, <<>>))),
        <<"replyTo">> => case maps:get(reply_to, M, []) of [] -> null; Rs -> short(iolist_to_binary(lists:join(<<", ">>, lists:sublist(Rs, ?MAX_ITEMS)))) end,
        <<"to">> => [short(A) || A <- lists:sublist(To, ?MAX_ITEMS)],
        <<"cc">> => [short(A) || A <- lists:sublist(maps:get(cc, M, []), ?MAX_ITEMS)],
        <<"bcc">> => [short(A) || A <- lists:sublist(maps:get(bcc, M, []), ?MAX_ITEMS)],
        <<"attachments">> => [],
        <<"recipients">> => length(To) + length(maps:get(cc, M, [])) + length(maps:get(bcc, M, [])),
        <<"subject">> => short(maps:get(subject, M, <<>>)),
        <<"transport">> => short(Transport),
        <<"status">> => atom_to_binary(Status),
        <<"error">> => case Status of
            failed -> case lyn_mask:reason(maps:get(error, M, <<>>)) of <<>> -> <<"The mail wasn't sent">>; Why -> Why end;
            _ -> null
        end,
        <<"text">> => Text, <<"html">> => Html, <<"cut">> => CutText orelse CutHtml,
        <<"headers">> => [#{<<"name">> => short(N), <<"value">> => short(V)} || {N, V} <- lists:sublist(maps:get(headers, M, []), ?MAX_ITEMS)]
    }),
    _ = prune(Dir),
    ok.

body(Text) ->
    {Start, Cut} = lyn_mask:start(Text, ?MAX_BODY),
    {or_null(Start), Cut}.

%% At most 1,000 characters of a text of any size
short(Text) ->
    {Start, _} = lyn_mask:start(Text, 4 * ?MAX_TEXT),
    lyn_mask:cut(Start, ?MAX_TEXT).

or_null(<<>>) -> null;
or_null(Text) -> Text.

%% The kept mails, newest first, after those that are too old are gone
-spec mails(file:filename()) -> [map()].
mails(Dir) ->
    [M#{<<"id">> => list_to_binary(filename:basename(F, ".json"))}
     || F <- prune(Dir), M <- [read(F)], whole(M)].

%% One that this version wrote
whole(#{<<"sentAt">> := At, <<"to">> := To, <<"cc">> := Cc, <<"bcc">> := Bcc, <<"recipients">> := N, <<"subject">> := S,
        <<"transport">> := T, <<"status">> := Status, <<"headers">> := H, <<"attachments">> := A, <<"cut">> := Cut, <<"error">> := E} = M) ->
    is_integer(At) andalso is_list(To) andalso is_list(Cc) andalso is_list(Bcc) andalso is_integer(N) andalso is_binary(S)
        andalso is_binary(T) andalso lists:member(Status, [<<"sent">>, <<"logged">>, <<"failed">>]) andalso is_list(H) andalso is_list(A)
        andalso is_boolean(Cut) andalso (is_binary(E) orelse E =:= null)
        andalso lists:all(fun(K) -> V = maps:get(K, M, missing), is_binary(V) orelse V =:= null end, [<<"from">>, <<"replyTo">>, <<"text">>, <<"html">>]);
whole(_) -> false.

%% (the id is compared with those there are: it is never a file's name)
-spec mail(file:filename(), binary()) -> map() | undefined.
mail(Dir, Id) ->
    case [M || #{<<"id">> := I} = M <- mails(Dir), I =:= Id] of
        [M] -> M;
        [] -> undefined
    end.

-spec clear_mails(file:filename()) -> ok.
clear_mails(Dir) ->
    [file:delete(F) || F <- ours(filename:join(Dir, "mail"), ".json") ++ ours(filename:join(Dir, "mail"), ".tmp")],
    ok.

%% Deletes the mails that are too old or too many; the files that stay, newest first
prune(Dir) ->
    Folder = filename:join(Dir, "mail"),
    Now = erlang:system_time(second),
    %% (of a process that died while it wrote)
    [file:delete(F) || F <- ours(Folder, ".tmp"), filelib:last_modified(F) =/= 0, age(F, Now) > 60],
    Oldest = digits((Now - ?KEEP_SECONDS) * 1000000),
    prune(lists:reverse(ours(Folder, ".json")), Oldest, 0, 0).

%% The files that write/2 and stamp/1 name: lyn.json's "cache" can be a folder with a studio/mail/ of the app's own
ours(Folder, Ext) ->
    Name = case Ext of ".json" -> "^\\d{16}-[0-9a-f]{8}\\.json\\z"; ".tmp" -> "^[0-9a-f]{12}\\.tmp\\z" end,
    [F || F <- files(Folder, Ext), re:run(filename:basename(F), Name, [{capture, none}]) =:= match].

prune([], _, _, _) -> [];
prune([F | Rest], Oldest, Count, Bytes0) ->
    Bytes = Bytes0 + filelib:file_size(F),
    case Count < ?MAX_MAILS andalso Bytes =< ?MAX_MAIL_BYTES andalso filename:basename(F) >= Oldest of
        true -> [F | prune(Rest, Oldest, Count + 1, Bytes)];
        false -> _ = file:delete(F), prune(Rest, Oldest, Count, Bytes)
    end.

age(File, Now) ->
    case file:read_file_info(File, [{time, posix}]) of
        {ok, Info} -> Now - element(6, Info);
        _ -> 0
    end.

%% ---------------------------------------------------------------------------------------------
%% Runs of scheduled tasks

%% A task's name as a file's
-spec task_key(binary()) -> binary().
task_key(Name) -> binary:encode_hex(crypto:hash(sha, Name), lowercase).

%% The lock of Run now for this task, so that a second one of the same task finds it `busy`. Without a folder for locks
%% there is none to wait for.
-spec once(file:filename(), binary()) -> {ok, fun(() -> ok)} | busy.
once(Dir, Key) ->
    Runs = filename:join(Dir, "runs"),
    case folder(Dir) =:= ok andalso folder(Runs) of
        ok ->
            case lock(["--lock", filename:join(Runs, binary_to_list(Key) ++ ".lock"), "0"]) of
                {ok, Port} -> {ok, fun() -> unlock(Port) end};
                error -> busy
            end;
        _ -> {ok, fun() -> ok end}
    end.

%% Notes that a task starts. Its file is locked until run_ended/3, or until this process is gone.
-spec run_started(binary()) -> term().
run_started(Key) ->
    try
        case keeping() of
            undefined -> none;
            Dir ->
                Runs = filename:join(Dir, "runs"),
                ok = folder(Runs),
                At = stamp(erlang:system_time(microsecond)),
                File = filename:join(Runs, At ++ "-" ++ binary_to_list(Key) ++ ".run"),
                {ok, Port} = lock(["--mark", File]),
                #{dir => Dir, key => Key, at => list_to_binary(At), file => File, lock => Port}
        end
    catch _:_ -> none
    end.

%% ...and how it ended. `Keys` are those of all tasks there are: others are forgotten.
-spec run_ended(term(), {ran | failed, number(), binary() | null}, [binary()]) -> ok.
run_ended(none, _, _) -> ok;
run_ended(#{dir := Dir, key := Key, at := At, file := File, lock := Port}, {Status, Ms, Error}, Keys) ->
    try
        remember(Dir, #{Key => #{<<"at">> => At, <<"status">> => atom_to_binary(Status), <<"durationMs">> => Ms, <<"error">> => Error}}, Keys)
    catch _:_ -> ok
    end,
    unlock(Port),
    _ = file:delete(File),
    ok.

%% What is known of each task: #{Key => #{running, last}}
-spec runs(file:filename()) -> #{binary() => #{running := boolean(), last := map() | null}}.
runs(Dir) ->
    {Going, Dead, _} = marks(Dir),
    Known = maps:map(fun(_, #{<<"at">> := At, <<"status">> := Status, <<"durationMs">> := Ms, <<"error">> := Error}) ->
        #{running => false, last => #{<<"startedAt">> => binary_to_integer(binary:part(At, 0, 16)) div 1000000,
                                      <<"status">> => Status, <<"durationMs">> => Ms, <<"error">> => Error}}
    end, newest(last_runs(Dir), Dead)),
    lists:foldl(fun(Key, Acc) -> Acc#{Key => (maps:get(Key, Acc, #{last => null}))#{running => true}} end, Known, Going).

remember(Dir, Runs, Keys) ->
    case lock(["--lock", filename:join(Dir, "schedule.lock"), integer_to_list(?LOCK_MS)]) of
        error -> ok;
        {ok, Port} ->
            try
                {_, Dead, Gone} = marks(Dir),
                All = newest(newest(last_runs(Dir), Dead), Runs),
                ok = write(filename:join(Dir, "schedule.json"), maps:with(Keys, All)),
                [file:delete(F) || F <- Gone],
                ok
            after unlock(Port)
            end
    end.

%% schedule.json; what can't be read isn't there
last_runs(Dir) ->
    case read(filename:join(Dir, "schedule.json")) of
        All when is_map(All) ->
            maps:filter(fun(_, #{<<"at">> := At, <<"status">> := Status, <<"durationMs">> := Ms, <<"error">> := Error}) ->
                                is_binary(At) andalso re:run(At, "^\\d{16}-", [{capture, none}]) =:= match
                                    andalso (is_number(Ms) orelse Ms =:= null)
                                    andalso ((Status =:= <<"ran">> andalso Error =:= null) orelse (Status =:= <<"failed">> andalso is_binary(Error)));
                           (_, _) -> false
                        end, All);
        _ -> #{}
    end.

%% The files of runs that have no end yet: the tasks whose process still holds one, the last run of tasks whose process
%% is gone, and the files of those
marks(Dir) ->
    Files = [{F, At, Key} || F <- files(filename:join(Dir, "runs"), ".run"),
                             {match, [At, Key]} <- [re:run(filename:basename(F), "^(\\d{16}-[0-9a-f]{8})-([0-9a-f]{40})\\.run$", [{capture, all_but_first, binary}])]],
    States = case Files of [] -> []; _ -> held([F || {F, _, _} <- Files]) end,
    lists:foldl(fun({{_, _, Key}, $h}, {Going, Dead, Gone}) -> {[Key | Going], Dead, Gone};
                   ({{F, At, Key}, $d}, {Going, Dead, Gone}) ->
                        Run = #{<<"at">> => At, <<"status">> => <<"failed">>, <<"durationMs">> => null, <<"error">> => ?DIED},
                        {Going, newest(Dead, #{Key => Run}), [F | Gone]};
                   (_, Acc) -> Acc
                end, {[], #{}, []}, lists:zip(Files, States, trim)).

%% Of each task the run that started last
newest(Runs, Others) ->
    maps:merge_with(fun(_, #{<<"at">> := A} = R1, #{<<"at">> := B} = R2) -> case A >= B of true -> R1; false -> R2 end end, Runs, Others).

%% ---------------------------------------------------------------------------------------------
%% Locks, with priv/lyn_sqlite_port

program() ->
    {ok, Program} = lyn_package:file(["priv", "lyn_sqlite_port"]),
    Program.

lock(Args) ->
    Port = open_port({spawn_executable, program()}, [{args, Args}, binary, use_stdio, exit_status, hide]),
    receive
        {Port, {data, <<"1">>}} -> {ok, Port};
        {Port, {data, _}} -> close(Port), error;
        {Port, {exit_status, _}} -> close(Port), error
    after 5000 -> close(Port), error
    end.

%% (waits until it is free again: the next one may ask right away)
unlock(Port) ->
    try port_command(Port, <<"x">>) of
        true -> receive {Port, {data, _}} -> ok; {Port, {exit_status, _}} -> ok after 1000 -> ok end
    catch error:badarg -> ok
    end,
    close(Port),
    ok.

close(Port) ->
    try port_close(Port) catch error:badarg -> true end,
    forget(Port).

forget(Port) ->
    receive {Port, _} -> forget(Port); {'EXIT', Port, _} -> forget(Port) after 0 -> ok end.

held(Files) ->
    Port = open_port({spawn_executable, program()}, [{args, ["--held" | Files]}, binary, use_stdio, exit_status, hide]),
    held(Port, []).

held(Port, Said) ->
    receive
        {Port, {data, Data}} -> held(Port, [Said, Data]);
        {Port, {exit_status, _}} -> close(Port), binary_to_list(iolist_to_binary(Said))
    after 5000 -> close(Port), []
    end.

%% ---------------------------------------------------------------------------------------------
%% Files

%% A folder that only this user can open, made when it isn't there. (Setting its mode fails for somebody else's.)
folder(Dir) ->
    _ = filelib:ensure_dir(Dir),
    _ = file:make_dir(Dir),
    case file:read_link_info(Dir) of
        {ok, Info} when element(3, Info) =:= directory -> case file:change_mode(Dir, 8#700) of ok -> ok; _ -> error end;
        _ -> error
    end.

%% A name that sorts by time: 16 digits of microseconds, and something that no other has
stamp(Us) -> digits(Us) ++ "-" ++ random(4).

digits(Us) -> lists:flatten(io_lib:format("~16..0b", [Us])).

random(Bytes) -> binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(Bytes), lowercase)).

%% The files of a folder with this ending, oldest first
files(Dir, End) ->
    case file:list_dir(Dir) of
        {ok, Names} -> [filename:join(Dir, N) || N <- lists:sort(Names), lists:suffix(End, N)];
        _ -> []
    end.

%% (a pipe or a link that somebody put there isn't read)
read(File) ->
    case file:read_link_info(File) of
        {ok, Info} when element(3, Info) =:= regular ->
            case file:read_file(File) of
                {ok, Bin} -> case lyn_json:decode_safe(Bin) of {ok, V} -> V; _ -> none end;
                _ -> none
            end;
        _ -> none
    end.

%% Written under another name first, so that nobody reads half of it. Only this user can read it from its first byte.
write(File, Value) ->
    Next = filename:join(filename:dirname(File), random(6) ++ ".tmp"),
    Written = case file:open(Next, [write, exclusive, raw, binary]) of
        {ok, F} ->
            try
                ok = file:change_mode(Next, 8#600),
                ok = file:write(F, lyn_json:encode(Value))
            catch error:_ -> error
            after file:close(F)
            end;
        _ -> error
    end,
    case Written =:= ok andalso file:rename(Next, File) of
        ok -> ok;
        _ -> _ = file:delete(Next), error
    end.
