-module(lyn_contract).

%% Compares answers with the `shapes` blocks of the contract every Lyn port shares (test/fixtures/studio-api.shapes):
%% the names of the fields and the types of the values.
%%
%%   {a: string, b?: number|null}   an object with exactly these fields (`?`: may be missing)
%%   {<name>: type}                 fields of any name
%%   [type]                         a list
%%   "text" true null any number string bool, joined by |

-export([load/0, check/3, seen/2, unseen/2]).

load() ->
    {ok, Text} = file:read_file(filename:join([filename:dirname(?FILE), "fixtures", "studio-api.shapes"])),
    %% (what comes before the first heading is a comment)
    [_ | Parts] = re:split(Text, <<"^## ">>, [multiline]),
    lists:foldl(fun(Part, Acc) ->
        [Area, Blocks] = binary:split(Part, <<"\n">>),
        maps:update_with(Area, fun(M) -> maps:merge(M, shapes(tokens(Blocks), #{})) end, shapes(tokens(Blocks), #{}), Acc)
    end, #{}, Parts).

tokens(Text) ->
    case re:run(Text, <<"\"[^\"]*\"|<[a-z]+>|[A-Za-z_][A-Za-z0-9_/]*|[{}\\[\\]:,|?=]">>, [global, {capture, first, binary}]) of
        {match, Ms} -> [T || [T] <- Ms];
        nomatch -> []
    end.

shapes([Name, <<"=">> | Rest], Acc) ->
    {Type, Rest1} = type(Rest),
    shapes(Rest1, Acc#{Name => Type});
shapes([], Acc) -> Acc.

type(Tokens) ->
    {One, Rest} = one(Tokens),
    case Rest of
        [<<"|">> | More] ->
            {Other, Rest1} = type(More),
            {{either, [One | case Other of {either, L} -> L; _ -> [Other] end]}, Rest1};
        _ -> {One, Rest}
    end.

one([<<"{">> | Rest]) -> fields(Rest, []);
one([<<"[">> | Rest]) ->
    {Type, [<<"]">> | Rest1]} = type(Rest),
    {{list, Type}, Rest1};
one([<<"\"", _/binary>> = Text | Rest]) -> {{text, binary:part(Text, 1, byte_size(Text) - 2)}, Rest};
one([Name | Rest]) -> {binary_to_existing_atom(Name), Rest}.

fields([<<"}">> | Rest], Acc) -> {{object, lists:reverse(Acc)}, Rest};
fields([<<",">> | Rest], Acc) -> fields(Rest, Acc);
fields([Name, <<"?">>, <<":">> | Rest], Acc) ->
    {Type, Rest1} = type(Rest),
    fields(Rest1, [{Name, optional, Type} | Acc]);
fields([Name, <<":">> | Rest], Acc) ->
    {Type, Rest1} = type(Rest),
    fields(Rest1, [{Name, required, Type} | Acc]).

%% What is wrong with an answer: [] when nothing is
check(Area, Action, Answer) ->
    problems(maps:get(Action, maps:get(Area, load())), Answer, Action).

problems(string, V, _) when is_binary(V) -> [];
problems(number, V, _) when is_number(V) -> [];
problems(bool, V, _) when is_boolean(V) -> [];
problems(null, null, _) -> [];
problems(true, true, _) -> [];
problems(any, _, _) -> [];
problems({text, T}, T, _) -> [];
problems({list, T}, L, At) when is_list(L) ->
    lists:append([problems(T, V, <<At/binary, "[]">>) || V <- L]);
problems({either, Types}, V, At) ->
    %% (the problems of the type that fits best)
    hd(lists:sort(fun(A, B) -> length(A) =< length(B) end, [problems(T, V, At) || T <- ordered(Types, V)]));
problems({object, Fields}, M, At) when is_map(M) ->
    Open = [T || {<<"<", _/binary>>, _, T} <- Fields],
    Known = [N || {N, _, _} <- Fields],
    lists:append([case {maps:find(N, M), Need} of
                      {{ok, V}, _} -> problems(T, V, <<At/binary, ".", N/binary>>);
                      {error, optional} -> [];
                      {error, required} -> [{missing, <<At/binary, ".", N/binary>>}]
                  end || {N, Need, T} <- Fields, binary:first(N) =/= $<])
    ++ lists:append([case Open of
                         [T | _] -> problems(T, V, <<At/binary, ".", K/binary>>);
                         [] -> [{not_in_the_contract, <<At/binary, ".", K/binary>>}]
                     end || {K, V} <- maps:to_list(M), not lists:member(K, Known)]);
problems(Type, V, At) -> [{wrong_type, At, Type, V}].

%% (first the types that this value could be at all)
ordered(Types, V) ->
    Fits = fun({object, _}) -> is_map(V); ({list, _}) -> is_list(V); (_) -> true end,
    lists:filter(Fits, Types) ++ lists:filter(fun(T) -> not Fits(T) end, Types).

%% The fields that these answers show with a value in them, as "routes.pages[].path"; and those of the contract that none showed
seen(Action, Answers) -> lists:usort(lists:append([paths(A, Action) || A <- Answers])).

paths(M, At) when is_map(M) -> lists:append([[<<At/binary, ".", K/binary>> | paths(V, <<At/binary, ".", K/binary>>)] || {K, V} <- maps:to_list(M), V =/= null]);
paths(L, At) when is_list(L) -> lists:append([paths(V, <<At/binary, "[]">>) || V <- L]);
paths(_, _) -> [].

unseen(Area, Seen) ->
    [P || {Action, Type} <- lists:sort(maps:to_list(maps:get(Area, load()))), P <- lists:usort(declared(Type, Action)), not lists:member(P, Seen)].

declared({object, Fields}, At) ->
    lists:append([[<<At/binary, ".", N/binary>> | declared(T, <<At/binary, ".", N/binary>>)] || {N, _, T} <- Fields, binary:first(N) =/= $<]);
declared({list, T}, At) -> declared(T, <<At/binary, "[]">>);
declared({either, Types}, At) -> lists:append([declared(T, At) || T <- Types]);
declared(_, _) -> [].
