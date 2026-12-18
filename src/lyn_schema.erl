-module(lyn_schema).

%% Declarative DDL Schema Builder for SQLite migrations:
%%   create_table/2, alter_table/2, drop_table/1, drop_table_if_exists/1,
%%   id/1, string/2, text/2, integer/2, bigint/2, float/2, boolean/2, datetime/2,
%%   json/2, timestamps/1, soft_deletes/1, foreign_key/3, index/2, unique/2.

-export([
    create_table/2,
    alter_table/2,
    drop_table/1,
    drop_table_if_exists/1,
    id/1, id/2,
    string/2, string/3,
    text/2, text/3,
    integer/2, integer/3,
    bigint/2, bigint/3,
    float_col/2, float_col/3,
    boolean/2, boolean/3,
    datetime/2, datetime/3,
    json_col/2, json_col/3,
    timestamps/1,
    soft_deletes/1,
    foreign_key/4,
    index/2,
    unique_index/2
]).

create_table(Name0, BuilderFun) when is_function(BuilderFun, 1) ->
    Name = safe_ident(Name0),
    T0 = #{table => Name, cols => [], fks => [], indexes => []},
    T1 = BuilderFun(T0),
    ColDefs = [format_col(C) || C <- maps:get(cols, T1)],
    FkDefs = [format_fk(F) || F <- maps:get(fks, T1)],
    AllDefs = iolist_to_binary(lists:join(<<", ">>, ColDefs ++ FkDefs)),
    Sql = <<"CREATE TABLE IF NOT EXISTS ", Name/binary, " (", AllDefs/binary, ");">>,
    ok = lyn_db:exec_raw(Sql),
    lists:foreach(
        fun({Unique, Cols}) ->
            U = case Unique of true -> <<"UNIQUE ">>; false -> <<>> end,
            CStr = iolist_to_binary(lists:join(<<", ">>, Cols)),
            IdxName = <<"idx_", Name/binary, "_", (iolist_to_binary(lists:join(<<"_">>, Cols)))/binary>>,
            ok = lyn_db:exec_raw(<<"CREATE ", U/binary, "INDEX IF NOT EXISTS ", IdxName/binary, " ON ", Name/binary, " (", CStr/binary, ");">>)
        end,
        maps:get(indexes, T1)
    ),
    ok.

alter_table(Name0, BuilderFun) when is_function(BuilderFun, 1) ->
    Name = safe_ident(Name0),
    T0 = #{table => Name, cols => [], fks => [], indexes => []},
    T1 = BuilderFun(T0),
    lists:foreach(
        fun(Col) ->
            Sql = <<"ALTER TABLE ", Name/binary, " ADD COLUMN ", (format_col(Col))/binary, ";">>,
            ok = lyn_db:exec_raw(Sql)
        end,
        maps:get(cols, T1)
    ),
    ok.

drop_table(Name0) ->
    lyn_db:exec_raw(<<"DROP TABLE ", (safe_ident(Name0))/binary, ";">>).

drop_table_if_exists(Name0) ->
    lyn_db:exec_raw(<<"DROP TABLE IF EXISTS ", (safe_ident(Name0))/binary, ";">>).

id(T) -> id(T, <<"id">>).
id(#{cols := Cs} = T, Name) ->
    T#{cols => Cs ++ [#{name => safe_ident(Name), type => <<"INTEGER PRIMARY KEY AUTOINCREMENT">>, opts => #{}}]}.

string(T, Name) -> string(T, Name, #{}).
string(T, Name, Opts) -> add_col(T, Name, <<"TEXT">>, Opts).

text(T, Name) -> text(T, Name, #{}).
text(T, Name, Opts) -> add_col(T, Name, <<"TEXT">>, Opts).

integer(T, Name) -> integer(T, Name, #{}).
integer(T, Name, Opts) -> add_col(T, Name, <<"INTEGER">>, Opts).

bigint(T, Name) -> bigint(T, Name, #{}).
bigint(T, Name, Opts) -> add_col(T, Name, <<"INTEGER">>, Opts).

float_col(T, Name) -> float_col(T, Name, #{}).
float_col(T, Name, Opts) -> add_col(T, Name, <<"REAL">>, Opts).

boolean(T, Name) -> boolean(T, Name, #{}).
boolean(T, Name, Opts) -> add_col(T, Name, <<"INTEGER">>, Opts).

datetime(T, Name) -> datetime(T, Name, #{}).
datetime(T, Name, Opts) -> add_col(T, Name, <<"TEXT">>, Opts).

json_col(T, Name) -> json_col(T, Name, #{}).
json_col(T, Name, Opts) -> add_col(T, Name, <<"TEXT">>, Opts).

timestamps(T0) ->
    T1 = datetime(T0, <<"created_at">>, #{default => raw_sql(<<"CURRENT_TIMESTAMP">>)}),
    datetime(T1, <<"updated_at">>, #{default => raw_sql(<<"CURRENT_TIMESTAMP">>)}).

soft_deletes(T) ->
    datetime(T, <<"deleted_at">>, #{nullable => true}).

foreign_key(#{fks := Fks} = T, Col, RefTable, RefCol) ->
    T#{fks => Fks ++ [{safe_ident(Col), safe_ident(RefTable), safe_ident(RefCol)}]}.

index(#{indexes := Idxs} = T, Cols) when is_list(Cols) ->
    T#{indexes => Idxs ++ [{false, [safe_ident(C) || C <- Cols]}]};
index(T, Col) ->
    index(T, [Col]).

unique_index(#{indexes := Idxs} = T, Cols) when is_list(Cols) ->
    T#{indexes => Idxs ++ [{true, [safe_ident(C) || C <- Cols]}]};
unique_index(T, Col) ->
    unique_index(T, [Col]).

add_col(#{cols := Cs} = T, Name, Type, Opts) ->
    T#{cols => Cs ++ [#{name => safe_ident(Name), type => Type, opts => Opts}]}.

raw_sql(S) -> {raw_sql, S}.

format_col(#{name := Name, type := Type, opts := Opts}) ->
    Null = case maps:get(nullable, Opts, false) of
        true -> <<>>;
        false ->
            case binary:match(Type, <<"PRIMARY KEY">>) =/= nomatch of
                true -> <<>>;
                false -> <<" NOT NULL">>
            end
    end,
    Uniq = case maps:get(unique, Opts, false) of true -> <<" UNIQUE">>; false -> <<>> end,
    Def = case maps:find(default, Opts) of
        error -> <<>>;
        {ok, {raw_sql, S}} -> <<" DEFAULT ", S/binary>>;
        {ok, true} -> <<" DEFAULT 1">>;
        {ok, false} -> <<" DEFAULT 0">>;
        {ok, N} when is_integer(N) -> <<" DEFAULT ", (integer_to_binary(N))/binary>>;
        {ok, F} when is_float(F) -> <<" DEFAULT ", (float_to_binary(F, [short]))/binary>>;
        {ok, B} when is_binary(B) -> <<" DEFAULT '", (binary:replace(B, <<"'">>, <<"''">>, [global]))/binary, "'">>;
        {ok, undefined} -> <<" DEFAULT NULL">>
    end,
    <<Name/binary, " ", Type/binary, Null/binary, Uniq/binary, Def/binary>>.

format_fk({Col, RefTable, RefCol}) ->
    <<"FOREIGN KEY (", Col/binary, ") REFERENCES ", RefTable/binary, "(", RefCol/binary, ") ON DELETE CASCADE">>.

safe_ident(Name) ->
    B = to_bin(Name),
    case re:run(B, <<"^[A-Za-z_][A-Za-z0-9_]*\\z">>) of
        {match, _} -> B;
        nomatch -> error({invalid_identifier, Name})
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
