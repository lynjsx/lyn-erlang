-module(lyn_sql_columns).

%% Tells which columns the placeholders of a statement belong to: those that a value is stored in or compared with. The
%% profiler hides the values of the sensitive ones (lyn_redact). It reads the statement's words, not its grammar: where it
%% can't tell, it says so (`unknown`), and the value is hidden when it is a text.

-export([of_placeholders/1]).

%% Longer statements aren't read (a request mustn't wait for its profile), nor those with more brackets in one another
-define(LONGEST, 200000).
-define(DEEPEST, 500).

%% An open bracket (or CASE), and the expression in it that is read just now
-record(f, {
    is = paren :: paren | bracket | 'case' | function | base,
    %% What its values belong to whatever is said in it: `unknown`, or names
    outer = [] :: [binary() | unknown],
    %% The columns of a row of values, by position
    list :: undefined | unknown | [[binary()]],
    item = 0 :: non_neg_integer(),
    %% The names of this expression, those it is compared with, and the placeholders that none came before (`? = token`)
    names = [] :: [binary()],
    column = [] :: [binary() | unknown],
    waiting = [] :: [pos_integer()],
    between = false :: boolean(),
    %% The names of the items before: `(a, token) IN ((?, ?))`, and what such a bracket was
    items = [] :: [[binary()]],
    tuple :: undefined | [[binary()]]
}).
-record(s, {
    stack :: [#f{}],
    depth = 1 :: pos_integer(),
    %% The columns of the INSERT that is open, and how deep it stands
    into :: undefined | {unknown | [[binary()]], pos_integer()},
    last = 0 :: non_neg_integer(),
    named = #{} :: #{binary() => pos_integer()},
    found = #{} :: #{pos_integer() => [binary() | unknown]}
}).

%% #{number of a placeholder => its columns}; `unknown` for a statement that isn't read
-spec of_placeholders(binary()) -> #{pos_integer() => [binary() | unknown]} | unknown.
of_placeholders(Sql) when byte_size(Sql) > ?LONGEST -> unknown;
of_placeholders(Sql) ->
    try read(tokens(Sql), none, #s{stack = [#f{is = base}]}) of
        #s{found = Found} -> Found
    catch throw:?MODULE -> unknown
    end.

%% ---------------------------------------------------------------------------------------------
%% Words: {word, <<"UPPER">>, <<"as written">>}, {name, N} in quotes, {text, T}, {param, next | N | {named, N}}, compare,
%% and one sign: $( $) $[ $] $, $. other

tokens(<<C, R/binary>>) when C =< $\s -> tokens(R);
tokens(<<"--", R/binary>>) -> tokens(after_the(R, <<"\n">>));
tokens(<<"/*", R/binary>>) -> tokens(after_the(R, <<"*/">>));
tokens(<<$', R/binary>>) -> quoted(R, $', text);
tokens(<<$", R/binary>>) -> quoted(R, $", name);
tokens(<<$`, R/binary>>) -> quoted(R, $`, name);
tokens(<<$[, R/binary>>) ->
    %% A name in brackets, or an array
    case binary:match(R, <<"]">>, [{scope, {0, min(512, byte_size(R))}}]) of
        {At, 1} when At > 0 ->
            Name = binary:part(R, 0, At),
            case binary:match(Name, [<<"?">>, <<":">>, <<"'">>, <<",">>, <<"@">>, <<"$">>]) of
                nomatch -> [{name, Name} | tokens(binary:part(R, At + 1, byte_size(R) - At - 1))];
                _ -> [$[ | tokens(R)]
            end;
        _ -> [$[ | tokens(R)]
    end;
tokens(<<"::", R/binary>>) -> [other | tokens(R)];
tokens(<<$?, R/binary>>) ->
    case digits(R, 0) of
        0 -> [{param, next} | tokens(R)];
        N -> [{param, binary_to_integer(binary:part(R, 0, min(N, 9)))} | tokens(binary:part(R, N, byte_size(R) - N))]
    end;
tokens(<<C, R/binary>>) when C =:= $:; C =:= $@; C =:= $$ ->
    case word(R, 0) of
        0 -> [other | tokens(R)];
        N -> [{param, {named, <<C, (binary:part(R, 0, N))/binary>>}} | tokens(binary:part(R, N, byte_size(R) - N))]
    end;
tokens(<<"->>", R/binary>>) -> [other | tokens(R)];
tokens(<<"->", R/binary>>) -> [other | tokens(R)];
tokens(<<C, R/binary>>) when C =:= $=; C =:= $<; C =:= $>; C =:= $! -> [compare | tokens(R)];
tokens(<<C, R/binary>>) when C =:= $(; C =:= $); C =:= $]; C =:= $,; C =:= $.; C =:= $; -> [C | tokens(R)];
tokens(<<C, R/binary>> = Sql) ->
    case word(Sql, 0) of
        0 -> [other | tokens(R)];
        %% (a number)
        N when C >= $0, C =< $9 -> [other | tokens(binary:part(Sql, N, byte_size(Sql) - N))];
        N -> Word = binary:part(Sql, 0, N), [{word, upper(Word), Word} | tokens(binary:part(Sql, N, byte_size(Sql) - N))]
    end;
tokens(<<>>) -> [].

after_the(Text, End) ->
    case binary:match(Text, End) of
        {At, L} -> binary:part(Text, At + L, byte_size(Text) - At - L);
        nomatch -> <<>>
    end.

%% ('' in a text and "" in a name are the quote itself)
quoted(Text, Quote, Kind) -> quoted(Text, Quote, Kind, 0).

quoted(Text, Quote, Kind, From) ->
    case binary:match(Text, <<Quote>>, [{scope, {From, byte_size(Text) - From}}]) of
        nomatch -> throw(?MODULE);
        {At, 1} ->
            case Text of
                <<_:At/binary, Quote, Quote, _/binary>> -> quoted(Text, Quote, Kind, At + 2);
                <<Said:At/binary, Quote, Rest/binary>> -> [{Kind, binary:replace(Said, <<Quote, Quote>>, <<Quote>>, [global])} | tokens(Rest)]
            end
    end.

digits(Text, N) ->
    case Text of <<_:N/binary, C, _/binary>> when C >= $0, C =< $9 -> digits(Text, N + 1); _ -> N end.

word(Text, N) ->
    case Text of
        <<_:N/binary, C, _/binary>> when C >= $a, C =< $z; C >= $A, C =< $Z; C >= $0, C =< $9; C =:= $_; C >= 128 -> word(Text, N + 1);
        <<_:N/binary, $$, _/binary>> when N > 0 -> word(Text, N + 1);
        _ -> N
    end.

upper(Word) -> << <<(if C >= $a, C =< $z -> C - 32; true -> C end)>> || <<C>> <= Word >>.

%% ---------------------------------------------------------------------------------------------
%% Reading them; `Before` is the word or sign before this one

read([], _, S) -> S;
read([{param, P} | R], _, S) -> read(R, param, placeholder(P, S));
read([compare | R], _, S) -> read(R, compare, compare(S));
read([$( | R], Before, S) -> read(R, $(, push(opened(Before, S), S));
read([$[ | R], _, #s{stack = [F | _]} = S) -> read(R, $[, push(#f{is = bracket, outer = columns(F)}, S));
read([$) | R], _, S) -> read(R, $), pop(close_case(S), $)));
read([$] | R], _, #s{stack = [#f{is = bracket} | _]} = S) -> read(R, $], pop(S, $]));
%% (from one row to the next)
read([$, | R], _, #s{stack = [#f{column = [{row, _}]} | _]} = S) -> read(R, $,, S);
read([$, | R], _, #s{stack = [#f{item = I, names = N, items = Is} = F | Up]} = S) ->
    read(R, $,, S#s{stack = [(cleared(F))#f{item = I + 1, items = [N | Is]} | Up]});
read([$; | R], _, S) -> read(R, $;, S#s{stack = [#f{is = base}], depth = 1, into = undefined});
read([{name, N} | R], _, S) -> read(R, name, named(N, S));
%% (a key of JSON: data->>'token')
read([{text, T} | R], _, S) when byte_size(T) =< 64 -> read(R, text, named(T, S));
read([{word, W, Given} | R], Before, S) -> word(W, Given, R, Before, S);
read([_ | R], _, S) -> read(R, other, S).

%% (not replace(...), the function)
word(W, _, [Next | _] = R, _, S) when Next =/= $(, (W =:= <<"INSERT">> orelse W =:= <<"REPLACE">>) -> insert(R, S);
word(<<"VALUES">>, _, R, _, S) -> values(R, S);
word(<<"VALUE">>, _, [$( | _] = R, _, #s{into = {_, _}} = S) -> values(R, S);
word(<<"SELECT">>, _, R, _, #s{into = {Columns, D}, depth = Depth, stack = [F | Up]} = S) when Depth =:= D ->
    read(R, keyword, S#s{stack = [(cleared(F))#f{list = Columns, item = 0} | Up]});
word(<<"CASE">>, _, R, _, #s{stack = [F | _]} = S) -> read(R, keyword, push(#f{is = 'case', outer = columns(F)}, S));
word(<<"END">>, _, R, _, #s{stack = [#f{is = 'case'} | _]} = S) -> read(R, keyword, pop(S, 'END'));
word(<<"BETWEEN">>, _, R, _, S) ->
    #s{stack = [F | Up]} = S1 = compare(S),
    read(R, keyword, S1#s{stack = [F#f{between = true} | Up]});
word(<<"AND">>, _, R, _, #s{stack = [#f{between = true} = F | Up]} = S) -> read(R, keyword, S#s{stack = [F#f{between = false} | Up]});
word(W, Given, R, _, S) ->
    case does(W) of
        compare -> read(R, compare, compare(S));
        skip -> read(R, keyword, S);
        ends ->
            #s{stack = [F | Up], into = Into} = S,
            %% The rows of an INSERT, or what it selects, end here
            List = case lists:member(W, [<<"FROM">>, <<"WHERE">>, <<"UNION">>, <<"ON">>, <<"RETURNING">>, <<"INTERSECT">>, <<"EXCEPT">>]) of
                true -> undefined;
                false -> F#f.list
            end,
            Into1 = case {W, R} of
                {<<"ON">>, [{word, Next, _} | _]} when Next =:= <<"CONFLICT">>; Next =:= <<"DUPLICATE">> -> undefined;
                {<<"RETURNING">>, _} -> undefined;
                _ -> Into
            end,
            read(R, keyword, S#s{stack = [(cleared(F))#f{list = List} | Up], into = Into1});
        name when hd(R) =:= $( -> read(R, function, S);
        name -> read(R, name, named(Given, S))
    end.

does(W) when W =:= <<"IN">>; W =:= <<"LIKE">>; W =:= <<"ILIKE">>; W =:= <<"GLOB">>; W =:= <<"MATCH">>; W =:= <<"REGEXP">>; W =:= <<"IS">> -> compare;
does(W) when W =:= <<"NOT">>; W =:= <<"AS">>; W =:= <<"NULL">>; W =:= <<"DISTINCT">>; W =:= <<"ALL">>; W =:= <<"ANY">>; W =:= <<"EXISTS">>;
             W =:= <<"ESCAPE">>; W =:= <<"COLLATE">>; W =:= <<"ROW">>; W =:= <<"ARRAY">>; W =:= <<"TRUE">>; W =:= <<"FALSE">>; W =:= <<"INTO">> -> skip;
does(W) ->
    case lists:member(W, [<<"AND">>, <<"OR">>, <<"WHERE">>, <<"SET">>, <<"ON">>, <<"WHEN">>, <<"THEN">>, <<"ELSE">>, <<"HAVING">>, <<"GROUP">>, <<"ORDER">>,
                          <<"BY">>, <<"LIMIT">>, <<"OFFSET">>, <<"FROM">>, <<"JOIN">>, <<"SELECT">>, <<"UNION">>, <<"INTERSECT">>, <<"EXCEPT">>, <<"USING">>,
                          <<"RETURNING">>, <<"DO">>, <<"UPDATE">>, <<"DELETE">>, <<"WITH">>, <<"DEFAULT">>]) of
        true -> ends;
        false -> name
    end.

%% INSERT OR REPLACE INTO schema.table AS t (columns): what follows them is read as a row for these
insert(Tokens, #s{depth = Depth, stack = [F | Up]} = S0) ->
    S = S0#s{stack = [cleared(F) | Up]},
    Table = lists:dropwhile(fun({word, W, _}) -> lists:member(W, [<<"OR">>, <<"REPLACE">>, <<"IGNORE">>, <<"ROLLBACK">>, <<"ABORT">>, <<"FAIL">>, <<"INTO">>]);
                               (_) -> false end, Tokens),
    case renamed(table(Table)) of
        [$( | More] ->
            case names(More, [], []) of
                %% (INSERT INTO t (a, b) (SELECT ...))
                {Columns, [$(, {word, W, _} | _] = After} when W =:= <<"SELECT">>; W =:= <<"WITH">> -> read(After, keyword, S#s{into = {Columns, Depth + 1}});
                {Columns, After} -> read(After, keyword, S#s{into = {Columns, Depth}});
                %% (INSERT INTO t (SELECT ...))
                query -> read([$( | More], keyword, S#s{into = {unknown, Depth + 1}})
            end;
        Rest -> read(Rest, keyword, S#s{into = {unknown, Depth}})
    end.

table([_, $. | R]) -> table(R);
table([_ | R]) -> R;
table([]) -> [].

renamed([{word, <<"AS">>, _}, _ | R]) -> R;
renamed(R) -> R.

names([$) | R], Names, All) -> {lists:reverse([Names | All]), R};
names([$, | R], Names, All) -> names(R, [], [Names | All]);
names([{name, N} | R], Names, All) -> names(R, [N | Names], All);
names([{word, W, _} | _], [], []) when W =:= <<"SELECT">>; W =:= <<"WITH">>; W =:= <<"VALUES">> -> query;
names([{word, _, N} | R], Names, All) -> names(R, [N | Names], All);
names([_ | R], Names, All) -> names(R, Names, All);
names([], _, _) -> {[], []}.

%% The rows after VALUES: each bracket is one. Those that aren't an INSERT's have no names here.
values(Tokens, #s{into = Into, depth = Depth, stack = [F | Up]} = S) ->
    Columns = case Into of {C, D} when D =:= Depth -> C; _ -> unknown end,
    read(Tokens, values, S#s{stack = [(cleared(F))#f{tuple = undefined, list = undefined, column = [{row, Columns}]} | Up]}).

%% A new bracket, by what is before it
opened(function, #s{stack = [F | _]}) -> #f{is = function, outer = columns(F)};
opened(_, #s{stack = [#f{column = [{row, Columns}]} | _]}) -> #f{list = Columns};
opened(_, #s{stack = [#f{column = [{tuple, Names}]} | _]}) -> #f{list = Names, tuple = Names};
%% (one row of several: (a, b) IN ((?, ?), (?, ?)))
opened($(, #s{stack = [#f{tuple = [_ | _] = Names} | _]}) -> #f{list = Names, tuple = Names};
opened($,, #s{stack = [#f{tuple = [_ | _] = Names} | _]}) -> #f{list = Names, tuple = Names};
opened(_, #s{stack = [F | _]}) -> #f{outer = columns(F)}.

push(F, #s{stack = Stack, depth = D} = S) ->
    D < ?DEEPEST orelse throw(?MODULE),
    S#s{stack = [F | Stack], depth = D + 1}.

close_case(#s{stack = [#f{is = 'case'} | _]} = S) -> close_case(pop(S, 'END'));
close_case(S) -> S.

pop(#s{stack = [_]} = S, _) -> S;
pop(#s{stack = [#f{is = Is, names = N, items = Items, waiting = W} | [Up | Rest]], depth = D, into = Into} = S, _) ->
    All = lists:usort(lists:append([N | Items])),
    Up1 = case {Is, Up} of
        %% A row of values is done: the next one is for the same columns
        {_, #f{column = [{row, _}]}} -> Up;
        {_, #f{column = [{tuple, _}]}} -> Up;
        {paren, #f{names = [], column = []}} when Items =/= [] -> Up#f{names = [{tuple, lists:reverse([N | Items])}]};
        _ -> Up#f{names = All ++ Up#f.names, waiting = W ++ Up#f.waiting}
    end,
    Into1 = case Into of {_, At} when At > D - 1 -> undefined; _ -> Into end,
    S#s{stack = [Up1 | Rest], depth = D - 1, into = Into1}.

cleared(F) -> F#f{names = [], column = [], waiting = [], between = false}.

%% What was named so far is what the rest is compared with
compare(#s{stack = [#f{names = []} | _]} = S) -> S;
compare(#s{stack = [#f{names = [{tuple, _} = T | _]} = F | Up]} = S) -> S#s{stack = [F#f{names = [], column = [T]} | Up]};
compare(#s{stack = [#f{names = Names} = F | Up]} = S) -> S#s{stack = [F#f{names = [], column = [N || N <- Names, is_binary(N)]} | Up]}.

named(Name, #s{stack = [#f{names = Names, waiting = W} = F | Up], found = Found} = S) ->
    S#s{stack = [F#f{names = [Name | Names]} | Up],
        found = lists:foldl(fun(N, A) -> maps:update_with(N, fun(L) -> [Name | L] end, A) end, Found, W)}.

%% Everything this place in the statement belongs to
columns(#f{outer = Outer, column = Column, list = List, item = Item}) ->
    Of = case List of
        undefined -> [];
        unknown -> [unknown];
        _ when Item < length(List) -> lists:nth(Item + 1, List);
        _ -> [unknown]
    end,
    Compared = lists:append([case C of {tuple, Names} -> lists:append(Names); {row, _} -> []; _ -> [C] end || C <- Column]),
    lists:usort([C || C <- Of ++ Outer ++ Compared, is_binary(C) orelse C =:= unknown]).

placeholder(P, #s{last = Last, named = Named, stack = [F | Up], found = Found} = S) ->
    N = case P of
        next -> Last + 1;
        {named, Name} -> maps:get(Name, Named, Last + 1);
        _ -> P
    end,
    Columns = columns(F),
    F1 = case Columns of [] -> F#f{waiting = [N | F#f.waiting]}; _ -> F end,
    S#s{stack = [F1 | Up], last = max(N, Last), named = case P of {named, Nm} -> Named#{Nm => N}; _ -> Named end,
        found = maps:update_with(N, fun(L) -> lists:usort(Columns ++ L) end, Columns, Found)}.
