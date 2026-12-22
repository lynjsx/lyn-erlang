-module(lyn_sql_guard).

%% Studio's SQL Runner: is a statement a single read? A statement that isn't runs only when the developer ticks
%% "Allow write queries". A read runs with `PRAGMA query_only` on, so that SQLite itself refuses a write that got
%% past these rules. (The same rules as lyn-php's SqlGuard, for SQLite.)
%%
%% The app has one connection. query_only is on for this one statement only: a write of the app never meets it, and it
%% can't stay on when the request that asked for the read is stopped (see lyn_sqlite_port).

-export([problem/1, read/1, read/2, read/3]).

%% As many rows as the page shows, and as long as a read may keep the app's own queries waiting
-define(ROWS, 200).
-define(READ_MS, 10000).

-define(WORDS, [<<"INSERT">>, <<"UPDATE">>, <<"DELETE">>, <<"MERGE">>, <<"UPSERT">>, <<"CREATE">>, <<"DROP">>, <<"ALTER">>,
    <<"TRUNCATE">>, <<"RENAME">>, <<"ATTACH">>, <<"DETACH">>, <<"VACUUM">>, <<"REINDEX">>, <<"ANALYZE">>, <<"ANALYSE">>,
    <<"GRANT">>, <<"REVOKE">>, <<"INTO">>, <<"COPY">>, <<"CALL">>, <<"EXEC">>, <<"EXECUTE">>, <<"DO">>, <<"LOCK">>, <<"UNLOCK">>,
    <<"SET">>, <<"RESET">>, <<"LOAD">>, <<"HANDLER">>, <<"PREPARE">>, <<"DEALLOCATE">>, <<"LISTEN">>, <<"NOTIFY">>,
    <<"CHECKPOINT">>, <<"CLUSTER">>, <<"BEGIN">>, <<"COMMIT">>, <<"ROLLBACK">>, <<"SAVEPOINT">>, <<"RELEASE">>, <<"OUTFILE">>,
    <<"DUMPFILE">>, <<"UESCAPE">>, <<"SHUTDOWN">>, <<"KILL">>, <<"DBCC">>, <<"BACKUP">>, <<"RESTORE">>, <<"DENY">>,
    <<"RECONFIGURE">>, <<"WAITFOR">>, <<"WRITETEXT">>, <<"UPDATETEXT">>, <<"BULK">>]).

-define(FUNCTIONS, <<"^(?:LOAD_EXTENSION|LOAD_FILE|READFILE|WRITEFILE|EDIT|FTS3_TOKENIZER|LO_.*|LOWRITE|LOREAD|NEXTVAL|SETVAL|LASTVAL"
    "|SET_CONFIG|SLEEP|BENCHMARK|XP_.*|SP_.*|OPENROWSET|OPENQUERY|OPENDATASOURCE|DBLINK.*|QUERY_TO_XML.*|CURSOR_TO_XML.*|TABLE_TO_XML.*"
    "|SCHEMA_TO_XML.*|DATABASE_TO_XML.*|GET_LOCK|RELEASE_LOCK|RELEASE_ALL_LOCKS|MASTER_.*_WAIT|SOURCE_POS_WAIT|SYS_EXEC|SYS_EVAL"
    "|PG_(?:READ_|LS_|FILE_|SLEEP|ADVISORY_|TRY_ADVISORY_|LOGICAL_|REPLICATION_|CREATE_|DROP_|COPY_|BACKUP_|START_BACKUP|STOP_BACKUP"
    "|STAT_RESET|STAT_FILE|WAL_REPLAY_|LOG_|TERMINATE_|CANCEL_|RELOAD_CONF|ROTATE_LOGFILE|SWITCH_WAL|PROMOTE|NOTIFY|EXPORT_SNAPSHOT).*)$">>).

-define(PRAGMAS_OF_A_TABLE, [<<"table_info">>, <<"table_xinfo">>, <<"index_list">>, <<"index_info">>, <<"index_xinfo">>,
    <<"foreign_key_list">>, <<"foreign_key_check">>, <<"integrity_check">>, <<"quick_check">>]).

-define(PRAGMAS, [<<"database_list">>, <<"collation_list">>, <<"compile_options">>, <<"function_list">>, <<"module_list">>,
    <<"pragma_list">>, <<"table_list">>, <<"user_version">>, <<"schema_version">>, <<"application_id">>, <<"page_count">>,
    <<"page_size">>, <<"freelist_count">>, <<"encoding">>, <<"journal_mode">>, <<"foreign_keys">>, <<"data_version">>,
    <<"auto_vacuum">>, <<"cache_size">>, <<"synchronous">>, <<"busy_timeout">>, <<"query_only">> | ?PRAGMAS_OF_A_TABLE]).

%% `undefined` for a single statement that only reads, else why not, in words ("UPDATE is not for reading")
-spec problem(binary()) -> undefined | binary().
problem(Sql) ->
    case tokens(Sql) of
        {error, Why} -> Why;
        Tokens0 ->
            Tokens = drop_trailing_semicolons(Tokens0),
            case lists:keymember(<<";">>, 2, Tokens) of
                true -> <<"only one statement at a time">>;
                false -> statement_problem(Tokens)
            end
    end.

drop_trailing_semicolons(Tokens) ->
    lists:reverse(lists:dropwhile(fun({_, T}) -> T =:= <<";">> end, lists:reverse(Tokens))).

statement_problem(Tokens) ->
    First = case Tokens of [{word, W} | _] -> string:uppercase(W); _ -> <<>> end,
    case First of
        <<"PRAGMA">> -> pragma_problem(tl(Tokens));
        _ ->
            case lists:member(First, [<<"SELECT">>, <<"WITH">>, <<"VALUES">>, <<"EXPLAIN">>, <<"SHOW">>, <<"DESCRIBE">>, <<"DESC">>]) of
                false -> <<"a read starts with SELECT, WITH, VALUES, EXPLAIN, SHOW, DESCRIBE or PRAGMA">>;
                true -> words_problem(Tokens, 0, First)
            end
    end.

words_problem([], _, _) -> undefined;
words_problem([{Kind, Text} | Rest], I, First) ->
    Upper = string:uppercase(case Kind of name -> string:trim(binary:part(Text, 1, byte_size(Text) - 2)); _ -> Text end),
    Denied = case Kind =:= word andalso I > 0 andalso (First =/= <<"SHOW">> orelse Upper =:= <<"INTO">>) of
        true -> denied_word(Upper);
        false -> undefined
    end,
    Next = case Rest of [{_, N} | _] -> N; [] -> undefined end,
    case Denied of
        undefined ->
            case (Kind =:= word orelse Kind =:= name) andalso Next =:= <<"(">> andalso re:run(Upper, ?FUNCTIONS) =/= nomatch of
                true -> <<Upper/binary, "() does more than read the database">>;
                false -> words_problem(Rest, I + 1, First)
            end;
        Word -> <<Word/binary, " is not for reading">>
    end.

%% Servers read 1.0INTO as 1.0 INTO: a word that starts with digits is checked from each of its positions (a word
%% is never empty)
denied_word(<<C, _/binary>> = Upper) ->
    Digit = C >= $0 andalso C =< $9,
    Positions = case Digit of true -> lists:seq(0, byte_size(Upper) - 1); false -> [0] end,
    first_denied([binary:part(Upper, At, byte_size(Upper) - At) || At <- Positions]).

first_denied([]) -> undefined;
first_denied([W | Rest]) ->
    case lists:member(W, ?WORDS) of
        true -> W;
        false -> first_denied(Rest)
    end.

pragma_problem(Tokens0) ->
    Tokens = case Tokens0 of [_, {mark, <<".">>} | R] -> R; _ -> Tokens0 end,
    {Kind, Name} = case Tokens of [{K, N} | _] -> {K, string:lowercase(N)}; [] -> {none, <<>>} end,
    case Kind =:= word andalso lists:member(Name, ?PRAGMAS) of
        false -> <<"PRAGMA ", Name/binary, " is not one of those that only read">>;
        true ->
            Rest = tl(Tokens),
            OfTable = case Rest of
                [{_, <<"(">>}, {K2, _}, {_, <<")">>}] -> K2 =/= mark andalso lists:member(Name, ?PRAGMAS_OF_A_TABLE);
                _ -> false
            end,
            case Rest =:= [] orelse OfTable of
                true -> undefined;
                false -> <<"PRAGMA ", Name/binary, " would set a value">>
            end
    end.

%% Runs a read: its first rows, and how many there are
-spec read(binary()) -> #{rows := [map()], count := non_neg_integer()}.
read(Sql) -> read(default, Sql).
%% ...on this connection of the app
read(Conn, Sql) -> lyn_db:read(Conn, Sql, ?ROWS, ?READ_MS).
read(Sql, Keep, Ms) -> lyn_db:read(Sql, Keep, Ms).

tokens(Sql) ->
    case {binary:match(Sql, <<0>>), unicode:characters_to_binary(Sql)} of
        {nomatch, Sql} -> tokens(Sql, []);
        {nomatch, _} -> {error, <<"it is not UTF-8 text">>};
        _ -> {error, <<"it contains a NUL byte">>}
    end.

tokens(<<>>, Acc) -> lists:reverse(Acc);
tokens(<<C, R/binary>>, Acc) when C =:= $\s; C =:= $\t; C =:= $\n; C =:= $\r; C =:= $\f; C =:= $\v ->
    tokens(R, Acc);
tokens(<<"--", _/binary>> = S, Acc) ->
    {Line, Rest} = case binary:split(S, <<"\n">>) of [L, R] -> {L, <<"\n", R/binary>>}; [L] -> {L, <<>>} end,
    case binary:match(string:trim(Line, trailing, "\r"), <<"\r">>) of
        nomatch -> tokens(Rest, Acc);
        _ -> {error, <<"a comment contains a carriage return">>}
    end;
tokens(<<"/*", R/binary>>, Acc) ->
    case binary:split(R, <<"*/">>) of
        [Comment, Rest] ->
            case binary:match(Comment, <<"/*">>) =/= nomatch orelse re:run(Comment, <<"^(?:!|\\+|M!)">>) =/= nomatch of
                true -> {error, <<"a comment is nested, not closed, or one that the server runs (/*! */)">>};
                false -> tokens(Rest, Acc)
            end;
        [_] -> {error, <<"a comment is nested, not closed, or one that the server runs (/*! */)">>}
    end;
tokens(<<Q, _/binary>> = S, Acc) when Q =:= $'; Q =:= $"; Q =:= $`; Q =:= $[ ->
    Close = case Q of $[ -> $]; _ -> Q end,
    case quoted(S, 1, Close, Q) of
        {ok, Len} ->
            <<Text:Len/binary, Rest/binary>> = S,
            tokens(Rest, [{case Q of $' -> string; _ -> name end, Text} | Acc]);
        error -> {error, <<"a quote is not closed">>}
    end;
tokens(S, Acc) ->
    case re:run(S, <<"^[\\w\\x80-\\xff][\\w$\\x80-\\xff]*">>, [{capture, first, binary}]) of
        {match, [W]} ->
            case re:run(W, <<"[\\xC2\\xE1-\\xE3]">>) =/= nomatch andalso odd_space(W) of
                true -> {error, <<"it has a space outside quotes that is not an ordinary one">>};
                false -> tokens(binary:part(S, byte_size(W), byte_size(S) - byte_size(W)), [{word, W} | Acc])
            end;
        nomatch ->
            <<C, R/binary>> = S,
            tokens(R, [{mark, <<C>>} | Acc])
    end.

%% (W is whole UTF-8 characters: the text is UTF-8, and a word takes every byte of a character)
odd_space(W) ->
    re:run(W, <<"[\\p{Z}\\x{85}]">>, [unicode]) =/= nomatch.

%% The length of a quoted text, the quotes included; a doubled closing quote (other than ]) stays inside
quoted(S, At, Close, Open) ->
    case binary:match(S, <<Close>>, [{scope, {At, byte_size(S) - At}}]) of
        nomatch -> error;
        {Pos, 1} ->
            Doubled = Open =/= $[ andalso byte_size(S) > Pos + 1 andalso binary:at(S, Pos + 1) =:= Close,
            case Doubled of
                true -> quoted(S, Pos + 2, Close, Open);
                false -> {ok, Pos + 1}
            end
    end.
