-module(lyn_mask_tests).
-include_lib("eunit/include/eunit.hrl").

%% The one function that takes passwords out of the messages that Studio and the Admin Console show: addresses with and
%% without a scheme, `password=`, the app's own secrets, and texts of any size and origin.

-define(M, "••••••••").

same(Cases) -> [?assertEqual({T, Want}, {T, lyn_mask:secrets(T)}) || {T, Want} <- Cases].

addresses_test() ->
    same([
        {<<"can't reach redis://app:S3cr/et@1@cache.example:6379/0 now"/utf8>>, <<"can't reach redis://", ?M/utf8, "@cache.example:6379/0 now">>},
        {<<"app:S3cr/et@1@host">>, <<?M/utf8, "@host">>},
        {<<"dial (app:S3cr/et@1@host:6379): refused">>, <<"dial (", ?M/utf8, "@host:6379): refused">>},
        {<<"\"app:S3cr/et@1@host\"">>, <<"\"", ?M/utf8, "@host\"">>},
        {<<"url=app:S3cr/et@1@host">>, <<"url=", ?M/utf8, "@host">>},
        {<<"redis://:onlypassword@host/1">>, <<"redis://", ?M/utf8, "@host/1">>},
        {<<"a:one@h1 b:two@h2">>, <<?M/utf8, "@h1 ", ?M/utf8, "@h2">>},
        {<<"a:one@h1,redis://b:two@h2">>, <<?M/utf8, "@h2">>},
        {<<"postgres://u:p%40x@[::1]:5432/db">>, <<"postgres://", ?M/utf8, "@[::1]:5432/db">>},
        {<<"{\"id\":7,\"url\":\"app:S3cr/et@1@h\"}">>, <<"{\"id\":7,\"url\":\"", ?M/utf8, "@h\"}">>},
        {<<"\"app\":7x@h">>, <<"\"app\"", ?M/utf8, "@h">>},
        {<<"{\"url\":\"redis://a:b@h\",\"n\":1}">>, <<"{\"url\":\"redis://", ?M/utf8, "@h\",\"n\":1}">>}
    ]),
    %% Nobody's password: an address of a person, JSON, a function's name, a time
    [?assertEqual(T, lyn_mask:secrets(T)) || T <- [
        <<"ann@x.example">>, <<"{\"to\":\"ann@x.example\"}">>, <<"{\"id\":7,\"to\":\"ann@x.example\"}">>, <<"[{\"n\":-1.5e3,\"ok\":true,\"no\":null},\"ann@x.example\"]">>,
        <<"{\"a\":{\"to\":[\"ann@x.example\",\"bo@x.example\"]}}">>, <<"error: ann@x.example isn't there">>,
        <<"lyn_db:query/2 failed">>, <<"at 10:30">>, <<"https://x.example/a:b">>, <<"a::b@c">>, <<"a:">>, <<"@">>, <<>>]].

settings_test() ->
    same([
        {<<"host=db password=S3cr3t user=app">>, <<"host=db password=", ?M/utf8, " user=app">>},
        {<<"PWD=abc;Server=x">>, <<"PWD=", ?M/utf8, ";Server=x">>},
        {<<"passwd = 'two words' next">>, <<"passwd = ", ?M/utf8, " next">>},
        {<<"#{<<\"password\">> => <<\"two words\">>,x => 1}">>, <<"#{<<\"password\">> => ", ?M/utf8, ",x => 1}">>},
        {<<"{\"password\": \"abc\", \"n\": 1}">>, <<"{\"password\": ", ?M/utf8, ", \"n\": 1}">>},
        %% The query of an address, and an address in that
        {<<"GET /reset?token=abc: 404">>, <<"GET /reset?token=", ?M/utf8, " 404">>},
        {<<"{redirect,<<\"/login?next=%2Freset%3Ftoken%3Dabc&a=1\">>}">>, <<"{redirect,<<\"/login?next=", ?M/utf8, "&a=1\">>}">>},
        {<<"no password here">>, <<"no password here">>}
    ]).

%% The app's own secrets, wherever they are said: those of .env by their names
own_secrets_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    Dir = lyn_test:tmp_dir("mask"),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"secret\": \"0123456789abcdef0123456789abcdef\", \"mail\": {\"password\": \"mail pass phrase\"}}">>),
    ok = file:write_file(filename:join(Dir, ".env"), <<"PAY_KEY=pay-key-1234\nPLAIN=plain-value\nOLDPWD=/some/folder\nPIN_TOKEN=abc\nSSH_AUTH_SOCK=/some/agent.sock\n"
                                                        "SECRET_DIR=", (list_to_binary(Dir))/binary, "\nSECRET_FILE=/no/such/folder\n">>),
    try
        _ = lyn_project:load(Dir),
        ?assertEqual(<<"401 for ", ?M/utf8, " and ", ?M/utf8, ", not plain-value or abc in /some/folder, ", ?M/utf8>>,
                     lyn_mask:message(<<"401 for pay-key-1234 and mail pass phrase, not plain-value or abc in /some/folder, 0123456789abcdef0123456789abcdef">>)),
        %% The app's own folder is in the message of each error in its files; a path that isn't a folder may be anything
        ?assertEqual(<<"in ", (list_to_binary(Dir))/binary, "/a.erl and /some/agent.sock, ", ?M/utf8>>,
                     lyn_mask:message(<<"in ", (list_to_binary(Dir))/binary, "/a.erl and /some/agent.sock, /no/such/folder">>))
    after
        [os:unsetenv(N) || N <- ["PAY_KEY", "PLAIN", "PIN_TOKEN", "OLDPWD", "SSH_AUTH_SOCK", "SECRET_DIR", "SECRET_FILE"]],
        file:del_dir_r(Dir)
    end.

%% The arguments of the call that failed stay out of the log
stack_test() ->
    Stack = try _ = binary_to_integer(<<"S3cret">>), [] catch _:_:S -> S end,
    ?assertMatch([{erlang, binary_to_integer, [<<"S3cret">>], _} | _], Stack),
    ?assertMatch([{erlang, binary_to_integer, 1, _}, {?MODULE, stack_test, 0, _} | _], lyn_mask:stack(Stack)).

%% Only addresses: for what isn't a message, where a colon and an @ say nothing
urls_test() ->
    [?assertEqual({T, Want}, {T, lyn_mask:urls(T)}) || {T, Want} <- [
        {<<"<a href=\"redis://u:S3cr/et@1@h/0\">">>, <<"<a href=\"redis://", ?M/utf8, "@h/0\">">>},
        {<<"mailto:ann@x.example">>, <<"mailto:ann@x.example">>},
        {<<"https://x.example/@ann">>, <<"https://x.example/@ann">>},
        {<<"see https://x.example and ann@x.example">>, <<"see https://x.example and ann@x.example">>},
        {<<"@ann://x">>, <<"@ann://x">>}, {<<>>, <<>>}]].

reasons_test() ->
    ?assertEqual(<<"no such table: t">>, lyn_mask:reason({sql_error, 1, <<"no such table: t">>, <<"SELECT 'S3cret'">>})),
    ?assertEqual(<<"locked">>, lyn_mask:reason({tx_begin_failed, {5, <<"locked">>}})),
    ?assertEqual(<<"no such table: t">>, lyn_mask:reason(error, {sql_error, 1, <<"no such table: t">>, <<>>})),
    ?assertEqual(<<"locked">>, lyn_mask:reason(error, {tx_begin_failed, {5, <<"locked">>}})),
    ?assertEqual(<<"error:badarg">>, lyn_mask:reason(error, badarg)),
    ?assertEqual(<<"throw:", ?M/utf8, "@host">>, lyn_mask:reason(throw, <<"app:S3cr/et@1@host">>)),
    ?assertEqual(<<"<<>>">>, lyn_mask:reason(<<>>)),
    ?assertMatch({_, _}, binary:match(lyn_mask:reason({failed, #{url => <<"redis://a:S3cr/et@1@h">>}}), <<?M/utf8, "@h">>)),
    ?assertEqual(nomatch, binary:match(lyn_mask:reason({failed, #{url => <<"redis://a:S3cr/et@1@h">>}}), <<"S3cr">>)),
    %% A term of many megabytes isn't written out whole
    ?assert(byte_size(lyn_mask:reason({failed, lists:seq(1, 500000)})) < 5000).

%% Any bytes, any length: valid text comes out, soon, and at most 1,000 characters
sizes_test() ->
    ?assertEqual(<<(binary:copy(<<"é"/utf8>>, 1000))/binary, "…"/utf8>>, lyn_mask:message(binary:copy(<<"é"/utf8>>, 1500))),
    ?assertEqual(<<"abc">>, lyn_mask:message(["a", <<"bc">>])),
    ?assertEqual({<<"ab…"/utf8>>, true}, lyn_mask:start(<<"abc">>, 2)),
    ?assertEqual({<<"abc">>, false}, lyn_mask:start(<<"abc">>, 3)),
    %% (never half a character)
    ?assertEqual({<<"a…"/utf8>>, true}, lyn_mask:start(<<"aé"/utf8>>, 2)),
    Odd = lyn_mask:message(<<255, 254, "redis://a:b", 200, "@h">>),
    ?assert(is_list(unicode:characters_to_list(Odd))),
    ?assertEqual(nomatch, binary:match(Odd, <<"a:b">>)),
    %% The password stands where the message is cut
    Cut = lyn_mask:message(<<(binary:copy(<<"x">>, 990))/binary, " redis://app:S3cr/et@1@host">>),
    ?assertEqual(nomatch, binary:match(Cut, <<"S3">>)),
    [begin
         {Micro, _} = timer:tc(fun() -> lyn_mask:message(binary:copy(Part, 8000000 div byte_size(Part))) end),
         ?assertEqual({Part, true}, {Part, Micro < 5000000})
     end || Part <- [<<"a:">>, <<"@">>, <<"a:b@">>, <<"password=">>, <<"://">>, <<"\"x\":\"">>, <<" ">>, <<255>>]].
