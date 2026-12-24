-module(lyn_lost_work_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

-export([log/2]).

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

%% (the first statement after that may be the one that finds out)
again(Fun) -> try Fun() catch error:{sql_error, 10, _, Sql} when Sql =/= <<"transaction">> -> Fun() end.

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
                ?assertEqual(none, receive {lyn_live_event, _} = M -> M after 50 -> none end)
            end),
            ?assertNotEqual(none, receive {lyn_live_event, _} = M2 -> M2 after 2000 -> none end)
        after lyn_live:unsubscribe(self()), lyn_db:close(lost_other) end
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
        %% One of Lyn's can't begin in it
        lyn_db:execute(<<"BEGIN">>), add(4),
        ?assertError({tx_begin_failed, _}, lyn_db:transaction(fun() -> add(5) end)),
        ?assertEqual({[default], [2, 3]}, {lyn_db:left_open(), all()}),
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

%% ...and when the database's program ends in it, the rest isn't written on its own, until the app has ended it
begun_in_sql_and_lost_test() ->
    with_file(fun() ->
        Lost = fun(Fun) -> ?assertError({sql_error, 10, _, _}, Fun()) end,
        [begin
             lyn_db:exec_raw(<<"BEGIN">>), add(1),
             kill_database(),
             Lost(fun() -> add(2) end), Lost(fun() -> lyn_db:exec_raw(<<"ROLLBACK TO a">>) end), Lost(fun() -> lyn_db:transaction(fun() -> add(3) end) end),
             Lost(fun() -> lyn_db:exec_raw(End) end),
             ?assertEqual({[], []}, {all(), lyn_db:left_open()}),
             %% (the end itself is what finds it gone)
             lyn_db:exec_raw(<<"BEGIN">>), add(1),
             kill_database(),
             Lost(fun() -> lyn_db:exec_raw(End) end),
             ?assertEqual({[], []}, {again(fun all/0), lyn_db:left_open()})
         end || End <- [<<"ROLLBACK">>, <<" commit;">>]],
        %% One that the app never ended counts as left open
        lyn_db:exec_raw(<<"BEGIN">>),
        kill_database(),
        Lost(fun() -> add(4) end),
        ?assertEqual([default], lyn_db:left_open()),
        %% One that was ended before is nobody's concern
        lyn_db:exec_raw(<<"BEGIN">>), add(5), lyn_db:exec_raw(<<"COMMIT">>),
        kill_database(),
        again(fun() -> add(6) end),
        ?assertEqual([5, 6], all())
    end).

%% Another file in the database's place while the server runs: that one is read and written, not the old one, which has no
%% name any more
replaced_file_test() ->
    with_file(fun() ->
        #{path := Path} = sys:get_state(lyn_db:connection()),
        Other = fun(N) ->
            {ok, Pid} = lyn_sqlite_port:start(#{path => <<Path/binary, ".new">>}),
            {ok, _} = lyn_sqlite_port:exec_raw(Pid, [<<"CREATE TABLE t (n INTEGER); INSERT INTO t VALUES (">>, integer_to_binary(N), <<")">>]),
            ok = lyn_sqlite_port:close(Pid)
        end,
        Move = fun() -> ok = file:rename(<<Path/binary, ".new">>, Path) end,
        add(1),
        %% (its log, app.sqlite-wal, is still there: nothing of it gets into the new one)
        Other(100), Move(),
        ?assertEqual([100], all()),
        add(101),
        %% Not in the middle of a transaction: that one is the old file's to its end
        Other(200),
        lyn_db:transaction(fun() -> add(102), Move(), add(103), ?assertEqual([100, 101, 102, 103], all()) end),
        ?assertEqual([200], all()),
        %% ...but a write that waited for its end is in the new one
        Other(250),
        Me = self(),
        lyn_db:transaction(fun() ->
            add(201), Move(),
            _ = spawn_link(fun() -> add(251), Me ! waited end),
            ok = until_waiting(lyn_db:connection(), 200)
        end),
        receive waited -> ok after 5000 -> error(still_waiting) end,
        ?assertEqual([250, 251], all()),
        Other(200), Move(),
        ?assertEqual([200], all()),
        %% A deleted file without another one: the open one goes on
        ok = file:delete(Path),
        add(201),
        ?assertEqual([200, 201], all()),
        %% A damaged one says so, and a good one after it is read without a restart
        ok = file:write_file(Path, binary:copy(<<"no database ">>, 1000)),
        ?assertError({sql_error, 26, _, _}, all()),
        ?assertError({sql_error, 26, _, _}, all()),
        Other(300), Move(),
        ?assertEqual([300], all()),
        %% What can't be opened, such as a folder, is an error too, and no write goes to the old file
        ok = file:delete(Path), ok = file:make_dir(Path),
        ?assertError({sql_error, 14, _, _}, add(301)),
        ?assertError(_, add(302)),
        ok = file:del_dir(Path), Other(400), Move(),
        add(401),
        ?assertEqual([400, 401], all())
    end).

until_waiting(Pid, Tries) when Tries > 0 ->
    case queue:is_empty(maps:get(waiting, sys:get_state(Pid))) of
        true -> timer:sleep(10), until_waiting(Pid, Tries - 1);
        false -> ok
    end.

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
             ?assertMatch(#{<<"last_error">> := <<"The job failed">>, <<"status">> := <<"failed">>}, lyn_queue:status(Id)),
             [#{<<"id">> := Id, <<"error_message">> := Why} | _] = lyn_queue:failed(1),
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
        ?assertMatch({422, <<"This began a transaction", _/binary>>}, Run(<<"begin">>, true)),
        ?assertMatch({500, <<"no such table", _/binary>>}, Run(<<"select * from nix">>, false)),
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
        after lyn_mail:unfake(), lyn_live:unsubscribe(self()) end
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
        lyn_live:unsubscribe(self()),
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

%% ---------------------------------------------------------------------------------------------
%% Starting an app

project(Files, Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    Dir = lyn_test:tmp_dir("lost_start"),
    [begin P = filename:join(Dir, F), ok = filelib:ensure_dir(P), ok = file:write_file(P, T) end || {F, T} <- Files],
    Current = lyn_state:get_global(project, current),
    lyn_state:delete_global(project, current),
    lyn_state:clear_req(),
    lyn_db:close(),
    try Fun(Dir) after
        lyn_db:close(), lyn_state:clear_req(), file:del_dir_r(Dir),
        case Current of undefined -> lyn_state:delete_global(project, current); _ -> lyn_state:put_global(project, current, Current) end
    end.

%% What bootstrap.erl writes before anything is connected is in the database that lyn.json names
bootstrap_uses_the_apps_database_test() ->
    Boot = <<"-module(lost_boot).\n-export([init/1]).\ninit(_) ->\n    lyn_db:execute(<<\"CREATE TABLE IF NOT EXISTS made (n INTEGER)\">>),\n    lyn_db:execute(<<\"INSERT INTO made VALUES (1)\">>).\n">>,
    project([{"lyn.json", <<"{\"database\": \"data/own.sqlite\", \"bootstrap\": \"app/start.erl\"}">>}, {"app/start.erl", Boot}], fun(Dir) ->
        _ = lyn_test:new(Dir),
        ?assert(filelib:is_regular(filename:join([Dir, "data", "own.sqlite"]))),
        lyn_db:close(),
        _ = lyn_test:new(Dir),
        ?assertEqual([#{<<"n">> => 2}], lyn_db:query(<<"SELECT COUNT(*) AS n FROM made">>)),
        ?assertEqual(undefined, lyn_state:get_global(project, starting))
    end).

%% An .env that is there and can't be read: the app would start with other settings
unreadable_env_test() ->
    project([{"lyn.json", <<"{}">>}, {".env/not-a-file", <<>>}], fun(Dir) ->
        try lyn_config:load_file(Dir), ?assert(false)
        catch error:{lyn_config_error, Why} -> ?assertEqual(match, re:run(Why, <<"^can.t read .*/\\.env: ">>, [{capture, none}]))
        end
    end).

%% Which migration failed, and why, without the values of a secret
failing_migration_test() ->
    Files = [{"lyn.json", <<"{\"database\": \"app.sqlite\"}">>},
             {"database/migrations/2026_01_01_000000_good.sql", <<"CREATE TABLE a (n INTEGER);\n-- down\nDROP TABLE gone;">>},
             {"database/migrations/2026_01_02_000000_bad.erl", <<"-module(lost_bad).\n-export([up/0]).\nup() -> lyn_db:execute(<<\"INSERT INTO a VALUES (1)\">>), error(<<\"password=S3cret\">>).\n">>}],
    project(Files, fun(Dir) ->
        _ = lyn_test:new(Dir),
        Mig = filename:join([Dir, "database", "migrations"]),
        Said = fun(F) -> try F(), none catch C:R -> lyn_mask:reason(C, R) end end,
        ?assertEqual(<<"Migration 2026_01_02_000000_bad.erl failed: error:password=••••••••"/utf8>>, Said(fun() -> lyn_migrator:migrate(Mig) end)),
        %% (what ran before it stays, of it nothing does)
        ?assertEqual([], lyn_db:query(<<"SELECT * FROM a">>)),
        ?assertEqual("Migration 2026_01_01_000000_good.sql failed: no such table: gone", unicode:characters_to_list(Said(fun() -> lyn_migrator:rollback(Mig) end))),
        ?assertMatch([#{<<"name">> := <<"2026_01_01_000000_good.sql">>}], lyn_migrator:ran(default)),
        ok = file:write_file(filename:join(Mig, "2026_01_02_000000_bad.erl"), <<"-module(lost_bad).\n-export([up/0]).\nup() -> X.\n">>),
        ?assertEqual("Migration 2026_01_02_000000_bad.erl failed: line 3: variable 'X' is unbound", unicode:characters_to_list(Said(fun() -> lyn_migrator:migrate(Mig) end))),
        %% New ones come after those there are, whichever command made them
        ?assertMatch({match, _}, re:run(lyn_migrator:file_name(Mig, "x"), "^20\\d\\d_\\d\\d_\\d\\d_\\d{6}_x\\.sql$"))
    end).

%% ---------------------------------------------------------------------------------------------
%% A database that can't be read isn't an empty one

%% The Admin Console asks for a sign-in when the app has accounts. While nobody can say, nobody gets in; what needs no
%% accounts goes on
console_stays_closed_test() ->
    Files = fun(Db, Boot) -> [{"lyn.json", lyn_json:encode(#{<<"database">> => Db})}, {"ui/a.lyne", <<"-page(\"/\").\na() -> <p>a</p>.\n">>},
                              {"garbage.sqlite", binary:copy(<<"not a database ">>, 100)}, {"app/bootstrap.erl", Boot}] end,
    None = <<"-module(bootstrap).\n-export([init/1]).\ninit(_) -> ok.\n">>,
    Local = fun(H) -> #{headers => maps:merge(#{<<"host">> => <<"localhost">>, <<"x-lyn-admin">> => <<"1">>, <<"content-type">> => <<"application/json">>}, H)} end,
    Call = fun(C, M, Path, Body) -> lyn_test:dispatch(C, M, <<"/_lyn/admin", Path/binary>>, lyn_json:encode(Body), Local(#{})) end,
    Page = fun(C, Path) -> lyn_test:dispatch(C, <<"GET">>, <<"/_lyn/admin", Path/binary>>, <<>>, #{headers => #{<<"host">> => <<"localhost">>, <<"accept">> => <<"text/html">>}}) end,
    SignIn = #{<<"email">> => <<"ann@x.example">>, <<"password">> => <<"long-enough">>},
    [project(Files(Db, None), fun(Dir) ->
        C = lyn_test:new(Dir),
        [begin
             #{status := S, body := B} = Call(C, M, P, SignIn#{<<"id">> => 1}),
             ?assertEqual({Db, P, 503}, {Db, P, S}),
             #{<<"ok">> := false, <<"error">> := <<"The database can't be reached", _/binary>> = Why} = lyn_json:decode(B),
             ?assertEqual(nomatch, re:run(Why, <<"unable|not a database|sqlite">>))
         end || {M, P} <- [{<<"GET">>, <<"/api/schema">>}, {<<"POST">>, <<"/api/invoke">>}, {<<"GET">>, <<"/api/rbac">>}, {<<"POST">>, <<"/api/login">>}, {<<"POST">>, <<"/api/dev-login">>}]],
        #{status := 403, body := Html} = Page(C, <<>>),
        ?assertMatch({_, _}, binary:match(Html, <<"be reached">>)),
        ?assertEqual(nomatch, re:run(Html, <<"unable to open|not a database">>)),
        ?assertMatch(#{status := 200}, Page(C, <<"/login">>)),
        lyn_admin:configure(#{allowed_hosts => [<<"app.test">>]}),
        ?assertMatch(#{status := 200}, lyn_test:dispatch(C, <<"GET">>, <<"/_lyn/admin/login">>, <<>>, #{headers => #{<<"host">> => <<"app.test">>}})),
        %% Studio says so too, rather than that there are no accounts
        Studio = fun(M, P, Body) -> #{status := S, body := B} = lyn_test:dispatch(C, M, <<"/_lyn/studio/api/", P/binary>>, lyn_json:encode(Body), #{headers => #{<<"x-lyn-studio">> => <<"1">>, <<"content-type">> => <<"application/json">>}}), {S, lyn_json:decode(B)} end,
        ?assertMatch({500, #{<<"error">> := _}}, Studio(<<"GET">>, <<"impersonation">>, #{})),
        ?assertMatch({500, #{<<"error">> := _}}, Studio(<<"POST">>, <<"impersonation/start">>, #{<<"id">> => 1})),
        %% The app's choice to ask for no sign-in, and a password of the console's own
        lyn_admin:configure(#{require_login => false}),
        ?assertMatch(#{status := 200}, Page(C, <<>>)),
        #{status := 200, body := Open} = Call(C, <<"GET">>, <<"/api/schema">>, #{}),
        ?assertMatch(#{<<"loginAvailable">> := false, <<"user">> := null, <<"rbacSummary">> := #{<<"roles">> := 0, <<"groups">> := 0}}, lyn_json:decode(Open)),
        ?assertEqual([503, 503], [maps:get(status, Call(C, <<"POST">>, P, SignIn#{<<"id">> => 1})) || P <- [<<"/api/login">>, <<"/api/dev-login">>]]),
        ?assertMatch(#{status := 500}, Call(C, <<"GET">>, <<"/api/rbac/inspect?userId=1&check=a.b">>, #{})),
        lyn_admin:configure(#{}),
        os:putenv("LYN_ADMIN_PASSWORD", "long-enough-password"),
        try
            ?assertMatch(#{status := 401}, Call(C, <<"GET">>, <<"/api/schema">>, #{})),
            #{status := 200, client := C2} = Call(C, <<"POST">>, <<"/api/login">>, #{<<"email">> => <<"admin">>, <<"password">> => <<"long-enough-password">>}),
            ?assertMatch(#{status := 200}, Call(C2, <<"GET">>, <<"/api/schema">>, #{}))
        after os:unsetenv("LYN_ADMIN_PASSWORD") end
    end) || Db <- [<<"ui/a.lyne/app.sqlite">>, <<"garbage.sqlite">>]],
    %% No database yet, and one without such a table: there are no accounts
    [project(Files(<<"new.sqlite">>, Boot), fun(Dir) ->
        ?assertMatch(#{status := 200}, Page(lyn_test:new(Dir), <<>>))
    end) || Boot <- [None, <<"-module(bootstrap).\n-export([init/1]).\ninit(_) -> lyn_db:execute(<<\"CREATE TABLE a (n INTEGER)\">>).\n">>]],
    %% (SQL knows this table as `users`)
    project(Files(<<"new.sqlite">>, <<"-module(bootstrap).\n-export([init/1]).\ninit(_) -> lyn_db:execute(<<\"CREATE TABLE Users (id INTEGER PRIMARY KEY, role TEXT, password_hash TEXT)\">>).\n">>), fun(Dir) ->
        C = lyn_test:new(Dir),
        ?assertMatch(#{status := 401}, Call(C, <<"GET">>, <<"/api/schema">>, #{})),
        lyn_db:execute(<<"INSERT INTO users VALUES (1, 'admin', NULL)">>),
        ?assertMatch([#{<<"id">> := 1}], lyn_auth:accounts(5)),
        ?assertEqual(undefined, lyn_auth:find_account(null, <<"ann@x.example">>)),
        %% One that goes away while somebody is signed in: they stay signed in, for when it is back
        #{status := 200, client := C2} = Call(C, <<"POST">>, <<"/api/dev-login">>, #{<<"id">> => 1}),
        ?assertMatch(#{status := 200}, Call(C2, <<"GET">>, <<"/api/schema">>, #{})),
        %% (a table without names: each has their number)
        #{status := 200, body := Rbac} = Call(C2, <<"GET">>, <<"/api/rbac">>, #{}),
        ?assertMatch(#{<<"users">> := [#{<<"id">> := <<"1">>, <<"name">> := <<"#1">>}]}, lyn_json:decode(Rbac)),
        lyn_db:close(),
        [begin ok = file:rename(filename:join(Dir, "new.sqlite" ++ E), filename:join(Dir, "kept" ++ E)) end || E <- ["", "-wal", "-shm"], filelib:is_regular(filename:join(Dir, "new.sqlite" ++ E))],
        ok = file:make_dir(filename:join(Dir, "new.sqlite")),
        ?assertMatch(#{status := 503}, Call(C2, <<"GET">>, <<"/api/schema">>, #{})),
        ok = file:del_dir(filename:join(Dir, "new.sqlite")),
        ok = file:rename(filename:join(Dir, "kept"), filename:join(Dir, "new.sqlite")),
        ?assertMatch(#{status := 200}, Call(C2, <<"GET">>, <<"/api/schema">>, #{}))
    end).

%% A change that comes while a page is made reaches the page: its number is from before its values, those that the page's
%% own function read and passed on too
change_while_a_page_is_made_test() ->
    Page = <<"-page(\"/\").\nhome() ->\n    N = lost_rows(),\n    <main><Rows /><Passed n={N} /></main>.\n\n"
             "-rpc.\nlost_rows() ->\n    [#{<<\"n\">> := N}] = lyn_db:query(<<\"SELECT COUNT(*) AS n FROM t\">>),\n    lyn_db:execute(<<\"INSERT INTO t VALUES (1)\">>),\n    N.\n\n"
             "-component.\nrows() ->\n    N = live(lost_rows()),\n    <b>{N}</b>.\n\n"
             "-component.\npassed(#{<<\"n\">> := First}) ->\n    N = live(<<\"table:t\">>, First),\n    <i>{N}</i>.\n">>,
    project([{"lyn.json", <<"{\"database\": \"app.sqlite\"}">>}, {"ui/home.lyne", Page}], fun(Dir) ->
        C = lyn_test:new(Dir),
        lyn_db:execute(<<"CREATE TABLE t (n INTEGER)">>),
        Before = lyn_live:latest_cursor(),
        #{status := 200, body := Html} = lyn_test:get(C, <<"/">>),
        {match, Cursors} = re:run(Html, <<"\"cursor\":(\\d+)">>, [global, {capture, [1], binary}]),
        ?assertEqual([integer_to_binary(Before)], lists:usort(lists:append(Cursors))),
        ?assertEqual(2, length(Cursors)),
        ?assertEqual(2, length(lyn_live:events_since([<<"table:t">>], Before)))
    end).

%% A page that slept while more happened than is kept, or while the server was started again, hears that its channels may
%% have changed: once
missed_events_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    Say = fun(Channel, Times) -> [lyn_live:publish(Channel, #{<<"n">> => N}) || N <- lists:seq(1, Times)] end,
    Since = Say(<<"lost:a">>, 1),
    Say(<<"lost:a">>, 1), Say(<<"lost:b">>, 1500),
    A = lyn_live:events_since([<<"lost:a">>], hd(Since)),
    ?assertMatch([#{<<"channel">> := <<"lost:a">>, <<"payload">> := null}], A),
    B = lyn_live:events_since([<<"lost:a">>, <<"lost:b">>], hd(Since)),
    ?assertEqual({1002, #{<<"n">> => 1500}}, {length(B), maps:get(<<"payload">>, lists:last(B))}),
    ?assertEqual(lists:sort([Id || #{<<"id">> := Id} <- B]), [Id || #{<<"id">> := Id} <- B]),
    ?assertEqual([], lyn_live:events_since([<<"lost:a">>], lyn_live:latest_cursor())),
    ?assertEqual([], lyn_live:events_since([<<"lost:a">>], maps:get(<<"id">>, hd(A)))),
    %% (one that names no number begins now: it has missed nothing)
    ?assertEqual([], lyn_live:events_since([<<"lost:a">>], 0)).

%% Pages are served without the console's roles while the database is away, and the log says so: once a minute
roles_that_cannot_be_read_test() ->
    with_file(fun() ->
        #{path := Path} = sys:get_state(lyn_db:connection()),
        ok = file:write_file(<<Path/binary, ".new">>, binary:copy(<<"no database ">>, 1000)),
        ok = file:rename(<<Path/binary, ".new">>, Path),
        lyn_state:delete_global(perm_unread, at),
        ok = logger:add_handler(lost_log, ?MODULE, #{config => self()}),
        try
            [begin
                 lyn_state:clear_req(),
                 ?assertEqual([<<"own">>], lyn_permissions:grants_for(#{<<"id">> => 1, <<"role">> => <<"editor">>, <<"permissions">> => [<<"own">>]}))
             end || _ <- [1, 2]],
            ?assertMatch({_, _}, binary:match(receive {logged, warning, Said} -> Said after 1000 -> <<>> end, <<"file is not a database">>)),
            ?assertEqual(once, receive {logged, warning, _} -> twice after 50 -> once end)
        after
            logger:remove_handler(lost_log),
            lyn_state:delete_global(perm_unread, at)
        end
    end).

%% (this module as a handler of the log)
log(#{level := Level, msg := {Format, Args}}, #{config := Pid}) -> Pid ! {logged, Level, unicode:characters_to_binary(io_lib:format(Format, Args))};
log(_, _) -> ok.

%% An app may show a visitor what status/1 and list/1 say: nothing of the error, unless the job wrote it for them
what_an_app_shows_of_a_failed_job_test() ->
    with_db(fun() ->
        Run = fun(Fun, Max) ->
            lyn_queue:register_handler(lost, Fun),
            Id = lyn_queue:enqueue(lost, #{}, #{max_attempts => Max}),
            lyn_live:subscribe(self(), [<<"job:", (integer_to_binary(Id))/binary>>]),
            _ = lyn_queue:run_next(),
            Event = case Max of 1 -> receive {lyn_live_event, E} -> iolist_to_binary(io_lib:format("~tp", [E])) after 2000 -> none end; _ -> none end,
            lyn_live:unsubscribe(self()),
            [Listed] = [J || #{<<"id">> := I} = J <- lyn_queue:list(), I =:= Id],
            Status = lyn_queue:status(Id),
            ?assertEqual(Status, Listed),
            ?assertEqual([], [K || K <- [<<"last_trace">>, <<"public_error">>], maps:is_key(K, Status)]),
            {Id, maps:get(<<"last_error">>, Status), Event}
        end,
        Secret = fun(_) -> error({connect, <<"redis://app:S3cret@db">>}) end,
        {First, <<"The job failed">>, _} = Run(Secret, 1),
        %% ...between two tries too
        {Again, <<"The job failed">>, none} = Run(Secret, 3),
        [#{<<"error_message">> := Why}] = lyn_queue:failed(10),
        ?assertMatch({_, _}, binary:match(Why, <<"connect">>)),
        {Said, <<"The file has no rows">>, Event} = Run(fun(_) -> lyn_rpc_error:raise(<<"The file has no rows">>, 422) end, 1),
        ?assertMatch({_, _}, binary:match(Event, <<"The file has no rows">>)),
        %% A row of an older version, whose error is the real one
        lyn_db:execute(<<"UPDATE lyn_jobs SET last_error = 'S3cret', public_error = NULL WHERE id = ?">>, [First]),
        ?assertMatch(#{<<"last_error">> := <<"The job failed">>}, lyn_queue:status(First)),
        %% What went well in the end has no error left
        lyn_queue:register_handler(lost, fun(_) -> fine end),
        lyn_db:execute(<<"UPDATE lyn_jobs SET available_at = 0">>),
        ?assertEqual({ok, Again, fine}, lyn_queue:run_next()),
        ?assertMatch(#{<<"last_error">> := undefined, <<"status">> := <<"completed">>}, lyn_queue:status(Again)),
        ?assert(is_integer(Said))
    end).

%% A payload that can't be read: the job doesn't run without it, and isn't tried again
unreadable_payload_test() ->
    with_db(fun() ->
        Me = self(),
        lyn_queue:register_handler(lost, fun(P) -> Me ! {ran, P} end),
        Id = lyn_queue:enqueue(lost, #{a => 1}, #{max_attempts => 5}),
        lyn_db:execute(<<"UPDATE lyn_jobs SET payload = '{\"a\": ' WHERE id = ?">>, [Id]),
        ?assertEqual({failed, Id, <<"The job's payload can't be read as JSON">>}, lyn_queue:run_next()),
        ?assertEqual({empty, none}, {lyn_queue:run_next(), receive {ran, _} = R -> R after 0 -> none end}),
        ?assertMatch([#{<<"id">> := Id, <<"error_message">> := <<"The job's payload can't be read as JSON">>}], lyn_queue:failed(5)),
        ?assertEqual([#{<<"payload">> => <<"{\"a\": ">>}], lyn_db:query(<<"SELECT payload FROM lyn_jobs">>))
    end).

%% The job is done, and the database doesn't take that: it is written before the next job, and the job doesn't run twice
an_end_that_is_written_later_test() ->
    with_db(fun() ->
        Me = self(),
        Refuse = fun() -> lyn_db:exec_raw(<<"CREATE TRIGGER full BEFORE UPDATE OF last_error ON lyn_jobs BEGIN SELECT RAISE(ABORT, 'disk is full'); END">>) end,
        Row = fun(Id) -> [#{<<"status">> := S, <<"last_error">> := E}] = lyn_db:query(<<"SELECT status, last_error FROM lyn_jobs WHERE id = ?">>, [Id]), {S, E} end,
        [begin
             lyn_queue:register_handler(lost, fun(_) -> Me ! ran, Refuse(), Fun() end),
             Id = lyn_queue:enqueue(lost, #{}, #{max_attempts => 1}),
             ?assertMatch({What, Id, _}, lyn_queue:run_next()),
             ?assertEqual({<<"running">>, undefined}, Row(Id)),
             %% Still refused: the queue says so, and starts no other job
             lyn_queue:register_handler(lost, fun(_) -> Me ! other end),
             Next = lyn_queue:enqueue(lost, #{}),
             ?assertError(_, lyn_queue:run_next()),
             lyn_db:exec_raw(<<"DROP TRIGGER full">>),
             ?assertMatch({ok, Next, _}, lyn_queue:run_next()),
             ?assertMatch({Status, _}, Row(Id)),
             ?assertEqual({true, false, true}, {did(ran), did(ran), did(other)}),
             ?assertEqual([], lyn_state:list_global(queue_ends))
         end || {Fun, What, Status} <- [{fun() -> fine end, ok, <<"completed">>}, {fun() -> error(bad) end, failed, <<"failed">>}]],
        %% Another worker took it up in between: its news count
        lyn_queue:register_handler(lost, fun(_) -> Refuse() end),
        Id3 = lyn_queue:enqueue(lost, #{}),
        {ok, Id3, _} = lyn_queue:run_next(),
        lyn_db:exec_raw(<<"DROP TRIGGER full; UPDATE lyn_jobs SET attempts = attempts + 1, leased_until = 99999999999 WHERE status = 'running'">>),
        ?assertEqual({empty, {<<"running">>, undefined}}, {lyn_queue:run_next(), Row(Id3)})
    end).

%% The worker goes on after a moment without its table
the_worker_goes_on_test_() -> {timeout, 30, fun() ->
    with_file(fun() ->
        Me = self(),
        lyn_queue:register_handler(lost, fun(_) -> Me ! ran end),
        _ = lyn_queue:enqueue(lost, #{}),
        lyn_db:exec_raw(<<"CREATE TRIGGER away BEFORE UPDATE ON lyn_jobs BEGIN SELECT RAISE(ABORT, 'away'); END">>),
        {Pid, Ref} = spawn_monitor(fun() -> lyn_queue:work(#{sleep_ms => 20}) end),
        ?assertEqual(still_there, receive {'DOWN', Ref, _, _, Why} -> Why after 500 -> still_there end),
        ?assertNot(did(ran)),
        lyn_db:exec_raw(<<"DROP TRIGGER away">>),
        ?assertEqual(ran, receive ran -> ran after 5000 -> nothing end),
        exit(Pid, kill),
        receive {'DOWN', Ref, _, _, _} -> ok end
    end)
end}.
