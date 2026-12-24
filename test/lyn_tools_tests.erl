-module(lyn_tools_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").
-compile(nowarn_update_literal).

%% The commands, the editor's language server, the component graph on files that aren't tidy, and the helpers that
%% markup uses.

with_dir(Files, Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    try lyn_db:close() catch _:_ -> ok end,
    Dir = lyn_test:tmp_dir("tools é"),
    ok = filelib:ensure_path(Dir),
    maps:foreach(fun(F, Text) -> Path = filename:join(Dir, F), ok = filelib:ensure_dir(Path), ok = file:write_file(Path, Text) end, Files),
    try Fun(Dir)
    after
        try lyn_db:close() catch _:_ -> ok end,
        lyn_state:clear_req(),
        %% (a test after this one that asks for a database would make this project's again)
        lyn_state:delete_global(project, current),
        file:del_dir_r(Dir)
    end.

run(Args) -> lyn_crud_tests:capture(fun() -> lyn_cli:main(Args) end).
has(Text, Out) -> ?assertMatch({_, {_, _}}, {Out, binary:match(Out, Text)}).
files(Dir, Pattern) -> lists:sort([unicode:characters_to_binary(F) || F <- filelib:wildcard(Pattern, Dir)]).

%% ---------------------------------------------------------------------------------------------
%% Commands

%% What `make:...` writes goes where lyn.json says that the app reads it, and `migrate` finds it there
folders_of_the_project_test() ->
    with_dir(#{"lyn.json" => <<"{\"pages\": \"web/ui/pages\", \"components\": \"web/parts\", \"migrations\": \"db/changes\", \"database\": \"db/shop.sqlite\"}">>}, fun(Dir) ->
        [has(<<"Created ">>, run([C, N, Dir])) || {C, N} <- [{"make:page", "Reports"}, {"make:component", "badge"}, {"make:migration", "create_items"}]],
        ?assertEqual({[<<"web/ui/pages/reports.lyne">>], [<<"web/parts/badge.lyne">>], []}, {files(Dir, "web/ui/pages/*"), files(Dir, "web/parts/*"), files(Dir, "database/**/*")}),
        ?assertMatch([<<"db/changes/", _/binary>>], files(Dir, "db/changes/*.sql")),
        has(<<"[ ] ">>, run(["migrate:status", Dir])),
        has(<<"Migrated batch 1: [<<\"">>, run(["migrate", Dir])),
        has(<<"[x] ">>, run(["migrate:status", Dir])),
        ?assert(lists:member(<<"items">>, lyn_db:tables())),
        has(<<"create_items">>, run(["migrate:rollback", "--steps", "1", Dir])),
        ?assertNot(lists:member(<<"items">>, lyn_db:tables())),
        has(<<"Migrated batch 1: [<<">>, run(["migrate", Dir])),
        has(<<"Migrated batch 1: []">>, binary:replace(run(["migrate", Dir]), <<"batch 2">>, <<"batch 1">>))
    end).

%% What `build` makes starts the app it was built from, whatever folder it is started from (as a service manager does)
built_server_test() ->
    with_dir(#{"bin/lyne" => <<"#!/bin/sh\necho \"in $(pwd): $*, $LYN_ENV\"\n">>}, fun(Lyn) ->
        ok = file:change_mode(filename:join(Lyn, "bin/lyne"), 8#755),
        App = filename:join(Lyn, "my \"shop\" $HOME é"),
        ok = filelib:ensure_dir(filename:join(App, "ui/pages/x")),
        ok = file:write_file(filename:join(App, "ui/pages/index.lyne"), <<"-page(\"/\").\nindex() -> <p>x</p>.\n">>),
        Was = os:getenv("LYN_PACKAGE_ROOT"),
        os:putenv("LYN_PACKAGE_ROOT", Lyn),
        try
            [begin
                 has(<<"Built 1 modules">>, run(["build", App | Out])),
                 Port = open_port({spawn_executable, Server}, [{args, ["--port=81"]}, {cd, "/"}, exit_status, binary, stderr_to_stdout]),
                 Said = said(Port, <<>>),
                 has(<<"serve --prod --port=81, prod\nexit 0">>, Said),
                 has(<<"/my \"shop\" $HOME é: serve"/utf8>>, Said)
             end || {Out, Server} <- [{[], filename:join(App, "dist/server")}, {["--out", filename:join(Lyn, "elsewhere")], filename:join(Lyn, "elsewhere/server")}]]
        after
            case Was of false -> os:unsetenv("LYN_PACKAGE_ROOT"); _ -> os:putenv("LYN_PACKAGE_ROOT", Was) end
        end
    end).

said(Port, Acc) ->
    receive
        {Port, {data, D}} -> said(Port, <<Acc/binary, D/binary>>);
        {Port, {exit_status, S}} -> <<Acc/binary, "exit ", (integer_to_binary(S))/binary>>
    after 20000 -> error({still_running, Acc}) end.

commands_test() ->
    with_dir(#{"lyn.json" => <<"{}">>, "ui/pages/index.lyne" => <<"-page(\"/\").\nindex() -> <p>x</p>.\n">>}, fun(Dir) ->
        [has(<<"Usage: lyne <command>">>, run(A)) || A <- [[], ["help"], ["--help"], ["-h"]]],
        [has(<<"Lyn Erlang v">>, run(A)) || A <- [["version"], ["--version"]]],
        has(<<"Checked 1 .lyne and .lerl files: 0 problems.">>, run(["check", Dir])),
        Out = filename:join(Dir, "out"),
        [begin has(<<"Built 1 modules">>, run(["build", Dir | O])), ?assertMatch({ok, _}, file:read_file(filename:join(Out, "server"))), ok = file:del_dir_r(Out) end || O <- [["--out", Out], ["--out=out"]]],
        %% In the folder that it was started from
        os:putenv("LYN_CALLER_CWD", Dir),
        Saved = lyn_schedule:tasks(),
        lyn_schedule:clear(),
        try
            has(<<"Checked 1 .lyne and .lerl files">>, run(["check"])),
            has(<<"Executed 0 scheduled tasks">>, run(["schedule:run"])),
            ok = lyn_schedule:register(<<"tools">>, <<"* * * * *">>, fun() -> ok end),
            has(<<"Executed 1 scheduled tasks">>, run(["schedule:run"]))
        after
            os:unsetenv("LYN_CALLER_CWD"),
            lyn_schedule:clear(),
            [lyn_state:put_global(schedule_tasks, N, T) || #{name := N} = T <- Saved]
        end,
        %% Those that go on until they are stopped
        Until = fun(Args, Text) ->
            Me = self(),
            {Pid, Ref} = spawn_monitor(fun() -> group_leader(leader(Me), self()), lyn_cli:main(Args) end),
            Said = receive_until(Text, <<>>),
            exit(Pid, kill),
            receive {'DOWN', Ref, process, Pid, _} -> ok end,
            Said
        end,
        _ = Until(["queue:work", "--queue", "mail", Dir], <<"Working queue 'mail'">>),
        [_, Rest] = binary:split(Until(["dev", "--port=0", "--host", "127.0.0.1", Dir], <<"hot reload: on)">>), <<"Listening on http://127.0.0.1:">>),
        ?assertNotEqual({0, []}, string:to_integer(Rest)),
        _ = Until(["serve", "--port", "0", "--host=127.0.0.1", Dir], <<"hot reload: off)">>)
    end).

leader(Owner) -> spawn(fun() -> leader_loop(Owner) end).
leader_loop(Owner) ->
    receive
        {io_request, From, Ref, Request} ->
            case Request of
                {put_chars, Enc, C} -> Owner ! {said, unicode:characters_to_binary(C, Enc)};
                {put_chars, Enc, M, F, A} -> Owner ! {said, unicode:characters_to_binary(apply(M, F, A), Enc)};
                _ -> ok
            end,
            From ! {io_reply, Ref, ok},
            leader_loop(Owner)
    end.

receive_until(Text, Acc) ->
    case binary:match(Acc, Text) of
        nomatch -> receive {said, T} -> receive_until(Text, <<Acc/binary, T/binary>>) after 10000 -> error({not_said, Text, Acc}) end;
        _ -> Acc
    end.

%% ---------------------------------------------------------------------------------------------
%% The language server, as an editor talks to it

language_server_test_() ->
    {timeout, 60, fun() ->
        {ok, _} = application:ensure_all_started(lyn),
        Uri = <<"file:///tmp/some%20app/ui/p.lyne">>,
        Doc = fun(M, Extra) -> #{<<"method">> => M, <<"params">> => Extra#{<<"textDocument">> => #{<<"uri">> => Uri}}} end,
        Good = <<"-component.\ncard(#{<<\"é\">> := E}) ->\n    N = state(0),\n    <p>{N}{E}</p>.\n"/utf8>>,
        At = fun(L, C) -> #{<<"position">> => #{<<"line">> => L, <<"character">> => C}} end,
        Answers = talk([
            #{<<"id">> => 1, <<"method">> => <<"initialize">>}, #{<<"method">> => <<"initialized">>},
            #{<<"method">> => <<"textDocument/didOpen">>, <<"params">> => #{<<"textDocument">> => #{<<"uri">> => Uri, <<"text">> => <<"-component.\ncard() -> <p>.\n">>}}},
            Doc(<<"textDocument/didChange">>, #{<<"contentChanges">> => [#{<<"text">> => <<"junk">>}, #{<<"text">> => Good}]}),
            <<"not json">>,
            (Doc(<<"textDocument/hover">>, At(2, 9)))#{<<"id">> => 2}, (Doc(<<"textDocument/hover">>, At(3, 1)))#{<<"id">> => 3}, (Doc(<<"textDocument/hover">>, At(99, 0)))#{<<"id">> => 4},
            (Doc(<<"textDocument/documentSymbol">>, #{}))#{<<"id">> => 5}, (Doc(<<"textDocument/completion">>, #{}))#{<<"id">> => 6},
            #{<<"id">> => 7, <<"method">> => <<"shutdown">>}, #{<<"method">> => <<"exit">>}
        ]),
        [Init, Bad, Fine | Rest] = Answers,
        ?assertMatch(#{<<"id">> := 1, <<"result">> := #{<<"capabilities">> := #{<<"hoverProvider">> := true}}}, Init),
        ?assertMatch(#{<<"method">> := <<"textDocument/publishDiagnostics">>, <<"params">> := #{<<"uri">> := Uri, <<"diagnostics">> := [#{<<"severity">> := 1, <<"range">> := #{<<"start">> := #{<<"line">> := 2}}}]}}, Bad),
        ?assertMatch(#{<<"params">> := #{<<"diagnostics">> := []}}, Fine),
        ?assertMatch([#{<<"id">> := 2, <<"result">> := #{<<"contents">> := #{<<"value">> := <<"**`state(Initial)`**", _/binary>>}}}, #{<<"id">> := 3, <<"result">> := null}, #{<<"id">> := 4, <<"result">> := null},
                      #{<<"id">> := 5, <<"result">> := [#{<<"name">> := <<"card">>, <<"kind">> := 12, <<"range">> := #{<<"start">> := #{<<"line">> := 1}}}]}, #{<<"id">> := 6, <<"result">> := [_ | _]}, #{<<"id">> := 7, <<"result">> := null}], Rest),
        %% Every word that has a completion of its own, or an attribute, has an explanation
        [?assertMatch({W, <<"**`", _/binary>>}, {W, lyn_lsp:hover_doc(W)}) || W <- [<<"live">>, <<"context">>, <<"call">>, <<"navigate">>, <<"can">>, <<"page">>, <<"route">>, <<"admin">>, <<"rpc">>, <<"auth">>, <<"permission">>, <<"rate_limit">>, <<"middleware">>]],
        %% The end of the input, or a header without a length, ends it
        ?assertEqual([], talk([]))
    end}.

talk(Messages) ->
    In = iolist_to_binary([begin B = case M of _ when is_binary(M) -> M; _ -> lyn_json:encode(M#{<<"jsonrpc">> => <<"2.0">>}) end,
                                 [<<"Content-Type: x\r\ncontent-length: ">>, integer_to_binary(byte_size(B)), <<"\r\n\r\n">>, B] end || M <- Messages]),
    Me = self(),
    {Pid, Ref} = spawn_monitor(fun() -> group_leader(spawn(fun() -> stdio(In, <<>>, Me) end), self()), ok = lyn_lsp:start(), group_leader() ! done end),
    Out = receive {stdio, O} -> O after 20000 -> error(no_answer) end,
    receive {'DOWN', Ref, process, Pid, Why} -> ?assertEqual(normal, Why) end,
    frames(Out).

frames(<<>>) -> [];
frames(Out) ->
    [<<"Content-Length: ", N/binary>>, Rest] = binary:split(Out, <<"\r\n\r\n">>),
    Size = binary_to_integer(N),
    <<Body:Size/binary, More/binary>> = Rest,
    [lyn_json:decode(Body) | frames(More)].

%% Standard input and output: this text comes in, what goes out is kept
stdio(In, Out, Owner) ->
    receive
        done -> Owner ! {stdio, Out};
        {io_request, From, Ref, Request} ->
            {Answer, In1, Out1} = case Request of
                {setopts, _} -> {ok, In, Out};
                {get_line, _, _} when In =:= <<>> -> {eof, In, Out};
                {get_line, _, _} -> [Line, Rest] = binary:split(In, <<"\n">>), {<<Line/binary, "\n">>, Rest, Out};
                {get_chars, _, _, N} -> <<Part:N/binary, Rest/binary>> = In, {Part, Rest, Out};
                {put_chars, latin1, C} -> {ok, In, <<Out/binary, (iolist_to_binary(C))/binary>>}
            end,
            From ! {io_reply, Ref, Answer},
            stdio(In1, Out1, Owner)
    end.

%% ---------------------------------------------------------------------------------------------
%% The component graph

graph_test() ->
    with_dir(#{
        "lyn.json" => <<"{\"bootstrap\": \"app/bootstrap.erl\"}">>,
        "app/bootstrap.erl" => <<"-module(bootstrap).\n-export([init/1]).\ninit(_) -> lyn:provide(<<\"user\">>, x), lyn_context:use_context(<<\"theme\">>, dark, a), lyn:provide(foo(), 1), lyn:title(<<\"t\">>), ok.\nfoo() -> <<\"x\">>.\n">>,
        "ui/pages/layout.lyne" => <<"-module(t_layout).\n-layout.\nlayout(#{<<\"children\">> := C}) -> <div>{C}</div>.\n">>,
        "ui/pages/index.lyne" => <<"-module(t_index).\n-page(\"/\").\nindex() ->\n    <main>{card(#{<<\"title\">> => <<\"a\">>, size => 1})}{t_parts:badge(#{<<\"label\">> => <<\"b\">>})}<Card title=\"x\" /></main>.\n\n"
                                   "-component.\ncard(Props) ->\n    T = maps:get(<<\"title\">>, Props), S = maps:get(size, Props, 5), F = maps:find(<<\"found\">>, Props), #{<<\"taken\">> := K} = Props,\n"
                                   "    S2 = maps:get(size, Props), D = Props.dotted, H = maps:is_key(<<\"key\">>, Props), U = maps:get(T, #{}, 1),\n    <p>{T}{S}{S2}{K}{D}{U}{case {F, H} of {error, _} -> 1; _ -> 2 end}</p>.\n">>,
        "ui/pages/bare.lyne" => <<"-module(t_bare).\n-page(\"/bare\").\n-page(#{path => \"/bare\", layout => false}).\nbare(_) -> <p>x</p>.\n">>,
        "ui/pages/not_found.lyne" => <<"-module(t_nf).\n-not_found.\nnf(#{<<\"path\">> := P} = Props) -> <p>{P}{maps:get(<<\"path\">>, Props, 1)}</p>.\n">>,
        "ui/components/parts.lyne" => <<"-module(t_parts).\n-component.\nbadge(#{<<\"label\">> := L}) -> <b>{L}</b>.\n\n-component.\nplain(_) -> <i>x</i>.\n\n-component.\ntwo(First, SecondOne) -> <i>{First}{SecondOne}</i>.\n">>,
        "ui/components/broken.lyne" => <<"-module(t_broken).\n-component.\nbroken() ->\n    <p>.\n">>,
        "ui/components/alien.lyne" => <<"-module(t_alien).\n%% caf", 233, "\n">>
    }, fun(Dir) ->
        #{<<"components">> := Cs, <<"contexts">> := Contexts, <<"problems">> := Problems} = lyn_json:decode(lyn_json:encode(lyn_graph:build(lyn_config:load(Dir)))),
        C = fun(Id) -> [X] = [X || #{<<"id">> := I} = X <- Cs, I =:= Id], X end,
        Props = fun(Id) -> [{N, R, D} || #{<<"name">> := N, <<"required">> := R, <<"default">> := D} <- maps:get(<<"props">>, C(Id))] end,
        %% A prop is needed if any use of it needs it and none has a default
        ?assertEqual([{<<"title">>, true, null}, {<<"size">>, false, <<"5">>}, {<<"found">>, false, null}, {<<"taken">>, true, null}, {<<"dotted">>, false, null}, {<<"key">>, false, null}],
                     [P || P <- Props(<<"t_index:card">>)]),
        ?assertEqual([[], [{<<"first">>, true, null}, {<<"secondOne">>, true, null}], [{<<"path">>, false, <<"1">>}]], [Props(I) || I <- [<<"t_parts:plain">>, <<"t_parts:two">>, <<"t_nf:nf">>]]),
        ?assertEqual([{<<"t_index:card">>, [<<"title">>, <<"size">>]}, {<<"t_parts:badge">>, [<<"label">>]}, {<<"t_index:card">>, [<<"title">>]}],
                     [{I, P} || #{<<"component">> := I, <<"props">> := P} <- maps:get(<<"renders">>, C(<<"t_index:index">>))]),
        ?assertMatch(#{<<"kind">> := <<"page">>, <<"route">> := <<"/*">>}, C(<<"t_nf:nf">>)),
        ?assertMatch([#{<<"key">> := <<"theme">>}, #{<<"key">> := <<"user">>}], lists:sort(fun(#{<<"key">> := A}, #{<<"key">> := B}) -> A =< B end, Contexts)),
        ?assertMatch([{<<"ui/components/alien.lyne">>, 2, <<"The file isn't UTF-8 text", _/binary>>},
                      {<<"ui/components/broken.lyne">>, 5, <<"Unterminated JSX", _/binary>>},
                      {<<"ui/pages/bare.lyne">>, _, <<"-page stands twice", _/binary>>}],
                     lists:sort([{F, L, M} || #{<<"file">> := F, <<"line">> := L, <<"message">> := M} <- Problems]))
    end).

%% ---------------------------------------------------------------------------------------------
%% Helpers in markup

helpers_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    ?assertEqual([100, 105, 0, 501, 502, 502], [lyn_ui:z_index(sticky), lyn_ui:z_index("sticky", 5), lyn_ui:z_index(<<"none">>), lyn_ui:z_index_next(modal), lyn_ui:z_index_next(<<"modal">>), lyn_ui:z_index_current(modal)]),
    ?assertEqual([false, true, 501, false, 300], [lyn_ui:z_index_release(modal, 7), lyn_ui:z_index_release(modal, 502), lyn_ui:z_index_current(modal), lyn_ui:z_index_release(toast, 1), lyn_ui:z_index_current(overlay)]),
    ok = lyn_ui:z_reset(),
    ?assertEqual(500, lyn_ui:z_index_current(modal)),
    ?assertEqual([<<"1,235">>, <<"-1,234.50">>, <<"1.234.567,9">>, <<"12">>, <<"3">>, <<"0">>, <<"0">>, <<"999">>],
                 [lyn_ui:number_format(1234.5), lyn_ui:number_format(-1234.5, 2), lyn_ui:number_format(1234567.89, 1, <<",">>, "."), lyn_ui:number_format(<<"12">>), lyn_ui:number_format(<<"2.7">>), lyn_ui:number_format(<<"x">>), lyn_ui:number_format(nil), lyn_ui:number_format(999, -1)]),
    ?assertEqual([<<"tea-cake">>, <<"general">>, <<"Created At">>, <<"First Name">>, <<>>], [lyn_ui:slugify(<<" Tea & Cake! ">>), lyn_ui:slugify("žž"), lyn_ui:humanize(created_at), lyn_ui:humanize(<<"firstName">>), lyn_ui:humanize(<<"--">>)]),
    ?assertEqual([<<"%">>, <<"0x00ff">>, <<"FF 17 2.500000">>, <<"ab  |  ab">>, <<"\"a\"1">>, <<"1,2,3,4">>, <<"0-">>, <<"plain">>],
                 [lyn_ui:sprintf(<<"%%">>), lyn_ui:sprintf(<<"0x%04x">>, 255), lyn_ui:sprintf(<<"%X %o %f">>, 255, 15, <<"2.5">>), lyn_ui:sprintf(<<"%-4s|%4s">>, <<"ab">>, "ab"), lyn_ui:sprintf(<<"%q%d">>, a, true),
                  lyn_ui:sprintf(<<"%s,%s,%s,%s">>, 1, 2, 3, 4), lyn_ui:sprintf(<<"%d-%s">>, <<"x">>), lyn_ui:sprintf(plain)]),
    ?assertEqual([undefined, undefined, #{<<"a">> => 1}, <<"{\"a\":1}">>], [lyn_ui:json_decode(<<"null">>), lyn_ui:json_decode(<<"{">>), lyn_ui:json_decode("{\"a\":1}"), lyn_ui:json_encode(#{a => 1})]),
    ?assertEqual([true, true, false, true, false, 3, <<"a%20%C3%A9">>, <<"&lt;">>], [lyn_ui:str_contains(<<"abc">>, <<>>), lyn_ui:str_contains(abc, "b"), lyn_ui:str_contains(<<"a">>, <<"b">>), lyn_ui:str_starts_with(<<"abc">>, <<"ab">>),
                 lyn_ui:str_ends_with(<<"c">>, <<"bc">>), lyn_ui:strlen(<<"aé"/utf8>>), lyn_ui:rawurlencode(<<"a é"/utf8>>), lyn_ui:escape_html(<<"<">>)]),
    ?assertEqual({<<"a">>, <<"É"/utf8>>, <<"é"/utf8>>, <<"7">>}, {lyn_ui:trim(<<" a ">>), lyn_ui:strtoupper(<<"é"/utf8>>), lyn_ui:strtolower(<<"É"/utf8>>), lyn_ui:to_string(7)}),
    ?assertEqual(false, lyn_ui:is_allowed(<<"x">>)),
    ?assertEqual(<<"a b">>, iolist_to_binary(lyn_ui:classes([<<"a">>, {<<"b">>, true}, {<<"c">>, false}]))),
    lyn_state:clear_req().

%% Data as JSON: every key and value that Erlang has becomes one that JSON has
json_test() ->
    ?assertEqual(<<"{\"1\":null,\"ž\":[1,2.5],\"a\":true}"/utf8>>, iolist_to_binary(ordered(#{1 => nil, "ž" => {1, 2.5}, a => true}))),
    ?assertMatch({ok, #{<<"p">> := <<"<0.", _/binary>>, <<"{1,2}">> := <<"<b>">>, <<"x�"/utf8>> := <<"�"/utf8>>}},
                 lyn_json:decode_safe(lyn_json:encode(#{p => self(), {1, 2} => lyn_raw_html:new(<<"<b>">>), <<"x", 255>> => <<195>>}))),
    ?assertEqual({ok, <<"ž"/utf8>>}, lyn_json:decode_safe("\"ž\"")),
    ?assertEqual([true, false, true, true], [lyn_json:within_depth(B, 2) || B <- [<<"[[]]">>, <<"[[[]]]">>, <<"\"[[[\\\"[\"">>, <<"\"[[[[">>]]).

ordered(Map) ->
    #{} = Decoded = lyn_json:decode(lyn_json:encode(Map)),
    [<<"{">>, lists:join(<<",">>, [[<<"\"">>, K, <<"\":">>, lyn_json:encode(maps:get(K, Decoded))] || K <- [<<"1">>, <<"ž"/utf8>>, <<"a">>]]), <<"}">>].

%% Where links lead
paths_test() ->
    with_dir(#{"in/a.txt" => <<"a">>, "out/b.txt" => <<"b">>}, fun(Dir) ->
        In = filename:join(Dir, "in"),
        ok = file:make_symlink("../out", filename:join(In, "up")),
        ok = file:make_symlink("a.txt", filename:join(In, "same")),
        ok = file:make_symlink("loop", filename:join(In, "loop")),
        ?assertMatch({ok, _}, lyn_path:inside(In, "a.txt")),
        ?assertEqual(lyn_path:inside(In, "a.txt"), lyn_path:inside(In, "same")),
        ?assertEqual(lyn_path:inside(In, "a.txt"), lyn_path:inside(In, "./a.txt")),
        [?assertEqual({P, error}, {P, lyn_path:inside(In, P)}) || P <- ["up/b.txt", "../out/b.txt", "loop", "none", ".", "../in-other"]],
        ?assertEqual(error, lyn_path:inside(filename:join(Dir, "none"), "a.txt"))
    end).

%% ---------------------------------------------------------------------------------------------
%% Functions called from outside

calls_test() ->
    with_dir(#{
        "ui/pages/index.lyne" => <<"-module(t_calls).\n-page(\"/\").\nindex() ->\n    N = state(0),\n    <p onClick={fun() -> N := add(1, 2) end}>{N}</p>.\n\n-rpc.\nadd(A, B) -> A + B.\n\n-rpc.\nhidden(A) -> A.\n\n"
                                   "-service(\"away\").\n-rpc.\nfar(A) -> A.\n\n-admin(#{title => <<\"T\">>}).\nfix(DryRun, _Now) -> DryRun.\n\n-route({get, \"/three\"}).\nthree(P, _Req, X) -> #{<<\"p\">> => P, <<\"x\">> => X}.\n\n-route({get, \"/none\"}).\nnone() -> 1.\n">>
    }, fun(Dir) ->
        C = #{project := #{config := Cfg}} = lyn_test:new(Dir),
        lyn_state:put_req(config, Cfg),
        Req = lyn_request:new(#{}),
        ?assertEqual([{ok, 3}, {error, 404, <<"Not found">>, #{}}, {error, 404, <<"Not found">>, #{}}, {error, 400, <<"This function takes 2 argument(s)">>, #{}}],
                     [lyn_server_registry:dispatch_rpc(F, A, Req) || {F, A} <- [{<<"t_calls:add">>, [1, 2]}, {"t_calls:hidden", [1]}, {{no, name}, []}, {'t_calls:add', [1]}]]),
        ?assertMatch({exception, error, badarith, _}, lyn_server_registry:dispatch_rpc(<<"t_calls:add">>, [1, a], Req)),
        ?assertError(badarith, lyn_server_registry:respond(browser, <<"t_calls:add">>, [1, a], Req)),
        Names = fun(L) -> lists:sort([F || #{fqn := <<"t_calls:", _/binary>> = F} <- L]) end,
        ?assertEqual({[<<"t_calls:add">>], [<<"t_calls:fix">>]}, {Names(lyn_server_registry:all_rpc_fns()), Names(lyn_server_registry:all_admin_fns())}),
        ?assertEqual([<<"/none">>, <<"/three">>], lists:sort([P || #{fqn := <<"t_calls:", _/binary>>, route := #{path := P}} <- lyn_server_registry:all_endpoints()])),
        %% Named arguments, for the Admin Console
        Fix = lyn_server_registry:get_fn(<<"t_calls:fix">>),
        ?assertEqual([[1, 2], [3, undefined]], [lyn_server_registry:args_from_map(Fix, M) || M <- [#{<<"dry_run">> => 1, <<"now">> => 2}, #{<<"DryRun">> => 3}]]),
        %% As many arguments as the endpoint takes
        ?assertMatch([#{json := #{<<"p">> := #{}, <<"x">> := null}}, #{json := 1}], [maps:with([json], lyn_test:get(C, P)) || P <- [<<"/three?a=1">>, <<"/none">>]] ),
        %% Only the service that the signature names, and only its own functions
        ?assertEqual([404, 404, 404], [(lyn_server_registry:respond(V, F, [1], Req))#lyn_res.status || {V, F} <- [{service, <<"t_calls:far">>}, {service, <<"t_calls:add">>}, {service, 5}]]),
        lyn_state:put_req(service_target, <<"away">>),
        ?assertEqual(200, (lyn_server_registry:respond(service, <<"t_calls:far">>, [1], Req))#lyn_res.status),
        %% A function of a service that is somewhere else is asked there; when nobody answers, the caller hears so
        lyn_service:register(<<"away">>, <<"http://127.0.0.1:1">>),
        try ?assertMatch({error, 502, _, _}, lyn_server_registry:invoke(lyn_server_registry:get_fn(<<"t_calls:far">>), [1], Req))
        after lyn_state:delete_global(services, <<"away">>) end
    end).

%% State that a browser can't have stops the render: a closure, markup made on the server, or data without end
browser_state_test() ->
    Deep = lists:foldl(fun(_, A) -> [A] end, 1, lists:seq(1, 80)),
    Kept = fun(V) -> try lyn_component_context:state(1, <<"v">>, V) catch error:E -> element(1, E) end end,
    ?assertEqual([unsafe_browser_state, unsafe_browser_state, unsafe_browser_state, browser_state_too_deep, unsafe_browser_state], [Kept(V) || V <- [fun() -> ok end, [#{a => fun() -> ok end}], lyn_raw_html:new(<<"<b>">>), Deep, #{<<"h">> => lyn_html:new_handler(<<"i">>, 1)}]]).

%% ---------------------------------------------------------------------------------------------
%% The database's connection

connection_test() ->
    with_dir(#{"lyn.json" => <<"{\"database\": \"db/a.sqlite\"}">>}, fun(Dir) ->
        ok = filelib:ensure_dir(filename:join([Dir, "db", "x"])),
        Pid = lyn_db:connection(),
        ?assertEqual(Pid, lyn_db:connection()),
        {ok, Pid2} = lyn_db:connect(filename:join([Dir, "db", "a.sqlite"])),
        ok = lyn_db:exec_raw(<<"CREATE TABLE t (id INTEGER)">>),
        %% It died: the next query opens the same file again
        MRef = monitor(process, Pid2),
        unlink(Pid2),
        exit(Pid2, kill),
        receive {'DOWN', MRef, _, _, _} -> ok end,
        ?assertEqual([<<"t">>], lyn_db:tables()),
        ?assertEqual(true, lyn_db:is_connected()),
        %% Transactions inside each other: the inner one alone is undone
        lyn_db:transaction(fun() ->
            lyn_db:execute(<<"INSERT INTO t VALUES (1)">>, []),
            ?assertThrow(stop, lyn_db:transaction(fun() -> lyn_db:execute(<<"INSERT INTO t VALUES (2)">>, []), throw(stop) end)),
            ?assertEqual(inner, lyn_db:transaction(fun() -> lyn_db:execute(<<"INSERT INTO t VALUES (3)">>, []), inner end))
        end),
        ?assertEqual([1, 3], [N || #{<<"id">> := N} <- lyn_db:query(<<"SELECT id FROM t ORDER BY id">>)]),
        ?assertThrow(stop, lyn_db:transaction(fun() -> lyn_db:execute(<<"DELETE FROM t">>, []), throw(stop) end)),
        ?assertEqual(2, length(lyn_db:query(<<"SELECT id FROM t">>))),
        %% A file that can't be opened
        Trap = process_flag(trap_exit, true),
        ok = file:make_dir(filename:join(Dir, "folder.sqlite")),
        ?assertError({sql_error, 14, <<"unable to open database file">>, <<"open">>}, lyn_db:connect(broken, filename:join(Dir, "folder.sqlite"))),
        process_flag(trap_exit, Trap)
    end).
