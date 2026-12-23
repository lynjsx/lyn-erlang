-module(lyn_query).
-compile({no_auto_import, [min/2, max/2]}).

%% Fluent, injection-safe SQL Query Builder with full phpeir parity:
%%   from, select, distinct, where, or_where, where_in, where_null, where_not_null,
%%   where_group, join, left_join, group_by, having, order_by, limit, offset,
%%   get, first, find, count, sum, avg, min, max, pluck, exists,
%%   insert, insert_get_id, upsert, update, delete, paginate, to_sql.

-export([
    quoted/1,
    from/1,
    raw/1,
    select/2,
    distinct/1,
    where/3, where/4,
    or_where/3, or_where/4,
    where_in/3,
    where_null/2,
    where_not_null/2,
    where_group/2,
    join/4,
    left_join/4,
    group_by/2,
    having/4,
    order_by/2, order_by/3,
    limit/2,
    offset/2,
    to_sql/1,
    get/1,
    first/1,
    find/2,
    count/1,
    sum/2, avg/2, min/2, max/2,
    pluck/2,
    exists/1,
    insert/2,
    insert_get_id/2,
    upsert/4,
    update/2,
    delete/1,
    paginate/3
]).

-define(VALID_OPS, #{
    <<"=">> => true, <<"!=">> => true, <<"<>">> => true, <<"<">> => true,
    <<"<=">> => true, <<">">> => true, <<">=">> => true, <<"LIKE">> => true,
    <<"NOT LIKE">> => true, <<"IS">> => true, <<"IS NOT">> => true
}).

%% Columns everywhere are plain names (`price`, `items.price`, `*`, `items.*`) and may come from a request. A SQL
%% expression goes through raw/1 and must be text from your own code: `select(Q, [raw(<<"COUNT(*) AS n">>)])`.
raw(Sql) -> {lyn_sql, to_bin(Sql)}.

from(Table) ->
    #{
        table => safe_ident(Table),
        select => [<<"*">>],
        distinct => false,
        joins => [],
        wheres => [],
        groups => [],
        havings => [],
        orders => [],
        limit => undefined,
        offset => undefined
    }.

select(Q, Cols) when is_list(Cols) ->
    Q#{select => [safe_col(C) || C <- Cols]};
select(Q, Col) ->
    Q#{select => [safe_col(Col)]}.

distinct(Q) -> Q#{distinct => true}.

where(Q, Col, Val) -> where(Q, Col, <<"=">>, Val).
where(#{wheres := Ws} = Q, Col, Op0, Val) ->
    Op = check_op(Op0),
    Q#{wheres => Ws ++ [{<<"AND">>, safe_col(Col), Op, Val}]}.

or_where(Q, Col, Val) -> or_where(Q, Col, <<"=">>, Val).
or_where(#{wheres := Ws} = Q, Col, Op0, Val) ->
    Op = check_op(Op0),
    Q#{wheres => Ws ++ [{<<"OR">>, safe_col(Col), Op, Val}]}.

where_in(#{wheres := Ws} = Q, Col, Values) when is_list(Values) ->
    Q#{wheres => Ws ++ [{<<"AND">>, in, safe_col(Col), Values}]}.

where_null(#{wheres := Ws} = Q, Col) ->
    Q#{wheres => Ws ++ [{<<"AND">>, is_null, safe_col(Col)}]}.

where_not_null(#{wheres := Ws} = Q, Col) ->
    Q#{wheres => Ws ++ [{<<"AND">>, is_not_null, safe_col(Col)}]}.

where_group(#{wheres := Ws} = Q, Fun) when is_function(Fun, 1) ->
    Sub = Fun(from(maps:get(table, Q))),
    Q#{wheres => Ws ++ [{<<"AND">>, group, maps:get(wheres, Sub)}]}.

join(#{joins := Js} = Q, Table, First, Second) ->
    Q#{joins => Js ++ [{<<"INNER JOIN">>, safe_ident(Table), safe_col(First), safe_col(Second)}]}.

left_join(#{joins := Js} = Q, Table, First, Second) ->
    Q#{joins => Js ++ [{<<"LEFT JOIN">>, safe_ident(Table), safe_col(First), safe_col(Second)}]}.

group_by(#{groups := Gs} = Q, Cols) when is_list(Cols) ->
    Q#{groups => Gs ++ [safe_col(C) || C <- Cols]};
group_by(#{groups := Gs} = Q, Col) ->
    Q#{groups => Gs ++ [safe_col(Col)]}.

having(#{havings := Hs} = Q, Expr, Op0, Val) ->
    Q#{havings => Hs ++ [{safe_col(Expr), check_op(Op0), Val}]}.

order_by(Q, Col) -> order_by(Q, Col, <<"ASC">>).
order_by(#{orders := Os} = Q, Col, Dir0) ->
    Dir = case string:uppercase(to_bin(Dir0)) of
        <<"DESC">> -> <<"DESC">>;
        _ -> <<"ASC">>
    end,
    Q#{orders => Os ++ [{safe_col(Col), Dir}]}.

limit(Q, N) when is_integer(N), N >= 0 -> Q#{limit => N}.
offset(Q, N) when is_integer(N), N >= 0 -> Q#{offset => N}.

to_sql(#{table := Table, select := Select, distinct := Dist, joins := Joins, wheres := Wheres, groups := Groups, havings := Havings, orders := Orders, limit := Lim, offset := Off}) ->
    DistSql = case Dist of true -> <<"DISTINCT ">>; false -> <<>> end,
    SelSql = iolist_to_binary(lists:join(<<", ">>, Select)),
    JoinSql = iolist_to_binary([
        <<" ", Type/binary, " ", JT/binary, " ON ", A/binary, " = ", B/binary>>
        || {Type, JT, A, B} <- Joins
    ]),
    {WhereSql, WBindings} = build_where(Wheres),
    GroupSql = case Groups of
        [] -> <<>>;
        _ -> <<" GROUP BY ", (iolist_to_binary(lists:join(<<", ">>, Groups)))/binary>>
    end,
    {HavingSql, HBindings} = case Havings of
        [] -> {<<>>, []};
        _ ->
            HParts = [<<E/binary, " ", O/binary, " ?">> || {E, O, _} <- Havings],
            {<<" HAVING ", (iolist_to_binary(lists:join(<<" AND ">>, HParts)))/binary>>, [V || {_, _, V} <- Havings]}
    end,
    OrderSql = case Orders of
        [] -> <<>>;
        _ -> <<" ORDER BY ", (iolist_to_binary(lists:join(<<", ">>, [<<C/binary, " ", D/binary>> || {C, D} <- Orders])))/binary>>
    end,
    LimSql = case Lim of undefined -> <<>>; LimN -> <<" LIMIT ", (integer_to_binary(LimN))/binary>> end,
    OffSql = case Off of undefined -> <<>>; OffN -> <<" OFFSET ", (integer_to_binary(OffN))/binary>> end,
    Sql = <<"SELECT ", DistSql/binary, SelSql/binary, " FROM ", Table/binary, JoinSql/binary, WhereSql/binary, GroupSql/binary, HavingSql/binary, OrderSql/binary, LimSql/binary, OffSql/binary>>,
    {Sql, WBindings ++ HBindings}.

get(Q) ->
    {Sql, Bindings} = to_sql(Q),
    lyn_db:query(Sql, Bindings).

first(Q) ->
    case ?MODULE:get(limit(Q, 1)) of
        [Row | _] -> Row;
        [] -> undefined
    end.

find(Q, Id) ->
    first(where(Q, <<"id">>, Id)).

count(Q) ->
    aggregate(Q, <<"COUNT(*)">>, 0).

sum(Q, Col) ->
    aggregate(Q, <<"SUM(", (safe_col(Col))/binary, ")">>, 0).

avg(Q, Col) ->
    aggregate(Q, <<"AVG(", (safe_col(Col))/binary, ")">>, 0.0).

min(Q, Col) ->
    aggregate(Q, <<"MIN(", (safe_col(Col))/binary, ")">>, undefined).

max(Q, Col) ->
    aggregate(Q, <<"MAX(", (safe_col(Col))/binary, ")">>, undefined).

aggregate(Q, Expr, Default) ->
    Q1 = Q#{select => [<<Expr/binary, " AS __agg">>], orders => [], limit => undefined, offset => undefined},
    {Sql, Bindings} = to_sql(Q1),
    case lyn_db:query_one(Sql, Bindings) of
        #{<<"__agg">> := undefined} -> Default;
        #{<<"__agg">> := Val} -> Val;
        _ -> Default
    end.

pluck(Q, Col0) ->
    Col = safe_col(Col0),
    Key = lists:last(binary:split(Col, <<".">>, [global])),
    Rows = ?MODULE:get(select(Q, [Col0])),
    [maps:get(Key, R, undefined) || R <- Rows].

exists(Q) ->
    count(Q) > 0.

insert(#{table := Table}, Row) when is_map(Row) ->
    Pairs = [{safe_ident(K), V} || {K, V} <- maps:to_list(Row)],
    Cols = [K || {K, _} <- Pairs],
    Vals = [V || {_, V} <- Pairs],
    Placeholders = lists:duplicate(length(Cols), <<"?">>),
    Sql = <<"INSERT INTO ", Table/binary, " (", (iolist_to_binary(lists:join(<<", ">>, Cols)))/binary,
            ") VALUES (", (iolist_to_binary(lists:join(<<", ">>, Placeholders)))/binary, ")">>,
    lyn_db:execute(Sql, Vals).

insert_get_id(Q, Row) ->
    #{last_insert_rowid := Id} = insert(Q, Row),
    Id.

upsert(#{table := Table}, Row, ConflictCols, UpdateCols) when is_map(Row) ->
    Pairs = [{safe_ident(K), V} || {K, V} <- maps:to_list(Row)],
    Cols = [K || {K, _} <- Pairs],
    Vals = [V || {_, V} <- Pairs],
    Placeholders = lists:duplicate(length(Cols), <<"?">>),
    Conf = iolist_to_binary(lists:join(<<", ">>, [safe_ident(C) || C <- ConflictCols])),
    Upd = iolist_to_binary(lists:join(<<", ">>, [
        <<(safe_ident(C))/binary, " = excluded.", (safe_ident(C))/binary>> || C <- UpdateCols
    ])),
    Sql = <<"INSERT INTO ", Table/binary, " (", (iolist_to_binary(lists:join(<<", ">>, Cols)))/binary,
            ") VALUES (", (iolist_to_binary(lists:join(<<", ">>, Placeholders)))/binary,
            ") ON CONFLICT(", Conf/binary, ") DO UPDATE SET ", Upd/binary>>,
    lyn_db:execute(Sql, Vals).

update(#{table := Table, wheres := Wheres} = Q, Values) when is_map(Values) ->
    ok = only_wheres(Q, update),
    Pairs = [{safe_ident(K), V} || {K, V} <- maps:to_list(Values)],
    SetSql = iolist_to_binary(lists:join(<<", ">>, [<<K/binary, " = ?">> || {K, _} <- Pairs])),
    SetVals = [V || {_, V} <- Pairs],
    {WhereSql, WBindings} = build_where(Wheres),
    Sql = <<"UPDATE ", Table/binary, " SET ", SetSql/binary, WhereSql/binary>>,
    lyn_db:execute(Sql, SetVals ++ WBindings).

%% An UPDATE or DELETE has only the where conditions: a limit, offset, join or group left out without a word would
%% change every matching row.
only_wheres(#{joins := Joins, groups := Groups, havings := Havings, limit := Limit, offset := Offset}, Name) ->
    case [Part || {Part, true} <- [{join, Joins =/= []}, {group_by, Groups =/= []}, {having, Havings =/= []},
                                   {limit, Limit =/= undefined}, {offset, Offset =/= undefined}]] of
        [] -> ok;
        [Part | _] ->
            Text = io_lib:format("~s can't follow ~s, which it would leave out: pick the rows first, for example "
                                 "Ids = lyn_query:pluck(Q, <<\"id\">>), then lyn_query:where_in(..., <<\"id\">>, Ids)", [Name, Part]),
            error({query_part_left_out, Part, iolist_to_binary(Text)})
    end.

delete(#{table := Table, wheres := Wheres} = Q) ->
    ok = only_wheres(Q, delete),
    {WhereSql, WBindings} = build_where(Wheres),
    Sql = <<"DELETE FROM ", Table/binary, WhereSql/binary>>,
    lyn_db:execute(Sql, WBindings).

paginate(Q, Page0, PerPage0) ->
    Page = erlang:max(1, Page0),
    PerPage = erlang:max(1, erlang:min(200, PerPage0)),
    Total = count(Q),
    Items = ?MODULE:get(offset(limit(Q, PerPage), (Page - 1) * PerPage)),
    LastPage = erlang:max(1, (Total + PerPage - 1) div PerPage),
    #{
        <<"data">> => Items,
        <<"total">> => Total,
        <<"page">> => Page,
        <<"per_page">> => PerPage,
        <<"last_page">> => LastPage
    }.

build_where([]) -> {<<>>, []};
build_where(Wheres) ->
    {Parts, Bindings} = build_where_clauses(Wheres, true, [], []),
    {<<" WHERE ", (iolist_to_binary(lists:reverse(Parts)))/binary>>, lists:reverse(Bindings)}.

build_where_clauses([], _First, Parts, Bindings) ->
    {Parts, Bindings};
build_where_clauses([Clause | Rest], First, Parts, Bindings) ->
    {Bool, SqlPart, NewBinds} = format_clause(Clause),
    Prefix = case First of true -> <<>>; false -> <<" ", Bool/binary, " ">> end,
    build_where_clauses(Rest, false, [<<Prefix/binary, SqlPart/binary>> | Parts], lists:reverse(NewBinds) ++ Bindings).

format_clause({Bool, is_null, Col}) ->
    {Bool, <<Col/binary, " IS NULL">>, []};
format_clause({Bool, is_not_null, Col}) ->
    {Bool, <<Col/binary, " IS NOT NULL">>, []};
format_clause({Bool, in, _Col, []}) ->
    {Bool, <<"1 = 0">>, []};
format_clause({Bool, in, Col, Vals}) ->
    Ps = iolist_to_binary(lists:join(<<", ">>, lists:duplicate(length(Vals), <<"?">>))),
    {Bool, <<Col/binary, " IN (", Ps/binary, ")">>, Vals};
format_clause({Bool, group, SubWheres}) ->
    {Parts, Binds} = build_where_clauses(SubWheres, true, [], []),
    {Bool, <<"(", (iolist_to_binary(lists:reverse(Parts)))/binary, ")">>, lists:reverse(Binds)};
format_clause({Bool, Col, Op, Val}) ->
    {Bool, <<Col/binary, " ", Op/binary, " ?">>, [Val]}.

check_op(Op0) ->
    Op = string:uppercase(string:trim(to_bin(Op0))),
    case maps:is_key(Op, ?VALID_OPS) of
        true -> Op;
        false -> error({invalid_sql_operator, Op0})
    end.

safe_ident(Name) ->
    B = to_bin(Name),
    case re:run(B, <<"^[A-Za-z_][A-Za-z0-9_]*\\z">>) of
        {match, _} -> quoted(B);
        nomatch -> error({invalid_sql_identifier, Name})
    end.

%% A name that is a word of SQL (a table `order`, a column `group`) only works in quotes. The others stay as they are:
%% SQLite would take a misspelled column in quotes for a text
quoted(Name) ->
    case re:run(Name, <<"^(?:add|all|alter|and|as|autoincrement|between|case|check|collate|commit|constraint|create|default|deferrable|delete|distinct|"
                        "drop|else|escape|exists|foreign|from|group|having|in|index|insert|intersect|into|is|isnull|join|limit|not|nothing|notnull|on|or|"
                        "order|primary|references|returning|select|set|table|then|to|transaction|union|unique|update|using|values|when|where)\\z">>,
                [caseless, {capture, none}]) of
        match -> <<$", Name/binary, $">>;
        nomatch -> Name
    end.

safe_col({lyn_sql, Sql}) -> Sql;
safe_col(Name) ->
    B = to_bin(Name),
    case re:run(B, <<"^(\\*|[A-Za-z_][A-Za-z0-9_]*(\\.[A-Za-z_][A-Za-z0-9_]*)?(\\.\\*)?)\\z">>) of
        {match, _} -> iolist_to_binary(lists:join(<<".">>, [quoted(Part) || Part <- binary:split(B, <<".">>, [global])]));
        nomatch -> error({invalid_sql_column, Name})
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
