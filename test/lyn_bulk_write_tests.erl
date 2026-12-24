-module(lyn_bulk_write_tests).
-include_lib("eunit/include/eunit.hrl").

%% What an UPDATE or DELETE would leave out is refused: with a limit left out it would change every row that matches
left_out_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    {ok, _} = lyn_db:connect(<<":memory:">>),
    try
        lyn_db:exec_raw(<<"CREATE TABLE a (id INTEGER PRIMARY KEY, kind TEXT, n INTEGER)">>),
        [lyn_query:insert(lyn_query:from(a), #{kind => K, n => 1}) || K <- [<<"x">>, <<"x">>, <<"x">>, <<"y">>]],
        X = lyn_query:where(lyn_query:from(a), kind, <<"x">>),
        Parts = [{limit, fun(Q) -> lyn_query:limit(Q, 1) end}, {offset, fun(Q) -> lyn_query:offset(Q, 1) end},
                 {join, fun(Q) -> lyn_query:join(Q, a, <<"a.id">>, <<"a.id">>) end}, {join, fun(Q) -> lyn_query:left_join(Q, a, <<"a.id">>, <<"a.id">>) end},
                 {group_by, fun(Q) -> lyn_query:group_by(Q, kind) end}, {having, fun(Q) -> lyn_query:having(Q, n, '=', 1) end}],
        [begin
            ?assertError({query_part_left_out, Part, <<_/binary>>}, Write(Add(X))),
            ?assertEqual([1, 1, 1], lyn_query:pluck(X, n))
         end || {Part, Add} <- Parts, Write <- [fun(Q) -> lyn_query:update(Q, #{n => 9}) end, fun lyn_query:delete/1]],
        %% The way the error names, and an order alone
        Ids = lyn_query:pluck(lyn_query:limit(lyn_query:order_by(X, id), 1), id),
        ?assertMatch(#{changes := 1}, lyn_query:delete(lyn_query:where_in(lyn_query:from(a), id, Ids))),
        ?assertMatch(#{changes := 2}, lyn_query:update(lyn_query:order_by(X, id), #{n => 5})),
        ?assertMatch(#{changes := 2}, lyn_query:delete(X)),
        ?assertEqual(1, lyn_query:count(lyn_query:from(a)))
    after lyn_db:close() end.
