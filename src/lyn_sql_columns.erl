-module(lyn_sql_columns).

%% Tells which columns the placeholders of a statement belong to: those that a value is stored in or compared with. The
%% profiler hides the values of the sensitive ones (lyn_redact). It reads the statement's words, not its grammar: a value
%% belongs to every column of its expression, on both sides of the `=` (`COALESCE(token, '') = ?`), and to all those of a
%% comparison of several (`(token, id) = (?, ?)`). Where it can't tell, it says so (`unknown`), and the value is hidden
%% when it is a text. The same reading as lyn-php's (src/Dev/SqlPlaceholders.php), with its table of statements as a test.
%%
%% Also: the tables that a statement reads or changes, for live values (tables/2).

-export([of_placeholders/1, of_placeholders/2, tables/2]).

%% Longer statements aren't read (a request mustn't wait for its profile), nor those with more brackets in one another
-define(LONGEST, 200000).
-define(DEEPEST, 500).
%% A longer text isn't looked at for the name of a secret
-define(LONGEST_NAME, 200).
%% An expression with more columns than this has `unknown` for the rest
-define(MOST, 50).

%% Names of an expression: from which bracket in it each one is (0: none, it is its own; -1: several)
-type names() :: #{binary() | unknown | {later, non_neg_integer(), non_neg_integer()} => integer()}.
-type columns() :: undefined | #{non_neg_integer() => binary()} | {later, non_neg_integer()}.

%% An open bracket, the statement itself the first
-record(f, {
    %% What opened it
    is = base :: base | '(' | '[' | 'CASE' | 'VALUES',
    number = 0 :: non_neg_integer(),
    %% The expression it is a part of
    in :: undefined | non_neg_integer(),
    %% The word before it (FROM, USING...) when it is one of a query's tables
    source :: undefined | binary(),
    %% Is it a query, whose commas end an expression?
    query = false :: boolean(),
    %% The columns whose values it stands for; those that a SELECT in it is stored in; those of a row's values, and which comes now
    given = #{} :: names(),
    into :: columns(),
    list :: columns(),
    item = 0 :: non_neg_integer(),
    %% What the WHENs of `CASE a WHEN ...` are compared with
    kept :: undefined | none | {names(), [non_neg_integer()], undefined | non_neg_integer()},
    %% The expression that is read now: its names, its placeholders, its number if it has one, is the next AND BETWEEN's,
    %% are its columns among `given`, as `source`, and can a SELECT follow
    names = #{} :: names(),
    places = [] :: [non_neg_integer()],
    at :: undefined | non_neg_integer(),
    between = false :: boolean(),
    gives = false :: boolean(),
    tables :: undefined | binary(),
    fresh = false :: boolean()
}).
-record(s, {
    tokens :: tuple(),
    open = [] :: [#f{}],
    depth = 0 :: non_neg_integer(),
    brackets = 0 :: non_neg_integer(),
    %% Something is where it can't be: a bracket or CASE that ends without a beginning, a query's word in a CASE
    broken = false :: boolean(),
    %% The value that each placeholder stands for, from 1, and the expression it is in
    numbers = #{} :: #{non_neg_integer() => pos_integer()},
    named = #{} :: #{binary() => pos_integer()},
    highest = 0 :: non_neg_integer(),
    places = #{} :: #{non_neg_integer() => non_neg_integer()},
    %% The expressions that hold a placeholder or a bracket: {names, the one its bracket is a part of, that bracket, what it sees}
    count = 0 :: non_neg_integer(),
    expressions = #{} :: map(),
    alike = #{} :: map(),
    %% The columns that are told after the rows: `(VALUES (?, ?)) AS source (id, token)`
    later = #{} :: #{non_neg_integer() => columns()},
    %% The columns that another name stands for: `SELECT token AS t`
    aliases = #{} :: #{binary() => names()}
}).

%% #{number of a placeholder => its columns}; `unknown` for a statement that isn't read
-spec of_placeholders(binary()) -> #{pos_integer() => [binary() | unknown]} | unknown.
of_placeholders(Sql) -> of_placeholders(Sql, any).

%% ...`unknown` also when it has another number of values than this: it was misread, or is wrong
-spec of_placeholders(binary(), any | non_neg_integer()) -> #{pos_integer() => [binary() | unknown]} | unknown.
of_placeholders(Sql, _) when byte_size(Sql) > ?LONGEST -> unknown;
of_placeholders(Sql, Values) ->
    try
        #s{highest = Highest} = S = read(0, push(base, undefined, #s{tokens = list_to_tuple(tokens(Sql, []))})),
        case S#s.broken orelse S#s.depth > 1 orelse Highest > ?LONGEST orelse (Values =/= any andalso Values =/= Highest) of
            true -> unknown;
            false -> result(end_of_expression(S))
        end
    catch throw:?MODULE -> unknown
    end.

%% ---------------------------------------------------------------------------------------------
%% Words: {word, <<"UPPER">>, <<"as written">>}, {quoted, Name}, {text, T}, {param, next | N | {named, Name}}, {rest, Sign}

tokens(<<C, R/binary>>, Acc) when C =< $\s -> tokens(R, Acc);
tokens(<<"--", R/binary>>, Acc) -> tokens(after_the(R, <<"\n">>), Acc);
tokens(<<"/*", R/binary>>, Acc) -> tokens(after_the(R, <<"*/">>), Acc);
tokens(<<$', R/binary>>, Acc) -> quoted(R, $', text, Acc);
tokens(<<$", R/binary>>, Acc) -> quoted(R, $", quoted, Acc);
tokens(<<$`, R/binary>>, Acc) -> quoted(R, $`, quoted, Acc);
tokens(<<$[, R/binary>>, Acc) ->
    %% A name in brackets, or an array
    case binary:match(R, [<<"]">>, <<"?">>, <<":">>, <<"'">>, <<",">>], [{scope, {0, min(513, byte_size(R))}}]) of
        {At, 1} when At > 0 ->
            case R of
                <<Name:At/binary, $], Rest/binary>> -> tokens(Rest, [{quoted, Name} | Acc]);
                _ -> tokens(R, [{rest, <<"[">>} | Acc])
            end;
        _ -> tokens(R, [{rest, <<"[">>} | Acc])
    end;
tokens(<<"::", R/binary>>, Acc) -> tokens(R, [{rest, <<"::">>} | Acc]);
tokens(<<"??", R/binary>>, Acc) -> tokens(R, [{rest, <<"??">>} | Acc]);
tokens(<<$?, R/binary>>, Acc) ->
    case digits(R, 0) of
        0 -> tokens(R, [{param, next} | Acc]);
        N -> tokens(from(R, N), [{param, binary_to_integer(binary:part(R, 0, min(N, 9)))} | Acc])
    end;
tokens(<<$$, R/binary>>, Acc) ->
    %% $$ a text $$, $x$ a text $x$, or SQLite's $name
    Tag = name_length(R, 0),
    case R of
        <<Name:Tag/binary, $$, Rest/binary>> ->
            case {binary:match(Rest, <<$$, Name/binary, $$>>), Tag} of
                {{End, L}, _} -> tokens(from(Rest, End + L), [{text, short(binary:part(Rest, 0, End))} | Acc]);
                {nomatch, _} -> throw(?MODULE)
            end;
        _ when Tag > 0 -> tokens(from(R, Tag), [{param, {named, <<$$, (binary:part(R, 0, Tag))/binary>>}} | Acc]);
        _ -> tokens(R, [{rest, <<"$">>} | Acc])
    end;
tokens(<<C, R/binary>>, Acc) when C =:= $:; C =:= $@ ->
    case name_length(R, 0) of
        0 -> tokens(R, [{rest, <<C>>} | Acc]);
        N -> tokens(from(R, N), [{param, {named, <<C, (binary:part(R, 0, N))/binary>>}} | Acc])
    end;
tokens(<<C, _/binary>> = Sql, Acc) when C >= $0, C =< $9 ->
    tokens(from(Sql, number(Sql, 0)), [{rest, <<"0">>} | Acc]);
tokens(<<C, R/binary>> = Sql, Acc) ->
    case word(Sql, 0) of
        0 -> tokens(R, [{rest, <<C>>} | Acc]);
        N -> Word = binary:part(Sql, 0, N), tokens(from(Sql, N), [{word, upper(Word), Word} | Acc])
    end;
tokens(<<>>, Acc) -> lists:reverse(Acc).

from(Text, N) -> binary:part(Text, N, byte_size(Text) - N).

after_the(Text, End) ->
    case binary:match(Text, End) of
        {At, L} -> from(Text, At + L);
        nomatch -> <<>>
    end.

%% ('' in a text and "" in a name are the quote itself)
quoted(Text, Quote, Kind, Acc) -> quoted(Text, Quote, Kind, Acc, 0).

quoted(Text, Quote, Kind, Acc, From) ->
    case binary:match(Text, <<Quote>>, [{scope, {From, byte_size(Text) - From}}]) of
        nomatch -> throw(?MODULE);
        {At, 1} ->
            case Text of
                <<_:At/binary, Quote, Quote, _/binary>> -> quoted(Text, Quote, Kind, Acc, At + 2);
                <<Said:At/binary, Quote, Rest/binary>> when Kind =:= text -> tokens(Rest, [{text, short(Said)} | Acc]);
                <<Said:At/binary, Quote, Rest/binary>> -> tokens(Rest, [{quoted, binary:replace(Said, <<Quote, Quote>>, <<Quote>>, [global])} | Acc])
            end
    end.

short(Text) when byte_size(Text) =< ?LONGEST_NAME -> Text;
short(_) -> <<>>.

digits(Text, N) ->
    case Text of <<_:N/binary, C, _/binary>> when C >= $0, C =< $9 -> digits(Text, N + 1); _ -> N end.

number(Text, N) ->
    case Text of
        <<_:N/binary, C, _/binary>> when C >= $a, C =< $z; C >= $A, C =< $Z; C >= $0, C =< $9; C =:= $_; C =:= $. -> number(Text, N + 1);
        _ -> N
    end.

word(Text, N) ->
    case Text of
        <<_:N/binary, C, _/binary>> when C >= $a, C =< $z; C >= $A, C =< $Z; C =:= $_; C >= 128 -> word(Text, N + 1);
        <<_:N/binary, C, _/binary>> when N > 0, (C =:= $$ orelse C =:= $# orelse C >= $0 andalso C =< $9) -> word(Text, N + 1);
        _ -> N
    end.

name_length(Text, N) ->
    case Text of
        <<_:N/binary, C, _/binary>> when C >= $a, C =< $z; C >= $A, C =< $Z; C >= $0, C =< $9; C =:= $_; C >= 128 -> name_length(Text, N + 1);
        _ -> N
    end.

upper(Word) -> << <<(if C >= $a, C =< $z -> C - 32; true -> C end)>> || <<C>> <= Word >>.

%% ---------------------------------------------------------------------------------------------
%% Words that aren't columns. Those with a value begin another expression: `any` anywhere; `query` only as a part of a
%% query, not in EXTRACT(YEAR FROM token); `tables` as that, and what follows is where the rows come from.

does(W) when W =:= <<"AND">>; W =:= <<"OR">>; W =:= <<"WHERE">>; W =:= <<"ON">>; W =:= <<"HAVING">>; W =:= <<"SELECT">>; W =:= <<"LIMIT">>;
             W =:= <<"OFFSET">>; W =:= <<"FETCH">>; W =:= <<"ORDER">>; W =:= <<"GROUP">>; W =:= <<"PARTITION">>; W =:= <<"RETURNING">>;
             W =:= <<"UNION">>; W =:= <<"INTERSECT">>; W =:= <<"EXCEPT">>; W =:= <<"MINUS">>; W =:= <<"UPDATE">>; W =:= <<"DELETE">>;
             W =:= <<"VALUES">>; W =:= <<"WHEN">>; W =:= <<"THEN">>; W =:= <<"ELSE">> -> any;
does(W) when W =:= <<"SET">>; W =:= <<"WINDOW">> -> query;
does(W) when W =:= <<"FROM">>; W =:= <<"JOIN">>; W =:= <<"USING">>; W =:= <<"WITH">> -> tables;
does(W) when W =:= <<"LIKE">>; W =:= <<"ILIKE">>; W =:= <<"IN">>; W =:= <<"BETWEEN">>; W =:= <<"IS">>; W =:= <<"REGEXP">>; W =:= <<"RLIKE">>;
             W =:= <<"GLOB">>; W =:= <<"MATCH">>; W =:= <<"SIMILAR">>; W =:= <<"NOT">>; W =:= <<"NULL">>; W =:= <<"ALL">>; W =:= <<"ANY">>;
             W =:= <<"SOME">>; W =:= <<"DISTINCT">>; W =:= <<"AS">>; W =:= <<"TO">>; W =:= <<"BINARY">>; W =:= <<"TRUE">>; W =:= <<"FALSE">>;
             W =:= <<"DEFAULT">>; W =:= <<"ESCAPE">>; W =:= <<"COLLATE">>; W =:= <<"BY">>; W =:= <<"FOR">>; W =:= <<"ASC">>; W =:= <<"DESC">>;
             W =:= <<"ARRAY">>; W =:= <<"ROW">>; W =:= <<"RECURSIVE">>; W =:= <<"END">> -> nothing;
does(_) -> name.

before_table(W) ->
    lists:member(W, [<<"OR">>, <<"REPLACE">>, <<"IGNORE">>, <<"ROLLBACK">>, <<"ABORT">>, <<"FAIL">>, <<"LOW_PRIORITY">>, <<"HIGH_PRIORITY">>, <<"DELAYED">>, <<"INTO">>]).

at(I, #s{tokens = T}) when I >= 0, I < tuple_size(T) -> element(I + 1, T);
at(_, _) -> none.

%% Whether token I is this word or sign (not in quotes)
is(I, Text, S) ->
    case at(I, S) of
        {word, Text, _} -> true;
        {rest, Text} -> true;
        _ -> false
    end.

%% ---------------------------------------------------------------------------------------------
%% Reading them. Each function that reads gives the last token that it took.

read(I, #s{tokens = T} = S) when I >= tuple_size(T) -> S;
read(I, S) ->
    {Last, S1} = token(I, at(I, S), S),
    read(Last + 1, S1).

token(I, {param, P}, #s{open = [F | Up], numbers = Numbers, named = Named, highest = Highest} = S) ->
    Place = map_size(Numbers),
    N = case P of
        next -> Highest + 1;
        {named, Name} -> maps:get(Name, Named, Highest + 1);
        _ -> P
    end,
    {I, S#s{open = [F#f{places = [Place | F#f.places]} | Up], numbers = Numbers#{Place => N}, highest = max(N, Highest),
            named = case P of {named, Nm} -> Named#{Nm => N}; _ -> Named end}};
token(I, {quoted, Name}, S) -> word(I, upper(Name), Name, name, S);
token(I, {word, Upper, Word}, S) -> word(I, Upper, Word, does(Upper), S);
%% The key of a secret in JSON: data->>'token' = ?, json_set(data, '$.token', ?)
token(I, {text, Text}, S) ->
    {I, case Text =/= <<>> andalso lyn_redact:sensitive(Text) of true -> named(Text, S); false -> S end};
token(I, {rest, <<"(">>}, S) -> {I, push('(', undefined, S)};
token(I, {rest, <<"[">>}, S) -> {I, push('[', undefined, S)};
token(I, {rest, <<")">>}, S) -> {I, pop(broken(S#s.depth =:= 1, S))};
token(I, {rest, <<"]">>}, #s{open = [#f{is = '['} | _]} = S) -> {I, pop(S)};
token(I, {rest, <<",">>}, #s{open = [#f{query = true} | _]} = S) ->
    #s{open = [F | Up]} = S1 = end_of_expression(S),
    {I, S1#s{open = [F#f{item = F#f.item + 1} | Up]}};
token(I, {rest, <<";">>}, S) ->
    #s{open = [F | Up]} = S1 = clause(<<>>, broken(S#s.depth > 1, S)),
    {I, S1#s{open = [F#f{into = undefined} | Up]}};
token(I, {rest, <<"*">>}, S) ->
    case lists:any(fun(W) -> is(I - 1, W, S) end, [<<".">>, <<",">>, <<"SELECT">>, <<"DISTINCT">>, <<"ALL">>]) of
        true ->
            %% (SELECT * FROM t) = ?, and SELECT u.*, ?: how many columns come before it isn't known
            #s{open = [F | Up]} = S1 = named(unknown, S),
            {I, S1#s{open = [F#f{list = case F#f.list of undefined -> undefined; _ -> #{} end} | Up]}};
        false -> {I, S}
    end;
token(I, _, S) -> {I, S}.

broken(Is, #s{broken = Was} = S) -> S#s{broken = Was orelse Is}.

named(Name, S) -> named(Name, 0, S).
named(Name, Bracket, #s{open = [F | Up]} = S) -> S#s{open = [F#f{names = add(Name, Bracket, F#f.names)} | Up]}.

%% (the third is what a word does, and `name` for one in quotes; at(I) tells them apart)
word(I, W, Given, Does, #s{open = [F | Up]} = S) ->
    Quoted = element(1, at(I, S)) =:= quoted,
    case W of
        _ when not Quoted, W =:= <<"INSERT">>; not Quoted, W =:= <<"REPLACE">> -> insert(I, S);
        <<"VALUES">> when not Quoted ->
            case is(I + 1, <<"(">>, S) orelse is(I + 1, <<"ROW">>, S) of
                true -> values(I, S);
                false -> {I, clause(W, S)}
            end;
        <<"CASE">> when not Quoted ->
            #s{open = [C | Up1]} = S1 = push('CASE', undefined, S),
            %% CASE a WHEN ...: what a is compared with is one expression with it
            {I, S1#s{open = [C#f{kept = case is(I + 1, <<"WHEN">>, S) of true -> undefined; false -> none end} | Up1]}};
        <<"END">> when not Quoted, F#f.is =:= 'CASE' -> {I, pop(S)};
        _ when Does =:= name; Does =:= nothing ->
            S1 = S#s{open = [F#f{between = F#f.between orelse (Does =:= nothing andalso W =:= <<"BETWEEN">>)} | Up]},
            %% (TABLE t) = ?
            S2 = case not Quoted andalso W =:= <<"TABLE">> andalso is(I - 1, <<"(">>, S) of true -> named(unknown, S1); false -> S1 end,
            {I, case Does of nothing -> S2; name -> column(I, W, Given, S2) end};
        <<"AND">> when F#f.between -> {I, S#s{open = [F#f{between = false} | Up]}}; %% (BETWEEN ? AND ?)
        _ when F#f.is =:= 'CASE', (W =:= <<"WHEN">> orelse W =:= <<"THEN">> orelse W =:= <<"ELSE">>) -> {I, in_case(W, S)};
        _ when W =:= <<"AND">>; W =:= <<"OR">> -> {I, end_of_expression(S)};
        _ ->
            Distinct = (W =:= <<"FROM">> orelse W =:= <<"ON">>) andalso is(I - 1, <<"DISTINCT">>, S),
            Begins = (Does =:= any orelse F#f.query) andalso not Distinct
                andalso (W =/= <<"WITH">> orelse (F#f.names =:= #{} andalso F#f.places =:= []))
                orelse (W =:= <<"WITH">> andalso F#f.fresh),
            {I, case Begins of true -> clause(W, S); false -> S end}
    end.

%% (a name before a bracket is a function's, one before a dot a table's, one after :: a type's)
column(I, W, Given, #s{open = [F | _], aliases = Aliases} = S) ->
    Call = is(I + 1, <<"(">>, S),
    case Call orelse is(I + 1, <<".">>, S) orelse is(I - 1, <<"::">>, S) of
        false ->
            Named = F#f.query andalso F#f.tables =:= undefined andalso F#f.names =/= #{} andalso is(I - 1, <<"AS">>, S),
            Aliases1 = case Named of
                true -> Aliases#{W => maps:fold(fun(N, _, A) -> add(N, 0, A) end, maps:get(W, Aliases, #{}), F#f.names)};
                false -> Aliases
            end,
            #s{open = [F1 | Up]} = S1 = named(Given, S#s{aliases = Aliases1}),
            S1#s{open = [F1#f{fresh = false} | Up]};
        true ->
            %% set_password(?, ?)
            case Call andalso lyn_redact:sensitive(Given) of true -> named(Given, S); false -> S end
    end.

%% What begins with one of a query's words
clause(W, S0) ->
    #s{open = [F | Up]} = S = end_of_expression(S0),
    Query = F#f.query orelse lists:member(W, [<<"SELECT">>, <<"WITH">>, <<"UPDATE">>, <<"DELETE">>, <<"VALUES">>]),
    broken(F#f.is =:= 'CASE', S#s{open = [F#f{
        query = Query,
        gives = W =:= <<"SELECT">> orelse W =:= <<"VALUES">> orelse not Query,
        list = case W of <<"SELECT">> -> F#f.into; _ -> undefined end,
        item = 0,
        tables = case does(W) of tables -> W; _ -> undefined end,
        fresh = lists:member(W, [<<"UNION">>, <<"INTERSECT">>, <<"EXCEPT">>, <<"MINUS">>])
    } | Up]}).

%% CASE [a] WHEN ... THEN ... ELSE ...: its value is one after THEN or ELSE, the others are only looked at
in_case(W, #s{open = [#f{kept = Kept, gives = Gives} = F | Up]} = S) ->
    #s{open = [F1 | Up1]} = S1 = if
        Kept =:= undefined -> end_of_expression(S);
        W =:= <<"WHEN">>, Kept =/= none ->
            {Names, Places, At} = Kept,
            #s{open = [E | EUp]} = Ended = end_of_expression(S),
            Ended#s{open = [E#f{names = Names, places = Places, at = At, kept = none} | EUp]};
        W =/= <<"WHEN">>, not Gives ->
            S#s{open = [F#f{kept = {F#f.names, F#f.places, F#f.at}, names = #{}, places = [], at = undefined} | Up]};
        W =/= <<"WHEN">> -> end_of_expression(S);
        true -> S
    end,
    S1#s{open = [F1#f{gives = W =/= <<"WHEN">>} | Up1]}.

add(Name0, Bracket, Names) ->
    Name = case is_map_key(Name0, Names) orelse map_size(Names) < ?MOST of true -> Name0; false -> unknown end,
    case Names of
        #{Name := From} when From =/= Bracket -> Names#{Name := -1};
        _ -> Names#{Name => Bracket}
    end.

push(_, _, #s{depth = D}) when D > ?DEEPEST -> throw(?MODULE);
push(Is, List, #s{open = Open, depth = D, brackets = B, count = Count} = S) ->
    New = #f{is = Is, number = B + 1, query = Is =:= base orelse List =/= undefined, list = List, gives = Is =:= '(' orelse Is =:= '[', fresh = Is =:= '('},
    case Open of
        [] -> S#s{open = [New], depth = 1, brackets = B + 1};
        [F | Up] ->
            {At, Count1} = case F#f.at of undefined -> {Count, Count + 1}; Has -> {Has, Count} end,
            Source = case F#f.tables of
                undefined when F#f.query, List =:= undefined -> undefined;
                undefined -> F#f.source;
                Word -> Word
            end,
            Into = case Is =:= '(' andalso F#f.fresh of true -> F#f.into; false -> undefined end,
            S#s{open = [New#f{in = At, source = Source, into = Into}, F#f{at = At} | Up], depth = D + 1, brackets = B + 1, count = Count1}
    end.

pop(#s{depth = 1} = S) -> S;
pop(S0) ->
    #s{open = [F | Up]} = S = end_of_expression(S0),
    #s{open = [#f{given = Given, number = Number}, Next | Rest], depth = D} = S1 = case F#f.kept of
        {Names, Places, At} -> end_of_expression(S#s{open = [F#f{names = Names, places = Places, at = At, gives = false} | Up]});
        _ -> S
    end,
    %% LOWER(token) = ?
    All = maps:fold(fun(Name, _, A) -> add(Name, Number, A) end, Next#f.names, Given),
    S1#s{open = [Next#f{names = All, fresh = false} | Rest], depth = D - 1}.

end_of_expression(#s{open = [F0 | Up]} = S0) ->
    F = case F0#f.gives of
        true -> F0#f{given = maps:fold(fun(Name, _, A) -> add(Name, 0, A) end, F0#f.given, F0#f.names)};
        false -> F0
    end,
    S = case F#f.places =/= [] orelse F#f.at =/= undefined of
        true -> expression(F, S0);
        false -> S0
    end,
    S#s{open = [F#f{names = #{}, places = [], at = undefined, between = false, fresh = false} | Up]}.

expression(#f{names = Names0, tables = Tables, at = At, source = Source, query = Query, list = List, gives = Gives} = F,
           #s{expressions = Expressions, alike = Alike, count = Count, places = Places} = S) ->
    %% FROM unnest(?, ?) AS new (id, t)
    Names1 = case Tables =/= undefined andalso At =/= undefined of true -> Names0#{unknown => 0}; false -> Names0 end,
    %% A value of a query that is one of the tables of another: where that puts it isn't followed. MERGE's USING calls its
    %% values what the table does
    Value = Source =/= undefined andalso Query andalso (List =/= undefined orelse Gives),
    Names2 = case Value andalso (Source =/= <<"USING">> orelse (Names1 =:= #{} andalso List =:= undefined)) of
        true -> Names1#{unknown => 0};
        false -> Names1
    end,
    Names = case List of
        undefined -> Names2;
        {later, L} -> Names2#{{later, L, F#f.item} => 0};
        _ -> Names2#{maps:get(F#f.item, List, unknown) => 0}
    end,
    In = case Source =/= undefined andalso Query andalso not Value of true -> undefined; false -> F#f.in end,
    Bracket = case F#f.given =:= #{} andalso F#f.is =/= 'CASE' of true -> 0; false -> F#f.number end,
    Expression = {Names, In, Bracket, case Value of true -> brackets; false -> all end},
    {Where, S1} = case {At, Alike} of
        {undefined, #{Expression := Same}} -> {Same, S};
        {undefined, _} -> {Count, S#s{expressions = Expressions#{Count => Expression}, alike = Alike#{Expression => Count}, count = Count + 1}};
        _ -> {At, S#s{expressions = Expressions#{At => Expression}}}
    end,
    S1#s{places = lists:foldl(fun(P, A) -> A#{P => Where} end, Places, F#f.places)}.

%% INSERT [OR ...|IGNORE] INTO table [AS alias] [(columns)], then VALUES (...), (...), or SELECT ..., or SET column = ...
insert(At, S) ->
    case is(At + 1, <<"(">>, S) of
        %% Either MERGE's INSERT (columns) VALUES (...), or the function INSERT(...) or REPLACE(...)
        true ->
            case names(At + 1, S) of
                {Columns, I} -> case is(I, <<"VALUES">>, S) of true -> rows(I + 1, Columns, S); false -> {At, S} end;
                none -> {At, S}
            end;
        false ->
            I1 = after_table(1 + skip_while(At + 1, fun({word, W, _}) -> before_table(W); (_) -> false end, S), S),
            I2 = case is(I1, <<"AS">>, S) of true -> I1 + 2; false -> I1 end,
            {Columns, I3} = case names(I2, S) of none -> {#{}, I2}; Found -> Found end,
            %% (WITH x AS (INSERT ...): the values are stored, whatever x is used for)
            #s{open = [F | Up]} = S,
            S1 = S#s{open = [F#f{query = true, source = undefined, in = undefined} | Up]},
            %% What may come first: OUTPUT (SQL Server), OVERRIDING ... VALUE (PostgreSQL)
            I = before_values(I3, S),
            case is(I, <<"VALUES">>, S) orelse is(I, <<"VALUE">>, S) of
                true -> rows(I + 1, Columns, S1);
                false ->
                    #s{open = [F2 | Up2]} = S2 = clause(<<>>, S1),
                    {I - 1, S2#s{open = [F2#f{fresh = true, into = Columns} | Up2]}}
            end
    end.

skip_while(I, Fun, S) ->
    case Fun(at(I, S)) of true -> skip_while(I + 1, Fun, S); false -> I end.

%% schema.table
after_table(I, S) -> case is(I, <<".">>, S) of true -> after_table(I + 2, S); false -> I end.

before_values(I, S) ->
    Ends = at(I, S) =:= none orelse is(I + 1, <<"(">>, S)
        orelse lists:any(fun(W) -> is(I, W, S) end, [<<"VALUES">>, <<"SELECT">>, <<"SET">>, <<"WITH">>, <<"(">>]),
    case Ends of true -> I; false -> before_values(I + 1, S) end.

%% Rows of values from token I on: for these columns, or for those that are told later
rows(I, Columns, S) -> next_row(I, Columns, clause(<<"VALUES">>, S)).

next_row(I0, Columns, S) ->
    I = case is(I0, <<"ROW">>, S) of true -> I0 + 1; false -> I0 end,
    case is(I, <<"(">>, S) of
        false -> {I - 1, S};
        true ->
            {End, S1} = row(I + 1, S#s.depth + 1, push('VALUES', Columns, S)),
            S2 = pop(broken(at(End, S1) =:= none, S1)),
            case is(End + 1, <<",">>, S2) of
                true -> next_row(End + 2, Columns, S2);
                false -> {End, S2}
            end
    end.

row(I, Depth, S) ->
    case at(I, S) of
        none -> {I, S};
        {rest, <<")">>} when S#s.depth =:= Depth -> {I, S};
        Token ->
            {Last, S1} = token(I, Token, S),
            row(Last + 1, Depth, S1)
    end.

%% VALUES that aren't an INSERT's: `(VALUES (?, ?)) AS source (id, token)`, and MySQL's VALUES(column)
values(I, #s{open = [#f{into = Into} | _], later = Later} = S) ->
    Column = is(I + 3, <<")">>, S) andalso case at(I + 2, S) of {param, _} -> false; _ -> true end,
    if
        Column -> {I, S};
        Into =/= undefined -> rows(I + 1, Into, S);
        true ->
            Number = map_size(Later),
            {End, S1} = rows(I + 1, {later, Number}, S#s{later = Later#{Number => #{}}}),
            Closed = is(End + 1, <<")">>, S1),
            Names = Closed andalso names(End + 2 + case is(End + 2, <<"AS">>, S1) of true -> 2; false -> 1 end, S1),
            case Names of
                {Columns, After} -> {After - 1, pop(S1#s{later = (S1#s.later)#{Number => Columns}})};
                _ -> {End, S1}
            end
    end.

%% The names in the bracket at I, by position, and what comes after it; `none` when it isn't a list of names
names(I, S) ->
    case is(I, <<"(">>, S) of
        true -> names(I + 1, 0, #{}, S);
        false -> none
    end.

names(I, Item, Names, S) ->
    case at(I, S) of
        none -> {Names, I + 1};
        {rest, <<")">>} -> {Names, I + 1};
        {rest, <<",">>} -> names(I + 1, Item + 1, Names, S);
        {quoted, N} when not is_map_key(Item, Names) -> names(I + 1, Item, Names#{Item => N}, S);
        {word, _, N} when not is_map_key(Item, Names) -> names(I + 1, Item, Names#{Item => N}, S);
        _ -> none
    end.

%% ---------------------------------------------------------------------------------------------
%% What was found

result(#s{expressions = Expressions, numbers = Numbers, places = Places} = S) ->
    %% (what a bracket is in has a lower number, so it is known by then)
    {_, _, Told} = lists:foldl(fun(At, {Around, Seen, Columns}) ->
        {Names, In, Bracket0, Sees} = maps:get(At, Expressions),
        {Outer, Seen1} = case In of
            undefined -> {#{}, Seen};
            _ ->
                {OuterNames, _, _, _} = maps:get(In, Expressions),
                case Seen of
                    #{{In, Bracket0, Sees} := Known} -> {Known, Seen};
                    _ ->
                        Bracket = case lists:member(Bracket0, maps:values(OuterNames)) of true -> Bracket0; false -> 0 end,
                        New = case Seen of
                            #{{In, Bracket, Sees} := Known} -> Known;
                            _ -> around(maps:get(In, Around), OuterNames, Bracket, Sees)
                        end,
                        {New, case Bracket of 0 -> Seen#{{In, 0, Sees} => New}; _ -> Seen#{{In, Bracket, Sees} => New} end}
                end
        end,
        All = maps:merge(Names, Outer),
        {Around#{At => Outer}, Seen1, Columns#{At => told(maps:keys(All), S)}}
    end, {#{}, #{}, #{}}, lists:sort(maps:keys(Expressions))),
    maps:map(fun(_, Columns) -> lists:usort(Columns) end,
        maps:fold(fun(Place, N, Found) ->
            Columns = maps:get(maps:get(Place, Places), Told),
            case Found of
                #{N := Columns} -> Found;
                #{N := Others} -> Found#{N := lists:usort(Columns ++ Others)};
                _ -> Found#{N => Columns}
            end
        end, #{}, Numbers)).

%% The columns that an expression has from those around it: without what they have from its own bracket. In
%% `(a = ? OR token = ?)` the first value isn't the token.
around(Around, Names, Bracket, Sees) ->
    maps:fold(fun(Name, From, A) ->
        case (Bracket =:= 0 orelse From =/= Bracket) andalso (Sees =:= all orelse From =/= 0) of
            true -> add(Name, 0, A);
            false -> A
        end
    end, Around, Names).

%% The names as texts: those that came after the rows in their place, and what another name stands for
told(Names, #s{later = Later, aliases = Aliases}) ->
    Real = [case N of {later, L, Item} -> maps:get(Item, maps:get(L, Later), unknown); _ -> N end || N <- Names],
    case map_size(Aliases) of
        0 -> lists:usort(Real);
        _ -> maps:keys(aliased(Real, maps:from_keys(Real, 0), Aliases))
    end.

aliased([], Told, _) -> Told;
aliased(_, Told, _) when map_size(Told) >= ?MOST, is_map_key(unknown, Told) -> Told;
aliased([unknown | Rest], Told, Aliases) -> aliased(Rest, Told, Aliases);
aliased([Name | Rest], Told, Aliases) ->
    New = [N || N <- maps:keys(maps:get(upper(Name), Aliases, #{})), not is_map_key(N, Told)],
    aliased(Rest ++ New, lists:foldl(fun(N, A) -> add(N, 0, A) end, Told, New), Aliases).

%% ---------------------------------------------------------------------------------------------
%% Tables

%% The tables whose rows a statement reads (FROM, JOIN), or those it changes, in small letters, without their schema
-spec tables(binary(), read | write) -> [binary()].
tables(Sql, How) ->
    Words = case How of
        read -> <<"\\b(?:FROM|JOIN)\\b">>;
        write -> <<"\\b(?:INTO|UPDATE|DELETE|TABLE)\\b">>
    end,
    case re:run(Sql, Words, [caseless, {capture, none}]) of
        nomatch -> [];
        match -> lists:usort([lyn_bytes:lowercase(T) || T <- tables_in(How, try tokens(head(Sql), []) catch throw:?MODULE -> [] end)])
    end.

%% (a long statement is long because of the values in it: the tables come before them)
head(Sql) when byte_size(Sql) =< ?LONGEST -> Sql;
head(Sql) -> hd(binary:split(binary:part(Sql, 0, 4096), <<"'">>)).

tables_in(read, [{word, W, _} | R]) when W =:= <<"FROM">>; W =:= <<"JOIN">> -> listed(R);
tables_in(write, [{word, <<"INTO">>, _} | R]) -> table(write, R);
tables_in(write, [{word, <<"DELETE">>, _}, {word, <<"FROM">>, _} | R]) -> table(write, R);
tables_in(write, [{word, <<"UPDATE">>, _}, {word, <<"OR">>, _}, _ | R]) -> table(write, R);
%% (DO UPDATE SET, ON UPDATE CASCADE, AFTER UPDATE ON t, FOR UPDATE)
tables_in(write, [{word, <<"UPDATE">>, _}, {word, W, _} | R])
    when W =:= <<"SET">>; W =:= <<"CASCADE">>; W =:= <<"RESTRICT">>; W =:= <<"NO">>; W =:= <<"OF">>; W =:= <<"ON">> -> tables_in(write, R);
tables_in(write, [{word, <<"UPDATE">>, _} | R]) -> table(write, R);
tables_in(write, [{word, <<"TABLE">>, _} | R]) ->
    table(write, lists:dropwhile(fun({word, W, _}) -> W =:= <<"IF">> orelse W =:= <<"NOT">> orelse W =:= <<"EXISTS">>; (_) -> false end, R));
tables_in(How, [_ | R]) -> tables_in(How, R);
tables_in(_, []) -> [].

%% schema.table: the last of the names
table(How, [_, {rest, <<".">>} | R]) -> table(How, R);
table(How, [{word, _, T} | R]) -> [T | tables_in(How, R)];
table(How, [{quoted, T} | R]) -> [T | tables_in(How, R)];
table(How, R) -> tables_in(How, R).

%% FROM a AS x, b y, c
listed([_, {rest, <<".">>} | R]) -> listed(R);
listed([Name | R]) when element(1, Name) =:= word; element(1, Name) =:= quoted ->
    T = element(tuple_size(Name), Name),
    case R of
        [{rest, <<",">>} | More] -> [T | listed(More)];
        [{word, <<"AS">>, _}, _, {rest, <<",">>} | More] -> [T | listed(More)];
        [_, {rest, <<",">>} | More] when element(1, hd(R)) =/= rest -> [T | listed(More)];
        _ -> [T | tables_in(read, R)]
    end;
listed(R) -> tables_in(read, R).
