-module(lyn_lost_work_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% What an app hands over isn't lost without a word: the writes of a transaction, a job, a task, a queued mail.

with_db(Fun) -> with_db(<<":memory:">>, Fun).
with_db(Path, Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    {ok, _} = lyn_db:connect(Path),
    lyn_db:execute(<<"CREATE TABLE t (n INTEGER)">>),
    try Fun() after
        lyn_db:close(), lyn_state:clear_req(), lyn_state:delete_global(queue_handlers, <<"lost">>)
    end.

with_file(Fun) ->
    Dir = lyn_test:tmp_dir("lost"),
    try with_db(unicode:characters_to_binary(filename:join(Dir, "app.sqlite")), Fun) after file:del_dir_r(Dir) end.

add(N) -> lyn_db:execute(<<"INSERT INTO t VALUES (?)">>, [N]).
all() -> [N || #{<<"n">> := N} <- lyn_db:query(<<"SELECT n FROM t ORDER BY n">>)].

%% The database's program ends, as when the system kills it
kill_database() ->
    #{port := Port} = sys:get_state(lyn_db:connection()),
    {os_pid, OsPid} = erlang:port_info(Port, os_pid),
    _ = os:cmd("kill -9 " ++ integer_to_list(OsPid)),
    ok.

did(What) -> receive What -> true after 0 -> false end.

%% ---------------------------------------------------------------------------------------------
%% Transactions

%% What follows doesn't go to another connection, where it would stay; the app sees its own error
the_program_ends_in_a_transaction_test() ->
    with_file(fun() ->
        Me = self(),
        ?assertError(my_own, lyn_db:transaction(fun() ->
            add(1),
            lyn_db:after_commit(fun() -> Me ! hook end),
            kill_database(),
            ?assertError({sql_error, 10, _, _}, add(2)),
            ?assertError({sql_error, 10, <<"The connection to the database was lost", _/binary>>, _}, add(3)),
            error(my_own)
        end)),
        ?assertEqual([], all()),
        %% ...and the process isn't in a transaction any more
        ?assertEqual(ok, lyn_db:after_commit(fun() -> Me ! at_once end)),
        ?assertEqual({true, false}, {did(at_once), did(hook)}),
        ?assertEqual(done, lyn_db:transaction(fun() -> add(4), done end)),
        ?assertEqual([4], all()),
        %% One that catches the errors doesn't pass for done either
        ?assertError({sql_error, 10, _, <<"COMMIT">>}, lyn_db:transaction(fun() -> add(5), kill_database(), try add(6) catch error:_ -> ok end end)),
        ?assertEqual([4], all()),
        %% Outside a transaction the next statement opens the database again
        kill_database(),
        try all() catch error:_ -> [] end,
        ?assertEqual([4], all())
    end).

%% A part that is taken back: neither its writes nor its hooks happen, the rest does
parts_test() ->
    with_db(fun() ->
        Me = self(),
        lyn_db:transaction(fun() ->
            add(1),
            lyn_db:after_commit(fun() -> Me ! outer end),
            ?assertError(no, lyn_db:transaction(fun() -> add(2), lyn_db:after_commit(fun() -> Me ! inner end), error(no) end)),
            lyn_db:transaction(fun() -> add(3), lyn_db:after_commit(fun() -> Me ! kept end) end),
            ?assertNot(did(outer))
        end),
        ?assertEqual({[1, 3], true, false, true}, {all(), did(outer), did(inner), did(kept)})
    end).

%% Two connections: what is to happen after a commit waits for the transaction it belongs to
hooks_of_two_connections_test() ->
    with_db(fun() ->
        Me = self(),
        {ok, _} = lyn_db:connect(lost_other, <<":memory:">>),
        try
            lyn_db:exec_raw(lost_other, <<"CREATE TABLE o (n INTEGER)">>),
            ?assertError(no, lyn_db:transaction(lost_other, fun() ->
                lyn_db:after_commit(fun() -> Me ! never end),
                lyn_db:after_commit(default, fun() -> Me ! default_now end),
                ?assert(did(default_now)),
                error(no)
            end)),
            ?assertNot(did(never)),
            lyn_db:transaction(fun() ->
                lyn_db:transaction(lost_other, fun() -> lyn_db:after_commit(fun() -> Me ! inner end) end),
                ?assert(did(inner)),
                lyn_db:after_commit(fun() -> Me ! outer end),
                ?assertNot(did(outer))
            end),
            ?assert(did(outer)),
            %% A write tells who follows the table when it is there to be read, not before
            lyn_live:subscribe(self(), [<<"table:o">>]),
            lyn_db:transaction(lost_other, fun() ->
                lyn_db:execute(lost_other, <<"INSERT INTO \"main\".\"O\" VALUES (1)">>, []),
                ?assertEqual(none, receive M -> M after 50 -> none end)
            end),
            ?assertNotEqual(none, receive M2 -> M2 after 2000 -> none end)
        after lyn_db:close(lost_other) end
    end).

%% BEGIN in SQL: others wait, and it ends with what began it
begun_in_sql_test_() -> {timeout, 60, fun() ->
    with_db(fun() ->
        lyn_db:execute(<<"BEGIN">>), add(1),
        ?assertEqual([default], lyn_db:left_open()),
        ?assertEqual([], lyn_db:left_open()),
        ?assertEqual([], all()),
        %% ...one that is ended is nobody's concern, nor are the words in a text
        lyn_db:exec_raw(<<"BEGIN; INSERT INTO t VALUES (2); COMMIT">>),
        lyn_db:query(<<"SELECT 'begin'">>),
        lyn_db:query(<<"SAVEPOINT a">>), add(3), lyn_db:query(<<"RELEASE a">>),
        ?assertEqual({[], [2, 3]}, {lyn_db:left_open(), all()}),
        %% Another process waits for its end, and the end of the process is one
        Me = self(),
        {Pid, Ref} = spawn_monitor(fun() -> lyn_db:execute(<<"BEGIN">>), add(9), Me ! begun, receive go -> ok end end),
        receive begun -> ok end,
        {_, Ref2} = spawn_monitor(fun() -> add(4), exit(wrote) end),
        ?assertEqual(waits, receive {'DOWN', Ref2, _, _, _} -> wrote after 200 -> waits end),
        Pid ! go,
        receive {'DOWN', Ref, _, _, _} -> ok end,
        ?assertEqual(wrote, receive {'DOWN', Ref2, _, _, Why} -> Why after 5000 -> waits end),
        ?assertEqual([2, 3, 4], all())
    end)
end}.

%% A task, a job, a statement of Studio's SQL Runner and a request that leave one open: the work of others stays
left_open_test() ->
    with_db(fun() ->
        Saved = lyn_schedule:tasks(),
        lyn_schedule:clear(),
        try
            lyn_schedule:register(<<"open">>, <<"* * * * *">>, fun() -> lyn_db:execute(<<"BEGIN">>), add(1) end),
            lyn_schedule:register(<<"next">>, <<"* * * * *">>, fun() -> add(2) end),
            ?assertMatch([{error, <<"open">>, {error, {sql_error, _, <<"A transaction was begun", _/binary>>, _}}}, {ok, <<"next">>}], lyn_schedule:run_due()),
            ?assertMatch({failed, _, <<"A transaction was begun", _/binary>>}, lyn_schedule:run_now(<<"open">>))
        after
            lyn_schedule:clear(),
            [lyn_state:put_global(schedule_tasks, N, T) || #{name := N} = T <- Saved]
        end,
        lyn_queue:register_handler(lost, fun(#{<<"fail">> := Fail}) -> lyn_db:execute(<<"BEGIN">>), add(3), Fail andalso error(first), ok end),
        [begin
             Id = lyn_queue:enqueue(lost, #{fail => Fail}, #{max_attempts => 1}),
             ?assertMatch({failed, Id, _}, lyn_queue:run_next()),
             #{<<"last_error">> := Why, <<"status">> := <<"failed">>} = lyn_queue:status(Id),
             ?assertMatch({_, _}, binary:match(Why, Says))
         end || {Fail, Says} <- [{false, <<"never ended">>}, {true, <<"first">>}]],
        ?assertEqual([2], all())
    end).

left_open_by_a_visitor_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    Dir = lyn_test:tmp_dir("lost_app"),
    [begin P = filename:join(Dir, F), ok = filelib:ensure_dir(P), ok = file:write_file(P, T) end || {F, T} <- [
        {"lyn.json", <<"{\"database\": \"app.sqlite\"}">>},
        {"ui/routes.lyne", <<"-module(lost_routes).\n-route({get, \"/open\"}).\nopen(_) -> lyn_db:execute(<<\"BEGIN\">>), lyn_db:execute(<<\"INSERT INTO t VALUES (1)\">>), lyn_response:json(#{}).\n">>}]],
    lyn_state:clear_req(),
    lyn_db:close(),
    try
        C = lyn_test:new(Dir),
        lyn_db:execute(<<"CREATE TABLE t (n INTEGER)">>),
        ?assertMatch(#{status := 200}, lyn_test:get(C, <<"/open">>)),
        add(2),
        ?assertEqual([2], all()),
        Run = fun(Sql, Write) ->
            #{status := S, body := B} = lyn_test:post_json(C, <<"/_lyn/studio/api/db/query">>, #{<<"sql">> => Sql, <<"allowWrite">> => Write},
                                                        #{headers => #{<<"x-lyn-studio">> => <<"1">>}}),
            {S, maps:get(<<"error">>, lyn_json:decode(B), none)}
        end,
        ?assertMatch({_, <<"A transaction was begun", _/binary>>}, Run(<<"begin">>, true)),
        add(3),
        ?assertEqual([2, 3], all())
    after
        lyn_db:close(), lyn_state:clear_req(), file:del_dir_r(Dir)
    end.

%% ---------------------------------------------------------------------------------------------
%% Mail

message() -> #{to => <<"ann@x.example">>, subject => <<"Hi">>, text => <<"Hello">>}.

smtp(Port) -> #{<<"driver">> => <<"smtp">>, <<"host">> => <<"127.0.0.1">>, <<"port">> => Port, <<"tls">> => <<"none">>}.

with_mail(Mail, Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    Dir = lyn_test:tmp_dir("lost_mail"),
    ok = filelib:ensure_path(Dir),
    ok = file:write_file(filename:join(Dir, "lyn.json"), lyn_json:encode(#{<<"mail">> => Mail, <<"database">> => <<"app.sqlite">>})),
    lyn_state:clear_req(),
    lyn_db:close(),
    try
        _ = lyn_test:new(Dir),
        Fun()
    after lyn_db:close(), lyn_state:clear_req(), file:del_dir_r(Dir) end.

%% The mail server is down: the job failed, and is tried again; by a program that never called queue/1 too
queued_mail_is_tried_again_test() ->
    lyn_state:delete_global(queue_handlers, <<"lyn:mail">>),
    with_mail(smtp(1), fun() ->
        Id = lyn_mail:queue(message()),
        lyn_state:delete_global(queue_handlers, <<"lyn:mail">>),
        lyn_live:subscribe(self(), [<<"job:", (integer_to_binary(Id))/binary>>]),
        ?assertMatch({retrying, Id, <<"error:{mail_not_sent,", _/binary>>}, lyn_queue:run_next()),
        ?assertMatch(#{<<"status">> := <<"pending">>, <<"attempts">> := 1}, lyn_queue:status(Id)),
        lyn_mail:fake(),
        try
            lyn_db:execute(<<"UPDATE lyn_jobs SET available_at = 0">>),
            ?assertEqual({ok, Id, {ok, fake}}, lyn_queue:run_next()),
            %% (the sender is the one of the program that sends it)
            ?assertMatch([#{<<"to">> := <<"ann@x.example">>, <<"from">> := <<"noreply@localhost">>}], lyn_mail:sent()),
            _ = lyn_mail:queue((message())#{from => "me@x.example", to => ["a@x.example", <<"b@x.example">>], headers => #{<<"X-Tag">> => "one"}}),
            ?assertMatch({ok, _, _}, lyn_queue:run_next()),
            ?assertMatch(#{<<"to">> := [<<"a@x.example">>, <<"b@x.example">>], <<"from">> := <<"me@x.example">>, <<"headers">> := #{<<"X-Tag">> := <<"one">>}}, lists:last(lyn_mail:sent())),
            ok = lyn_mail:assert_sent("b@x.example"),
            ?assertError(mail_not_sent, lyn_mail:assert_sent(<<"c@x.example">>))
        after lyn_mail:unfake() end
    end).

%% Who follows a job learns that it failed, not why
a_failed_job_tells_no_secret_test() ->
    with_db(fun() ->
        lyn_queue:register_handler(lost, fun(_) -> error({connect, <<"redis://app:S3cret@db">>}) end),
        Id = lyn_queue:enqueue(lost, #{}, #{max_attempts => 1}),
        lyn_live:subscribe(self(), [<<"job:", (integer_to_binary(Id))/binary>>]),
        {failed, Id, _} = lyn_queue:run_next(),
        All = fun All() -> receive M -> [M | All()] after 200 -> [] end end,
        Event = unicode:characters_to_binary(io_lib:format("~0tp", [All()])),
        ?assertMatch({{_, _}, nomatch}, {binary:match(Event, <<"The job failed">>), binary:match(Event, <<"S3cret">>)})
    end).

%% A mail server that keeps what it is told
mail_server() ->
    Me = self(),
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}, {packet, line}]),
    {ok, Port} = inet:port(L),
    spawn_link(fun() -> {ok, S} = gen_tcp:accept(L), gen_tcp:send(S, <<"220 test\r\n">>), Me ! {mail, told(S, [])} end),
    Port.

told(S, Lines) ->
    case gen_tcp:recv(S, 0, 5000) of
        {ok, <<"DATA\r\n">>} -> gen_tcp:send(S, <<"354 go\r\n">>), told(S, Lines);
        {ok, <<"QUIT\r\n">>} -> gen_tcp:send(S, <<"221 bye\r\n">>), iolist_to_binary(lists:reverse(Lines));
        {ok, Line} ->
            %% (within the message nothing is answered until its end)
            Inside = lists:any(fun(<<"From:", _/binary>>) -> true; (_) -> false end, [Line | Lines]) andalso Line =/= <<".\r\n">>,
            Inside orelse gen_tcp:send(S, <<"250 ok\r\n">>),
            told(S, [Line | Lines]);
        {error, _} -> iolist_to_binary(lists:reverse(Lines))
    end.

sent(Message) ->
    Port = mail_server(),
    ?assertEqual({ok, sent}, lyn_mail:send(Message, smtp(Port))),
    receive {mail, Text} -> Text after 5000 -> none end.

%% Everything in a message is sent, or it is refused: copies, the address for answers, headers, both bodies
whole_mail_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    Text = sent(#{to => [<<"Ann <a@x.example>">>, <<"b@x.example">>], cc => <<"c@x.example">>, bcc => ["d@x.example"], reply_to => <<"Desk <e@x.example>">>,
                  subject => <<"Hi">>, text => <<"plain">>, html => <<"<b>rich</b>">>, headers => #{<<"X-Tag">> => <<"one">>, 'X-Name' => <<"č"/utf8>>}}),
    ?assertEqual([<<"a">>, <<"b">>, <<"c">>, <<"d">>], [A || [A] <- element(2, re:run(Text, <<"RCPT TO:<(.)@x.example>">>, [global, {capture, [1], binary}]))]),
    [?assertMatch({_, _}, binary:match(Text, Part), Part) || Part <- [
        <<"\r\nTo: Ann <a@x.example>,\r\n <b@x.example>\r\n">>, <<"\r\nCc: <c@x.example>\r\n">>, <<"\r\nReply-To: Desk <e@x.example>\r\n">>,
        <<"\r\nX-Tag: one\r\n">>, <<"\r\nX-Name: =?UTF-8?B?xI0=?=\r\n">>, <<"\r\nContent-Type: multipart/alternative; boundary=\"lyn-">>,
        <<"Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\ncGxhaW4=\r\n--lyn-">>,
        <<"Content-Type: text/html; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\nPGI+cmljaDwvYj4=\r\n--lyn-">>]],
    ?assertEqual(nomatch, re:run(Text, <<"^Bcc|d@x.example.*^From"/utf8>>, [multiline, {capture, none}])),
    One = sent(message()),
    ?assertMatch({nomatch, {_, _}}, {binary:match(One, <<"multipart">>), binary:match(One, <<"SGVsbG8=">>)}),
    %% What can't be sent isn't sent without it
    Off = smtp(1),
    [?assertEqual({error, Why}, lyn_mail:send(maps:merge(message(), M), Conf)) || {M, Why, Conf} <- [
        {#{attachments => [#{name => <<"a.pdf">>}]}, {not_supported, attachments}, #{}},
        {#{<<"attachments">> => [1]}, {not_supported, attachments}, Off}, {#{headers => [{a, b}]}, {not_supported, headers}, #{}},
        {#{cc => [<<"no address">>]}, {invalid_mail_address, <<"no address">>}, Off}, {#{to => <<>>}, {invalid_mail_address, <<>>}, Off},
        {#{headers => #{<<"Bcc">> => <<"x@x.example">>}}, {invalid_mail_header, <<"Bcc">>}, Off},
        {#{headers => #{<<"X-A\r\nBcc">> => <<"x">>}}, {invalid_mail_header, <<"X-A\r\nBcc">>}, Off},
        {#{headers => #{<<"X-A">> => <<"x\r\nBcc: y">>}}, {invalid_mail_header, <<"x\r\nBcc: y">>}, Off}]],
    ?assertEqual({ok, logged}, lyn_mail:send((message())#{attachments => []}, #{})).

%% The same through a service's address
whole_mail_by_http_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    Me = self(),
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(L),
    spawn_link(fun() -> {ok, S} = gen_tcp:accept(L), Me ! {body, body(S, <<>>)}, gen_tcp:send(S, <<"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n">>), gen_tcp:close(S) end),
    Url = <<"http://127.0.0.1:", (integer_to_binary(Port))/binary, "/emails">>,
    ?assertEqual({ok, sent}, lyn_mail:send((message())#{cc => [<<"c@x.example">>], bcc => <<"d@x.example">>, reply_to => <<"e@x.example">>, headers => #{<<"X-Tag">> => <<"1">>}},
                                           #{<<"driver">> => <<"http">>, <<"url">> => Url, <<"api_key">> => <<"k">>})),
    ?assertMatch(#{<<"to">> := [<<"ann@x.example">>], <<"cc">> := [<<"c@x.example">>], <<"bcc">> := [<<"d@x.example">>], <<"reply_to">> := [<<"e@x.example">>],
                   <<"headers">> := #{<<"X-Tag">> := <<"1">>}, <<"text">> := <<"Hello">>}, receive {body, B} -> lyn_json:decode(B) after 5000 -> none end).

body(S, Acc) ->
    case re:run(Acc, <<"content-length: (\\d+).*?\r\n\r\n(.*)$">>, [caseless, dotall, {capture, [1, 2], binary}]) of
        {match, [N, B]} -> case byte_size(B) >= binary_to_integer(N) of true -> B; false -> more(S, Acc) end;
        nomatch -> more(S, Acc)
    end.
more(S, Acc) -> {ok, More} = gen_tcp:recv(S, 0, 5000), body(S, <<Acc/binary, More/binary>>).
