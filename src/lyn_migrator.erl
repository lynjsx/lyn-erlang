-module(lyn_migrator).

%% Migration runner supporting both module/map migrations and SQL/Erlang migration files:
%%   migrate/1, rollback/1, rollback/2, status/1, fresh/1.

-export([
    ensure_table/0,
    migrate/1,
    rollback/1, rollback/2,
    status/1,
    fresh/1
]).

ensure_table() ->
    lyn_db:exec_raw(
        <<"CREATE TABLE IF NOT EXISTS lyn_migrations ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT, "
          "name TEXT NOT NULL UNIQUE, "
          "batch INTEGER NOT NULL, "
          "ran_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);">>
    ).

%% Migrations can be a directory path (binary/string) or a list of #{name, up, down} maps
%% One run at a time in this app: two at once (two Studio tabs) would both apply the same file. For a run in another
%% process (`lyne db:migrate`), each migration is looked up again once its transaction has the database.
migrate(DirOrList) ->
    locked(fun() -> do_migrate(DirOrList) end).

locked(Fun) ->
    global:trans({?MODULE, self()}, Fun, [node()]).

do_migrate(DirOrList) ->
    ensure_table(),
    Migs = load_migrations(DirOrList),
    Ran = ran_names(),
    Pending = [M || #{name := N} = M <- Migs, not lists:member(N, Ran)],
    Batch = next_batch(),
    Applied = lists:filter(
        fun(#{name := Name, up := UpFun}) ->
            lyn_db:transaction(fun() ->
                case lyn_db:query_one(<<"SELECT id FROM lyn_migrations WHERE name = ?">>, [Name]) of
                    undefined ->
                        UpFun(),
                        lyn_db:execute(<<"INSERT INTO lyn_migrations (name, batch) VALUES (?, ?)">>, [Name, Batch]),
                        true;
                    _ -> false
                end
            end)
        end,
        Pending
    ),
    #{batch => Batch, applied => [N || #{name := N} <- Applied]}.

rollback(DirOrList) ->
    rollback(DirOrList, 1).

rollback(DirOrList, Steps) ->
    locked(fun() -> do_rollback(DirOrList, Steps) end).

do_rollback(DirOrList, Steps) ->
    ensure_table(),
    Migs = load_migrations(DirOrList),
    ByName = maps:from_list([{maps:get(name, M), M} || M <- Migs]),
    Batches = [maps:get(<<"batch">>, R) || R <- lyn_db:query(<<"SELECT DISTINCT batch FROM lyn_migrations ORDER BY batch DESC LIMIT ?">>, [Steps])],
    Rolled = lists:flatmap(
        fun(B) ->
            Rows = lyn_db:query(<<"SELECT name FROM lyn_migrations WHERE batch = ? ORDER BY id DESC">>, [B]),
            lists:map(
                fun(#{<<"name">> := Name}) ->
                    case maps:find(Name, ByName) of
                        {ok, #{down := DownFun}} when is_function(DownFun, 0) ->
                            lyn_db:transaction(fun() ->
                                DownFun(),
                                lyn_db:execute(<<"DELETE FROM lyn_migrations WHERE name = ?">>, [Name])
                            end);
                        _ ->
                            lyn_db:execute(<<"DELETE FROM lyn_migrations WHERE name = ?">>, [Name])
                    end,
                    Name
                end,
                Rows
            )
        end,
        Batches
    ),
    #{rolled_back => Rolled}.

status(DirOrList) ->
    ensure_table(),
    Migs = load_migrations(DirOrList),
    RanMap = maps:from_list([
        {maps:get(<<"name">>, R), maps:get(<<"batch">>, R)}
        || R <- lyn_db:query(<<"SELECT name, batch FROM lyn_migrations ORDER BY id">>)
    ]),
    [
        #{
            name => Name,
            ran => maps:is_key(Name, RanMap),
            batch => maps:get(Name, RanMap, undefined)
        }
        || #{name := Name} <- Migs
    ].

fresh(DirOrList) ->
    %% (in whatever order they point at each other)
    lyn_db:exec_raw(<<"PRAGMA foreign_keys = OFF">>),
    try lists:foreach(fun(T) -> lyn_schema:drop_table_if_exists(T) end, lyn_db:tables())
    after lyn_db:exec_raw(<<"PRAGMA foreign_keys = ON">>) end,
    migrate(DirOrList).

ran_names() ->
    [maps:get(<<"name">>, R) || R <- lyn_db:query(<<"SELECT name FROM lyn_migrations ORDER BY id">>)].

next_batch() ->
    case lyn_db:query_one(<<"SELECT COALESCE(MAX(batch), 0) AS b FROM lyn_migrations">>) of
        #{<<"b">> := B} when is_integer(B) -> B + 1;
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
    #{
        name => Name,
        up => fun() -> lyn_db:exec_raw(UpSql) end,
        down => fun() -> case string:trim(DownSql) of <<>> -> ok; DownTrim -> lyn_db:exec_raw(DownTrim) end end
    }.

erl_file_migration(Path) ->
    Name = unicode:characters_to_binary(filename:basename(Path)),
    {ok, Mod, Bin} = compile:file(Path, [binary, return_errors, nowarn_unused_vars]),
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
