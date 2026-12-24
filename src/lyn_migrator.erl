-module(lyn_migrator).

%% Migration runner supporting both module/map migrations and SQL/Erlang migration files:
%%   migrate/1, rollback/1, rollback/2, status/1, fresh/1.
%% On another connection than the default one: migrate/2, rollback/3.

-export([
    ensure_table/0,
    migrate/1, migrate/2,
    rollback/1, rollback/2, rollback/3,
    status/1, ran/1, names/1, portable/1, file_name/2,
    fresh/1
]).

ensure_table() -> ensure_table(default).
ensure_table(Conn) ->
    lyn_db:exec_raw(Conn,
        <<"CREATE TABLE IF NOT EXISTS lyn_migrations ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "name TEXT NOT NULL UNIQUE, "
          "batch INTEGER NOT NULL, "
          "ran_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);">>
    ).

%% Migrations can be a directory path (binary/string) or a list of #{name, up, down} maps
%% One run at a time in this app: two at once (two Studio tabs) would both apply the same file. For a run in another
%% process (`lyne db:migrate`), each migration is looked up again once its transaction has the database.
migrate(DirOrList) -> migrate(default, DirOrList).

%% ...on another connection: a folder of `.sql` files only (portable/1). One written in Erlang calls lyn_db itself, which
%% is the default connection; making another one stand in for it would send other requests there too.
migrate(Conn, DirOrList) ->
    locked(fun() -> do_migrate(Conn, loadable(Conn, DirOrList)) end).

locked(Fun) ->
    global:trans({?MODULE, self()}, Fun, [node()]).

loadable(default, DirOrList) -> DirOrList;
loadable(_, Dir) ->
    portable(Dir) orelse error(default_connection_only),
    Dir.

%% Can these migrations run on another connection than the default one?
-spec portable(term()) -> boolean().
portable([M | _]) when is_map(M) -> false;
portable(Dir) -> filelib:wildcard(filename:join(unicode:characters_to_list(Dir), "*.erl")) =:= [].

do_migrate(Conn, DirOrList) ->
    ensure_table(Conn),
    Migs = load_migrations(DirOrList),
    Ran = [maps:get(<<"name">>, R) || R <- ran(Conn)],
    Pending = [M || #{name := N} = M <- Migs, not lists:member(N, Ran)],
    Batch = next_batch(Conn),
    Applied = lists:filter(
        fun(#{name := Name} = M) ->
            named(Name, fun() -> lyn_db:transaction(Conn, fun() ->
                case lyn_db:query(Conn, <<"SELECT id FROM lyn_migrations WHERE name = ?">>, [Name]) of
                    [] ->
                        run(Conn, up, M),
                        lyn_db:execute(Conn, <<"INSERT INTO lyn_migrations (name, batch) VALUES (?, ?)">>, [Name, Batch]),
                        true;
                    _ -> false
                end
            end) end)
        end,
        Pending
    ),
    #{batch => Batch, applied => [N || #{name := N} <- Applied]}.

%% An error of a migration says which one it was
named(Name, Fun) ->
    try Fun()
    catch Class:Reason:Stack -> erlang:raise(error, {migration_failed, Name, Class, Reason}, Stack)
    end.

%% (a `.sql` file's statements name the connection; an Erlang function is only ever run for the default one)
run(Conn, up, #{up_sql := Sql}) -> lyn_db:exec_raw(Conn, Sql);
run(Conn, down, #{down_sql := Sql}) -> string:trim(Sql) =:= <<>> orelse lyn_db:exec_raw(Conn, Sql);
run(default, up, #{up := Up}) -> Up();
run(default, down, #{down := Down}) when is_function(Down, 0) -> Down();
run(default, down, _) -> ok.

rollback(DirOrList) ->
    rollback(DirOrList, 1).

rollback(DirOrList, Steps) -> rollback(default, DirOrList, Steps).

rollback(Conn, DirOrList, Steps) ->
    locked(fun() -> do_rollback(Conn, loadable(Conn, DirOrList), Steps) end).

do_rollback(Conn, DirOrList, Steps) ->
    Migs = load_migrations(DirOrList),
    ByName = maps:from_list([{maps:get(name, M), M} || M <- Migs]),
    Batches = lists:sublist(lists:reverse(lists:usort([maps:get(<<"batch">>, R) || R <- ran(Conn)])), Steps),
    Rolled = lists:flatmap(
        fun(B) ->
            Rows = lyn_db:query(Conn, <<"SELECT name FROM lyn_migrations WHERE batch = ? ORDER BY id DESC">>, [B]),
            lists:map(
                fun(#{<<"name">> := Name}) ->
                    named(Name, fun() -> lyn_db:transaction(Conn, fun() ->
                        run(Conn, down, maps:get(Name, ByName, #{down_sql => <<>>})),
                        lyn_db:execute(Conn, <<"DELETE FROM lyn_migrations WHERE name = ?">>, [Name])
                    end) end),
                    Name
                end,
                Rows
            )
        end,
        Batches
    ),
    #{rolled_back => Rolled}.

%% Looks only: without a table of migrations, none has run
status(DirOrList) ->
    Migs = load_migrations(DirOrList),
    RanMap = maps:from_list([{maps:get(<<"name">>, R), maps:get(<<"batch">>, R)} || R <- ran(default)]),
    [
        #{
            name => Name,
            ran => maps:is_key(Name, RanMap),
            batch => maps:get(Name, RanMap, undefined)
        }
        || #{name := Name} <- Migs
    ].

%% The migrations that have run on a connection, in order: #{name, batch, ran_at}. Makes no table.
-spec ran(term()) -> [map()].
ran(Conn) ->
    case lyn_db:query(Conn, <<"SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'lyn_migrations'">>, []) of
        [] -> [];
        _ -> lyn_db:query(Conn, <<"SELECT name, batch, ran_at FROM lyn_migrations ORDER BY id">>, [])
    end.

%% The file of a new migration in this folder, called after the time (UTC). They run in the order of their names, so when
%% the newest one there isn't older, this one is called a second after it: they run in the order in which they were made.
-spec file_name(file:filename_all(), iodata()) -> string().
file_name(Dir, Name) ->
    Now = stamp(calendar:universal_time()),
    Stamps = [S || F <- names(Dir), {match, [S]} <- [re:run(F, <<"^\\d{4}_\\d\\d_\\d\\d_\\d{6}(?=_)">>, [{capture, first, binary}])]],
    Next = case lists:max([<<>> | Stamps]) of
        Newest when Newest >= Now -> second_after(Newest);
        _ -> Now
    end,
    unicode:characters_to_list([Next, $_, Name, ".sql"]).

second_after(<<Y:4/binary, $_, Mo:2/binary, $_, D:2/binary, $_, H:2/binary, Mi:2/binary, S:2/binary>>) ->
    [Year, Month, Day, Hour, Minute, Second] = [binary_to_integer(N) || N <- [Y, Mo, D, H, Mi, S]],
    %% (a name made by hand may say a day or an hour that there isn't)
    Date = case calendar:valid_date(Year, Month, Day) of true -> {Year, Month, Day}; false -> {Year, max(1, min(12, Month)), 28} end,
    Seconds = calendar:datetime_to_gregorian_seconds({Date, {0, 0, 0}}) + Hour * 3600 + Minute * 60 + Second + 1,
    stamp(calendar:gregorian_seconds_to_datetime(Seconds)).

stamp({{Y, Mo, D}, {H, Mi, S}}) ->
    iolist_to_binary(io_lib:format("~4..0B_~2..0B_~2..0B_~2..0B~2..0B~2..0B", [Y, Mo, D, H, Mi, S])).

%% The names of a folder's migrations, in order, without compiling or reading them
-spec names(binary() | string()) -> [binary()].
names(Dir) ->
    lists:sort([unicode:characters_to_binary(filename:basename(F)) || E <- ["*.sql", "*.erl"],
                                                                      F <- filelib:wildcard(filename:join(unicode:characters_to_list(Dir), E))]).

fresh(DirOrList) ->
    %% (in whatever order they point at each other)
    lyn_db:exec_raw(<<"PRAGMA foreign_keys = OFF">>),
    try lists:foreach(fun(T) -> lyn_schema:drop_table_if_exists(T) end, lyn_db:tables())
    after lyn_db:exec_raw(<<"PRAGMA foreign_keys = ON">>) end,
    migrate(DirOrList).

next_batch(Conn) ->
    case lyn_db:query(Conn, <<"SELECT COALESCE(MAX(batch), 0) AS b FROM lyn_migrations">>, []) of
        [#{<<"b">> := B}] when is_integer(B) -> B + 1;
        _ -> 1
    end.

load_migrations(List) when is_list(List) ->
    case List of
        [] -> [];
        [M | _] when is_map(M) -> List;
        _ -> load_from_dir(List)
    end;
load_migrations(DirBin) when is_binary(DirBin) ->
    load_from_dir(unicode:characters_to_list(DirBin)).

load_from_dir(Dir) ->
    case filelib:is_dir(Dir) of
        false -> [];
        true ->
            SqlFiles = lists:sort(filelib:wildcard(filename:join(Dir, "*.sql"))),
            ErlFiles = lists:sort(filelib:wildcard(filename:join(Dir, "*.erl"))),
            SqlMigs = [sql_file_migration(F) || F <- SqlFiles],
            ErlMigs = [erl_file_migration(F) || F <- ErlFiles],
            lists:sort(fun(#{name := A}, #{name := B}) -> A =< B end, SqlMigs ++ ErlMigs)
    end.

sql_file_migration(Path) ->
    Name = unicode:characters_to_binary(filename:basename(Path)),
    {ok, Bin} = file:read_file(Path),
    {UpSql, DownSql} = case binary:split(Bin, <<"-- down">>) of
        [U, D] -> {U, D};
        [U] -> {U, <<>>}
    end,
    #{name => Name, up_sql => UpSql, down_sql => DownSql}.

erl_file_migration(Path) ->
    Name = unicode:characters_to_binary(filename:basename(Path)),
    {Mod, Bin} = case compile:file(Path, [binary, return_errors, nowarn_unused_vars]) of
        {ok, M, B} -> {M, B};
        {error, [{_, [{Loc, By, Why} | _]} | _], _} ->
            Line = case Loc of {L, _} -> [integer_to_binary(L), ": "]; L when is_integer(L) -> [integer_to_binary(L), ": "]; none -> [] end,
            error({migration_failed, Name, compile, iolist_to_binary(["line ", Line, unicode:characters_to_binary(By:format_error(Why))])})
    end,
    _ = code:purge(Mod),
    {module, Mod} = code:load_binary(Mod, Path, Bin),
    #{
        name => Name,
        up => fun() -> Mod:up() end,
        down => fun() ->
            case erlang:function_exported(Mod, down, 0) of
                true -> Mod:down();
                false -> ok
            end
        end
    }.
