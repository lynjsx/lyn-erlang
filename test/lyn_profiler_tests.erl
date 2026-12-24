-module(lyn_profiler_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% Studio's Requests tab: what the profiler keeps of a request, and what it never keeps (secrets, Lyn's own tools).

-define(MASK, <<"••••••••"/utf8>>).

profile(ReqMap, Res) -> profile(ReqMap, Res, fun() -> ok end).
profile(ReqMap, Res, During) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    lyn_profiler:clear(),
    Req = lyn_request:new(ReqMap),
    ok = lyn_profiler:start_request(Req),
    During(),
    ok = lyn_profiler:finish_request(Req, Res),
    lyn_state:clear_req(),
    case lyn_profiler:entries() of [E] -> E; [] -> none end.

json_res(Map, Status) -> lyn_response:json(Map, Status).

tools_are_not_recorded_test() ->
    [?assertEqual({P, none}, {P, profile(#{path => P}, lyn_response:text(<<"x">>))})
     || P <- [<<"/_lyn/studio/api/overview">>, <<"/_lyn/admin">>, <<"/_lyn/hmr/ws">>, <<"/_lyn/runtime.js">>, <<"/_lyn/nav.js">>, <<"/_lyn/hmr.js">>]],
    ?assertMatch(#{<<"path">> := <<"/_lyn/rpc">>}, profile(#{path => <<"/_lyn/rpc">>}, lyn_response:text(<<"x">>))),
    %% Without start_request nothing is kept, and a response the profiler can't read doesn't break the request
    lyn_state:clear_req(),
    ?assertEqual(ok, lyn_profiler:finish_request(lyn_request:new(#{}), lyn_response:text(<<"x">>))),
    ?assertEqual(none, profile(#{path => <<"/x">>}, #lyn_res{status = 200, body = 5})).

errors_test() ->
    ?assertMatch(#{<<"status">> := 500, <<"error">> := <<"boom">>}, profile(#{path => <<"/a">>}, json_res(#{<<"error">> => <<"boom">>}, 500))),
    ?assertMatch(#{<<"error">> := <<"Server error">>}, profile(#{path => <<"/a">>}, lyn_response:text(<<"<h1>oops</h1>">>, 502))),
    ?assertMatch(#{<<"error">> := null}, profile(#{path => <<"/a">>}, lyn_response:text(<<"fine">>, 404))).

bodies_test() ->
    Big = binary:copy(<<"a">>, 5000),
    #{<<"params">> := #{<<"body">> := Truncated}} = profile(#{method => <<"POST">>, path => <<"/a">>, body => Big}, lyn_response:text(<<>>)),
    ?assertEqual(<<(binary:copy(<<"a">>, 4096))/binary, "… (truncated)"/utf8>>, Truncated),
    ?assertMatch(#{<<"params">> := #{<<"body">> := <<"plain text">>}},
                 profile(#{method => <<"POST">>, path => <<"/a">>, body => <<"plain text">>, headers => #{<<"content-type">> => <<"text/plain">>}},
                         lyn_response:text(<<>>))),
    ?assertMatch(#{<<"params">> := #{<<"body">> := <<"(3 bytes)">>}},
                 profile(#{method => <<"POST">>, path => <<"/a">>, body => <<255, 254, 253>>, headers => #{<<"content-type">> => <<"application/octet-stream">>}},
                         lyn_response:text(<<>>))),
    %% A form's password, and the same value bound to a query, are masked
    E = profile(#{method => <<"POST">>, path => <<"/login">>, body => <<"email=a%40b.c&password=hunter2">>,
                  headers => #{<<"content-type">> => <<"application/x-www-form-urlencoded">>}},
                lyn_response:text(<<"ok">>),
                fun() -> lyn_profiler:record_sql(<<"SELECT * FROM users WHERE pw = ?">>, [<<"hunter2">>, 7, <<"$2y$10$abc">>, undefined], 1500) end),
    ?assertMatch(#{<<"params">> := #{<<"body">> := #{<<"email">> := <<"a@b.c">>, <<"password">> := ?MASK}}}, E),
    ?assertMatch(#{<<"queries">> := [#{<<"bindings">> := [?MASK, 7, ?MASK, null], <<"rows">> := 0, <<"durationMs">> := 1.5}], <<"queryCount">> := 1}, E),
    ?assertEqual(nomatch, binary:match(lyn_json:encode(E), <<"hunter2">>)).

rpc_test() ->
    Rpc = fun(Args) ->
        Body = lyn_json:encode(#{<<"fn">> => <<"nowhere:unknown">>, <<"args">> => Args}),
        #{<<"params">> := #{<<"rpc">> := R}} = profile(#{method => <<"POST">>, path => <<"/_lyn/rpc">>, body => Body,
                                                        headers => #{<<"content-type">> => <<"application/json">>}}, lyn_response:text(<<>>)),
        maps:get(<<"args">>, R)
    end,
    %% A function nobody knows keeps no text arguments
    ?assertEqual([?MASK, 5, true, [1]], Rpc([<<"maybe a secret">>, 5, true, [1]])),
    ?assertEqual(#{<<"token">> => ?MASK, <<"n">> => 1}, Rpc(#{<<"token">> => <<"t">>, <<"n">> => 1})),
    ?assertEqual(7, Rpc(7)).

values_test() ->
    Deep = lists:foldl(fun(_, Acc) -> #{<<"d">> => Acc} end, <<"bottom">>, lists:seq(1, 9)),
    E = profile(#{path => <<"/v">>, query_string => <<"q=1">>, headers => #{<<"cookie">> => <<"s=1">>, <<"x-api-key">> => <<"k">>, <<"accept">> => <<"*/*">>}},
                (json_res(#{<<"deep">> => Deep, <<"list">> => "text", <<"secret">> => <<"x">>}, 200))#lyn_res{headers = #{<<"content-type">> => <<"application/json">>, x_atom => [1, 2]}},
                fun() ->
                    lyn_profiler:set_route(<<"page">>, <<"/v/:id">>, <<"m:f">>, #{id => {tuple, 1}, "list key" => ok, [16#110000] => x, 1.5 => <<"f">>})
                end),
    ?assertMatch(#{<<"uri">> := <<"/v?q=1">>, <<"route">> := #{<<"kind">> := <<"page">>, <<"pattern">> := <<"/v/:id">>}}, E),
    #{<<"params">> := #{<<"route">> := RouteParams}, <<"headers">> := H, <<"response">> := #{<<"preview">> := Preview, <<"headers">> := RH}} = E,
    ?assertEqual(#{<<"id">> => <<"{tuple,1}">>, <<"list key">> => <<"ok">>, <<"{list,[1114112]}">> => <<"x">>, <<"1.5">> => <<"f">>}, RouteParams),
    ?assertMatch(#{<<"cookie">> := ?MASK, <<"x-api-key">> := ?MASK, <<"accept">> := <<"*/*">>}, H),
    ?assertMatch(#{<<"x_atom">> := <<1, 2>>}, RH),
    ?assertMatch(#{<<"list">> := <<"text">>, <<"secret">> := ?MASK}, Preview),
    %% Deeper than six levels: cut
    ?assertNotEqual(nomatch, binary:match(lyn_json:encode(Preview), <<"…"/utf8>>)),
    %% A long body that isn't JSON: its start
    #{<<"response">> := #{<<"preview">> := Long}} = profile(#{path => <<"/l">>}, lyn_response:text(binary:copy(<<"b">>, 600))),
    ?assertEqual(<<(binary:copy(<<"b">>, 512))/binary, "…"/utf8>>, Long),
    ?assertMatch(#{<<"response">> := #{<<"preview">> := null}}, profile(#{path => <<"/e">>}, lyn_response:text(<<>>))).

compile_and_list_test() ->
    lyn_state:delete_global(profiler, last_compile),
    ?assertEqual(null, lyn_profiler:last_compile()),
    ok = lyn_profiler:record_compile(12345, 3, 4),
    ?assertMatch(#{<<"durationMs">> := 12.35, <<"compiledFiles">> := 3, <<"totalFiles">> := 4}, lyn_profiler:last_compile()),
    _ = profile(#{path => <<"/r">>}, lyn_response:text(<<>>)),
    ?assertEqual(lyn_profiler:entries(), lyn_profiler:recent()),
    %% At most 80 kept
    lyn_profiler:clear(),
    [begin
         lyn_state:clear_req(),
         Req = lyn_request:new(#{path => integer_to_binary(N)}),
         lyn_profiler:start_request(Req),
         lyn_profiler:finish_request(Req, lyn_response:text(<<>>))
     end || N <- lists:seq(1, 85)],
    ?assertEqual(80, length(lyn_profiler:entries())),
    ?assertMatch([#{<<"path">> := <<"85">>} | _], lyn_profiler:entries()),
    lyn_profiler:clear().

%% ---------------------------------------------------------------------------------------------
%% Secrets, wherever they are

-define(SECRET, <<"Tr0ub4dor & \"3\"<é>"/utf8>>).

form(Path, Body) -> #{method => <<"POST">>, path => Path, body => Body, headers => #{<<"content-type">> => <<"application/x-www-form-urlencoded">>}}.
json_req(Path, Body) -> #{method => <<"POST">>, path => Path, body => Body, headers => #{<<"content-type">> => <<"application/json">>}}.

no_secret(Entry, Secret) ->
    Text = lyn_json:encode(Entry),
    Escaped = lyn_json:encode(Secret),
    [?assertEqual({F, nomatch, Text}, {F, binary:match(Text, F), Text})
     || F <- [Secret, binary:part(Escaped, 1, byte_size(Escaped) - 2), uri_string:quote(Secret)]].

%% One password in a form, and everything the request makes of it
one_secret_everywhere_test() ->
    Body = uri_string:compose_query([{<<"email">>, <<"a@b.c">>}, {<<"new_password">>, ?SECRET}, {<<"note">>, <<"it is ", ?SECRET/binary>>}]),
    Req = (form(<<"/reset/", (uri_string:quote(?SECRET))/binary>>, Body))#{
        query_string => <<"again=", (uri_string:quote(?SECRET))/binary>>,
        query => #{<<"again">> => ?SECRET}},
    Req2 = Req#{headers => maps:merge(maps:get(headers, Req), #{<<"referer">> => <<"http://localhost/reset?token=abcdef&x=", (uri_string:quote(?SECRET))/binary>>})},
    E = profile(Req2, (lyn_response:html(<<"<p>", (lyn_html:escape(?SECRET))/binary, "</p>">>, 500))#lyn_res{
                    headers = #{<<"content-type">> => <<"text/html">>, <<"location">> => <<"/next?access_token=zyx987&p=", (uri_string:quote(?SECRET))/binary>>}},
                fun() ->
                    lyn_profiler:set_route(<<"endpoint">>, <<"/reset/:pw">>, <<"m:reset">>, #{<<"pw">> => ?SECRET}),
                    lyn_profiler:record_sql(<<"UPDATE users SET seen = '", ?SECRET/binary, "' WHERE id = ?">>, [?SECRET], 10),
                    lyn_profiler:record_error(error, {badmatch, ?SECRET}, [{m, f, 1, [{file, "app/m.erl"}, {line, 12}]}])
                end),
    no_secret(E, ?SECRET),
    no_secret(E, <<"abcdef">>),
    no_secret(E, <<"zyx987">>),
    ?assertMatch(#{<<"params">> := #{<<"body">> := #{<<"email">> := <<"a@b.c">>, <<"new_password">> := ?MASK, <<"note">> := <<"it is ••••••••"/utf8>>}},
                   <<"error">> := <<"error:{badmatch,", _/binary>>, <<"queryCount">> := 1,
                   <<"queries">> := [#{<<"connection">> := <<"default">>, <<"time">> := T, <<"bindings">> := [?MASK]}]} when is_float(T), E),
    ?assertMatch({_, _}, binary:match(maps:get(<<"error">>, E), <<"(app/m.erl:12)">>)).

%% A server function's arguments go by position: matched to its parameters
positional_arguments_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    _ = lyn_file_compiler:compile_and_load(<<"-module(prof_fns).\n-rpc.\nsign_in(Email, Password, Pin) -> {Email, Password, Pin}.\n"
                                             "-rpc.\nrename(Id, Name) -> {Id, Name}.\n">>, #{file => <<"/x/prof_fns.lyne">>}),
    Shown = fun(Body) -> #{<<"params">> := #{<<"rpc">> := R, <<"body">> := B}} = E = profile(json_req(<<"/_lyn/rpc">>, lyn_json:encode(Body)), lyn_response:text(<<>>)),
                         ?assertEqual(R, B), {R, E} end,
    {R1, E1} = Shown(#{<<"fn">> => <<"prof_fns:sign_in">>, <<"args">> => [<<"a@b.c">>, <<"letmein-1">>, <<"1234 letmein-1">>]}),
    ?assertMatch(#{<<"args">> := [<<"a@b.c">>, ?MASK, <<"1234 ••••••••"/utf8>>]}, R1),
    no_secret(E1, <<"letmein-1">>),
    {R2, _} = Shown(#{<<"fn">> => <<"prof_fns:rename">>, <<"args">> => [5, <<"plain">>, #{<<"api-key">> => <<"k-123">>, <<"n">> => 9007199254740993}]}),
    ?assertMatch(#{<<"args">> := [5, <<"plain">>, #{<<"api-key">> := ?MASK, <<"n">> := <<"9007199254740993">>}]}, R2),
    %% Several calls in one body, and a body whose `fn` isn't a name
    {R3, _} = Shown(#{<<"batch">> => [#{<<"fn">> => <<"prof_fns:sign_in">>, <<"args">> => [<<"a">>, 123456]}, 7]}),
    ?assertMatch(#{<<"batch">> := [#{<<"args">> := [<<"a">>, ?MASK]}, 7]}, R3),
    {R4, _} = Shown(#{<<"fn">> => 5, <<"args">> => [<<"who knows">>, 6]}),
    ?assertMatch(#{<<"args">> := [?MASK, 6]}, R4),
    {R5, _} = Shown(#{<<"fn">> => <<"x:y">>}),
    ?assertEqual(#{<<"fn">> => <<"x:y">>}, R5).

%% Bodies that can't be parsed: JSON cut off or broken, multipart, text
text_bodies_test() ->
    Body = fun(Req) -> #{<<"params">> := #{<<"body">> := B}} = E = profile(Req, lyn_response:text(<<>>)), no_secret(E, <<"s3cr3t-value">>), B end,
    [?assertMatch({_, {_, _}}, {T, binary:match(Body(json_req(<<"/a">>, T)), ?MASK)})
     || T <- [<<"{\"email\": \"a\", \"password\": \"s3cr3t-value">>, <<"{\"password\": \"s3cr3t-value\", oops}">>, <<"{\"pin_token\": s3cr3t-value, }">>,
              <<"{\"fn\": \"m:f\", \"args\": [\"s3cr3t-value\", ">>, <<"[{\"apiKey\" : \"s3cr3t-value\"}, ">>, <<"{\"tokens\": [\"s3cr3t-value\"">>,
              <<"password=s3cr3t-value&a=1">>, <<"x token=s3cr3t-value y">>, <<"a=1&api%5Fkey=s3cr3t-value">>]],
    Multipart = <<"--b\r\nContent-Disposition: form-data; name=\"password\"\r\n\r\ns3cr3t-value\r\n--b\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nhello\r\n--b--">>,
    M = Body(#{method => <<"POST">>, path => <<"/a">>, body => Multipart, headers => #{<<"content-type">> => <<"text/plain">>}}),
    ?assertMatch({_, _}, binary:match(M, <<"hello">>)),
    %% Tokens and password hashes, whatever they are called
    [?assertEqual({T, nomatch}, {T, binary:match(lyn_redact:text(<<"see ", T/binary, " there">>, []), T)})
     || T <- [<<"eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.c2ln">>, <<"$2y$12$abcdefghijklmnopqrstuv">>, <<"$argon2id$v=19$m=65536$x">>, <<"pbkdf2_sha256$600000$c2FsdA$aGFzaA">>]],
    %% A page that shows the password it was sent, in a field
    ?assertEqual(<<"<input name=\"password\" value=\"", ?MASK/binary, "\"><input name=\"q\" value=\"x\">">>,
                 lyn_redact:text(<<"<input name=\"password\" value=\"hunter2\"><input name=\"q\" value=\"x\">">>, [])),
    %% Text that isn't UTF-8 where it is cut
    Cut = Body(#{method => <<"POST">>, path => <<"/a">>, body => <<(binary:copy(<<"a">>, 4095))/binary, (binary:copy(<<"é"/utf8>>, 9))/binary>>,
                 headers => #{<<"content-type">> => <<"text/plain">>}}),
    ?assertEqual(<<(binary:copy(<<"a">>, 4095))/binary, "… (truncated)"/utf8>>, Cut),
    %% A pattern that gives up says nothing about the text
    Hard = <<"name=\"", (binary:copy(<<"a\r\n">>, 3000))/binary>>,
    ?assert(is_binary(lyn_redact:text(Hard, []))).

%% /login?next=/reset?token=...: the secret of an address inside an address, encoded or not (lyn-php's table)
address_in_an_address_test() ->
    M = ?MASK,
    [?assertEqual({N, <<"/login?next=", M/binary, "&b=2">>}, {N, lyn_redact:queries(<<"/login?next=", N/binary, "&b=2">>)})
     || N <- [<<"/x?token=abc">>, <<"%2Fx%3Ftoken%3Dabc">>, <<"%252Fx%253Fa%253D1%2526token%253Dabc">>, <<"/x?a=1%26token=abc">>, <<"/x?next=/y?token=abc">>, <<"%2Fx%3Fnext%3D%252Fy%253Ftoken%253Dabc">>, <<"%2Fx%zz%3Ftoken%3dabc">>,
              <<"%25252525252Fx">>]],
    [?assertEqual(<<"/login?next=", N/binary, "&b=2">>, lyn_redact:queries(<<"/login?next=", N/binary, "&b=2">>))
     || N <- [<<"/x?page=2">>, <<"%2Fx%3Fpage%3D2">>, <<"100%25">>, <<"a%">>, <<"%2Ftoken%3Dabc">>, <<"/x?token=">>]],
    %% A field that is such an address as a whole; one encoded more often than anybody does gives no value to look for
    [?assertEqual({V, M}, {V, lyn_redact:value(V, [])}) || V <- [<<"%2Fx%3Ftoken%3Dabc">>, <<"%25252525252525252Fx">>]],
    ?assertEqual([], lyn_redact:secrets(#{<<"next">> => <<"%25252525252525252Fx%252525252525253Ftoken%252525252525253Dabcdef">>})),
    ?assertEqual(<<"/a?page=1#token=x">>, lyn_redact:queries(<<"/a?page=1#token=x">>)),
    ?assertEqual(<<"/a?api_key=", M/binary, "&x=1&reset%5Ftoken=", M/binary>>, lyn_redact:queries(<<"/a?api_key=1&x=1&reset%5Ftoken=2">>)),
    %% (a text made to be slow)
    {Us, _} = timer:tc(fun() -> [lyn_redact:value(binary:copy(T, 16384 div byte_size(T)), []) || T <- [<<"?a=">>, <<"?a=%3F">>, <<"%253F">>, <<"?">>, <<"&a">>]] end),
    ?assert(Us < 3000000),
    %% Wherever a request says it: its own query, a header, a field of a form or of JSON, where it goes on to, its page
    Secret = <<"n3sted+s3cret">>,
    Once = uri_string:quote(<<"/reset?token=", (uri_string:quote(Secret))/binary>>),
    Twice = uri_string:quote(<<"/login?next=", Once/binary>>),
    Form = #{<<"content-type">> => <<"application/x-www-form-urlencoded">>},
    [begin
         E = profile(Req, lyn_response:with_header(lyn_response:html(<<"<a href=\"/login?next=", Once/binary, "\">">>), <<"location">>, <<"/login?next=", Next/binary>>)),
         [no_secret(E, S) || S <- [Secret, uri_string:quote(Secret), uri_string:quote(uri_string:quote(Secret)), <<"n3sted">>]],
         ?assertMatch({_, _}, binary:match(lyn_json:encode(E), <<"/login">>))
     end || Next <- [Once, Twice],
            Req <- [#{path => <<"/login">>, query_string => <<"next=", Next/binary>>},
                    #{path => <<"/login">>, headers => #{<<"referer">> => <<"http://localhost/login?next=", Next/binary>>}},
                    #{path => <<"/login">>, method => <<"POST">>, headers => Form, body => <<"a=1&next=", Next/binary>>},
                    json_req(<<"/login">>, lyn_json:encode(#{<<"next">> => uri_string:percent_decode(Next)}))]].

names_test() ->
    [?assertEqual({N, true}, {N, lyn_redact:sensitive(N)})
     || N <- [<<"password">>, <<"PassWord2">>, <<"user_pwd">>, <<"api-key">>, <<"apiKey">>, <<"X-Private-Key">>, <<"resetToken">>, <<"client.secret">>,
              <<"credentials">>, <<"card_number">>, <<"creditCard">>, <<"cvv2">>, <<"ssn">>, <<"user_ssn">>, <<"SSN">>, password, "secret_text", <<"Authorization">>]],
    [?assertEqual({N, false}, {N, lyn_redact:sensitive(N)})
     || N <- [<<"name">>, <<"email">>, <<"className">>, <<"passage">>, <<"card">>, <<>>, <<255>>, 5, {a, b}]].

%% The column that a placeholder belongs to
sql_columns_test() ->
    B = fun(Sql, Values) -> lyn_redact:bindings(Sql, Values, [<<"known">>]) end,
    M = ?MASK,
    ?assertEqual([M, 1], B(<<"UPDATE users SET password_hash = ? WHERE id = ?">>, [<<"x">>, 1])),
    ?assertEqual([1, M], B(<<"SELECT * FROM t WHERE id = ? AND \"api_key\" <> ?">>, [1, <<"x">>])),
    ?assertEqual([M, M, <<"c">>], B(<<"SELECT * FROM t WHERE token IN (?, ?) AND name LIKE ?">>, [<<"a">>, <<"b">>, <<"c">>])),
    ?assertEqual([<<"n">>, M, <<"n2">>, M], B(<<"INSERT INTO users (name, password) VALUES (?, ?), (?, ?)">>, [<<"n">>, <<"p">>, <<"n2">>, <<"p2">>])),
    %% Values that aren't placeholders, and functions, count too
    ?assertEqual([<<"n">>, M, <<"r">>], B(<<"INSERT OR REPLACE INTO users (id, name, password, role) VALUES (1, lower(?), trim(?, ' '), ?)">>, [<<"n">>, <<"p">>, <<"r">>])),
    ?assertEqual([<<"n">>, M, <<"n">>, M], B(<<"INSERT INTO users (name, secret) VALUES (?, ?) ON CONFLICT (name) DO UPDATE SET name = ?, secret = ?">>,
                                               [<<"n">>, <<"p">>, <<"n">>, <<"p">>])),
    %% A ? in a text or a comment isn't one, and numbered ones
    ?assertEqual([<<"a">>, M], B(<<"SELECT '?' /* token = ? */ FROM t -- secret = ?\n WHERE a = ? AND token = ?">>, [<<"a">>, <<"b">>])),
    ?assertEqual([<<"a">>, M], B(<<"SELECT * FROM t WHERE token = ?2 AND name = ?1">>, [<<"a">>, <<"b">>])),
    ?assertEqual([M, 5, M, null, M], B(<<"SELECT ?, ?, ?, ?, ?">>, [<<"known">>, 5, <<"$2b$10$abc">>, undefined, <<"pbkdf2_sha256$1$a$b">>])),
    %% (more values than placeholders: nobody knows what they are for)
    ?assertEqual([?MASK, 5], B(<<"PRAGMA table_info(t)">>, [<<"x">>, 5])),
    ?assertEqual([], B(<<"not sql (((">>, [])).

limits_test() ->
    Many = maps:from_list([{integer_to_binary(N), N} || N <- lists:seq(1, 130)]),
    ?assertMatch(#{<<"…"/utf8>> := <<"(30 more)">>}, lyn_redact:value(Many, [])),
    ?assertEqual(<<"(20 more)">>, lists:last(lyn_redact:value([<<"v">> || _ <- lists:seq(1, 120)], []))),
    ?assertEqual([1, 2], lyn_redact:value([1, 2 | tail], [])),
    ?assertEqual(<<(binary:copy(<<"a">>, 1024))/binary, "…"/utf8>>, lyn_redact:value(binary:copy(<<"a">>, 5000), [])),
    ?assertEqual(<<"(2 bytes)">>, lyn_redact:value(<<255, 1>>, [])),
    ?assertEqual([?MASK, 1.5, true, null, <<"ok">>], lyn_redact:value([12345, 1.5, true, null, ok], [<<"12345">>])),
    ?assertEqual([<<"12345">>, <<"secret-1">>], lyn_redact:secrets(#{<<"token">> => [12345, <<"secret-1">>, true, 7, <<>>], <<"name">> => <<"x">>})),
    %% At most 50 queries kept, all of them counted
    E = profile(#{path => <<"/many">>}, lyn_response:text(<<"x">>),
                fun() -> [lyn_profiler:record_sql(reports, <<"SELECT ", (integer_to_binary(N))/binary>>, [], 1000, 1) || N <- lists:seq(1, 60)] end),
    ?assertMatch(#{<<"queryCount">> := 60, <<"totalSqlMs">> := 60.0, <<"queries">> := [#{<<"sql">> := <<"SELECT 1">>, <<"connection">> := <<"reports">>} | _]}, E),
    ?assertEqual(50, length(maps:get(<<"queries">>, E))).

%% Requests that end at the same moment are all kept
at_once_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_profiler:clear(),
    Self = self(),
    [spawn(fun() ->
         Req = lyn_request:new(#{path => <<"/p", (integer_to_binary(N))/binary>>}),
         lyn_profiler:start_request(Req),
         receive go -> ok after 200 -> ok end,
         lyn_profiler:finish_request(Req, lyn_response:text(<<>>)),
         Self ! done
     end) || N <- lists:seq(1, 40)],
    [receive done -> ok after 10000 -> error(late) end || _ <- lists:seq(1, 40)],
    ?assertEqual(40, length(lists:usort([maps:get(<<"path">>, E) || E <- lyn_profiler:entries()]))),
    lyn_profiler:clear().

%% The console at another path is still Lyn's own: its sign-in isn't recorded. In production nothing is.
own_pages_and_production_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    Dir = lyn_test:tmp_dir("profiler"),
    Write = fun(F, T) -> P = filename:join(Dir, F), ok = filelib:ensure_dir(P), ok = file:write_file(P, T) end,
    Write("ui/pages/index.lyne", <<"-module(pr_index).\n-page(\"/\").\nindex() -> <h1>Hi</h1>.\n">>),
    Write("ui/pages/bad.lyne", <<"-module(pr_bad).\n-page(\"/bad\").\nbad() -> error(on_purpose).\n">>),
    Write("lyn.json", <<"{\"name\": \"Prof\"}">>),
    try
        lyn_admin:configure(#{prefix => <<"/ops">>}),
        C = lyn_test:new(Dir),
        lyn_profiler:clear(),
        _ = lyn_test:post_json(C, <<"/ops/api/login">>, #{<<"email">> => <<"a">>, <<"password">> => <<"b">>}, #{headers => #{<<"x-lyn-admin">> => <<"1">>}}),
        ?assertEqual([], lyn_profiler:entries()),
        _ = lyn_test:get(C, <<"/bad">>),
        ?assertMatch([#{<<"path">> := <<"/bad">>, <<"status">> := 500, <<"error">> := <<"error:on_purpose", _/binary>>}], lyn_profiler:entries()),
        lyn_profiler:clear(),
        Write("lyn.json", <<"{\"name\": \"Prof\", \"env\": \"production\", \"secret\": \"0123456789abcdef0123456789abcdef\"}">>),
        P = lyn_test:new(Dir),
        ?assertMatch(#{status := 200}, lyn_test:get(P, <<"/">>)),
        ?assertEqual([], lyn_profiler:entries())
    after
        lyn_admin:configure(#{}),
        file:del_dir_r(Dir)
    end.

%% Bodies and answers in every form that isn't the usual one
odd_forms_test() ->
    Body = fun(Text, Type) -> #{<<"params">> := #{<<"body">> := B}} = profile(#{method => <<"POST">>, path => <<"/a">>, body => Text, headers => #{<<"content-type">> => Type}}, lyn_response:text(<<>>)), B end,
    %% JSON that is sent as text is read all the same
    ?assertEqual(#{<<"a">> => 1, <<"password">> => ?MASK}, Body(<<" {\"a\": 1, \"password\": \"hunter2\"}">>, <<"text/plain">>)),
    ?assertEqual([1, #{<<"token">> => ?MASK}], Body(<<"[1, {\"token\": \"t0ken\"}]">>, <<"application/octet-stream">>)),
    ?assertEqual(<<"(3 bytes)">>, Body(<<1, 0, 255>>, <<"application/octet-stream">>)),
    Shown = fun(Text, Type) -> #{<<"response">> := #{<<"preview">> := P}} = profile(#{path => <<"/a">>}, lyn_response:new(Text, 200, #{<<"content-type">> => Type})), P end,
    ?assertEqual(<<"{not json, \"password\": ", ?MASK/binary, "}">>, Shown(<<"{not json, \"password\": \"hunter2\"}">>, <<"application/json">>)),
    ?assertEqual(<<"(4 bytes)">>, Shown(<<16#89, "PNG">>, <<"image/png">>)).

redaction_details_test() ->
    %% Deeper than anybody nests: nothing of it is searched, and nothing of it is shown either
    Deep = lists:foldl(fun(_, Acc) -> #{<<"a">> => Acc} end, #{<<"password">> => <<"hunter2">>}, lists:seq(1, 200)),
    ?assertEqual([], lyn_redact:secrets(Deep)),
    ?assertEqual(nomatch, binary:match(lyn_json:encode(lyn_redact:value(Deep, [])), <<"hunter2">>)),
    ?assertEqual([<<"123456">>, <<"hunter2">>], lyn_redact:secrets(#{<<"password">> => <<"hunter2">>, <<"pin_code_token">> => 123456, <<"token">> => 12, <<"secret">> => <<>>})),
    ?assertEqual(#{<<"x-count">> => <<"5">>, <<"x-list">> => <<"ab">>, <<"x-odd">> => <<>>, <<"cookie">> => ?MASK},
                 lyn_redact:headers(#{<<"x-count">> => 5, <<"x-list">> => ["a", <<"b">>], <<"x-odd">> => {no, text}, <<"cookie">> => <<"a=b">>}, [])),
    %% Text on which the patterns would run for minutes, such as an error that has a whole upload in it: cut before
    Hard = <<"name=\"password\"", (binary:copy(<<"a\n">>, 200000))/binary, "hunter2">>,
    Slow = binary:copy(<<"name=\"a\" xxxxxxxx\n">>, 100000),
    {Us, [Said, _]} = timer:tc(fun() -> [lyn_redact:text(T, []) || T <- [Hard, Slow]] end),
    ?assert(Us < 10000000),
    ?assertEqual({nomatch, true}, {binary:match(Said, <<"hunter2">>), byte_size(Said) < 17000}),
    ?assertMatch({_, _}, binary:match(Said, <<"… (truncated)"/utf8>>)),
    %% (cut in the middle of a character, or of a secret)
    Cut = lyn_redact:text(<<(binary:copy(<<"é"/utf8>>, 8180))/binary, " \"token\": \"hunter2 and so on\""/utf8>>, []),
    ?assertEqual({nomatch, Cut}, {binary:match(Cut, <<"hunt">>), unicode:characters_to_binary(Cut)}),
    %% More `?` in a row than there are columns
    ?assertEqual([1, ?MASK, 3], lyn_redact:bindings(<<"INSERT INTO t (a, password) VALUES (?, ?, ?)">>, [1, <<"x">>, 3], [])).
