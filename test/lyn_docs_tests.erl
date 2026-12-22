-module(lyn_docs_tests).
-include_lib("eunit/include/eunit.hrl").

%% What the guides show must work: each Erlang block is compiled and checked as `lyne check` does, the modules of one
%% guide as one project. A block that isn't a module is the body of a function. JSON must parse, links must lead
%% somewhere. (The block that needs Cowboy, which Lyn doesn't bring, is only parsed: see lyn_host_servers_tests.)

guides() -> ["README.md", "SECURITY.md", "llms.txt" | filelib:wildcard("docs/*.md")].

erlang_blocks_test_() ->
    {timeout, 120, fun() ->
        application:ensure_all_started(lyn),
        Problems = lists:flatmap(fun problems/1, guides()),
        [?debugFmt("~ts", [P]) || P <- Problems],
        ?assertEqual([], Problems)
    end}.

problems(Guide) ->
    Blocks = blocks(Guide, "erlang"),
    Dir = lyn_test:tmp_dir("docs"),
    Write = fun(Name, Text) ->
        Path = filename:join([Dir, "ui", Name ++ ".lyne"]),
        ok = filelib:ensure_dir(Path),
        ok = file:write_file(Path, Text)
    end,
    ok = filelib:ensure_path(Dir),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{}">>),
    try
        [write(Write, N, B) || {N, B} <- lists:enumerate(Blocks), binary:match(B, <<"cowboy_router">>) =:= nomatch],
        #{errors := Found} = lyn_project:check_all(Dir),
        [io_lib:format("~ts: ~ts", [Guide, lyn_compile_error:format(E)]) || {_, E} <- Found]
    after
        file:del_dir_r(Dir)
    end.

write(Write, N, Block) ->
    case re:run(Block, <<"^-module\\(([a-z_]+)\\)">>, [{capture, [1], list}]) of
        {match, [Mod]} -> Write(Mod, Block);
        nomatch ->
            Name = "fragment_" ++ integer_to_list(N),
            Write(Name, ["-module(", Name, ").\n\nrun() ->\n", Block])
    end.

json_blocks_test() ->
    [?assertMatch({_, _, {ok, _}}, {Guide, B, lyn_json:decode_safe(B)}) || Guide <- guides(), B <- blocks(Guide, "json")].

links_test() ->
    Missing = [{Guide, Link} || Guide <- guides(), Link <- links(Guide), not filelib:is_regular(filename:join(filename:dirname(Guide), Link))],
    ?assertEqual([], Missing).

%% Every guide is listed, in the index and for machines
index_test() ->
    Guides = [filename:basename(F) || F <- filelib:wildcard("docs/*.md"), filename:basename(F) =/= "README.md"],
    ?assertEqual([], Guides -- links("docs/README.md")),
    ?assertEqual([], Guides -- [filename:basename(L) || L <- links("llms.txt")]).

links(Guide) ->
    {ok, Text} = file:read_file(Guide),
    case re:run(Text, <<"\\]\\(([^)#:]+)\\)">>, [global, {capture, [1], list}]) of
        {match, L} -> lists:append(L);
        nomatch -> []
    end.

blocks(Guide, Lang) ->
    {ok, Text} = file:read_file(Guide),
    case re:run(Text, ["```", Lang, "\\n(.*?)\\n```"], [global, dotall, {capture, [1], binary}]) of
        {match, L} -> [<<B/binary, "\n">> || [B] <- L];
        nomatch -> []
    end.

%% ---------------------------------------------------------------------------------------------
%% What Studio and the Admin Console show: their samples, and the functions that their texts name

-define(ADMIN, #{<<"x-lyn-admin">> => <<"1">>}).

section(Id) ->
    [Html] = [H || #{<<"id">> := I, <<"html">> := H} <- maps:get(<<"sections">>, lyn_port_info:admin_docs()), I =:= Id],
    Html.

%% The <pre> blocks of a section of the docs
samples(Id) ->
    {match, L} = re:run(section(Id), <<"<pre[^>]*>(.*?)</pre>">>, [global, dotall, {capture, [1], binary}]),
    [text(B) || [B] <- L].

text(Html) ->
    lists:foldl(fun({A, B}, T) -> binary:replace(T, A, B, [global]) end, re:replace(Html, <<"<[^>]+>">>, <<>>, [global, {return, binary}]),
                [{<<"&lt;">>, <<"<">>}, {<<"&gt;">>, <<">">>}, {<<"&quot;">>, <<"\"">>}, {<<"&#39;">>, <<"'">>}, {<<"&amp;">>, <<"&">>}]).

all_samples() ->
    #{<<"emptyCode">> := Empty, <<"groupSnippet">> := Group} = lyn_port_info:admin_text(),
    %% (as the page fills it in, for a group with a quote in its name)
    Filled = lists:foldl(fun({K, V}, T) -> binary:replace(T, <<"{", K/binary, "}">>, V, [global]) end, Group,
        [{<<"nameJson">>, <<"\"The \\\"A\\\" team\"">>}, {<<"name">>, <<"The \"A\" team">>}, {<<"iconJson">>, <<"\"users\"">>}, {<<"order">>, <<"3">>},
         {<<"descriptionJson">>, <<"\"Who is in it\"">>}, {<<"slugIdent">>, <<"the_a_team">>}, {<<"slug">>, <<"the-a-team">>}, {<<"nextOrder">>, <<"4">>}]),
    ?assertEqual(nomatch, re:run(Filled, <<"\\{[a-zA-Z]+\\}">>)),
    [{<<"emptyCode">>, Empty}, {<<"groupSnippet">>, Filled} |
     [{<<Id/binary, " ", (integer_to_binary(N))/binary>>, S} || #{<<"id">> := Id, <<"html">> := H} <- maps:get(<<"sections">>, lyn_port_info:admin_docs()),
      binary:match(H, <<"<pre">>) =/= nomatch, {N, S} <- lists:enumerate(samples(Id))]].

%% A sample as modules: what stands in init/1 of app/bootstrap.erl (calls that end with a comma), a value, markup, or
%% the functions of a .lyne file
modules(<<"-module(", _/binary>> = Sample) -> [Sample];
modules(Sample) ->
    Parts = [P || P <- re:split(Sample, <<"\n\n+">>), not comment(P)],
    {Calls, Code} = lists:partition(fun(P) -> starts(P, <<"lyn_">>) end, Parts),
    Rest = iolist_to_binary(lists:join(<<"\n\n">>, Code)),
    [["-module(calls).\n\ninit() ->\n", lists:join(<<"\n">>, Calls), "\n    ok.\n"] || Calls =/= []] ++
    case Code of
        [] -> [];
        _ ->
            case {starts(Rest, <<"<">>), starts(Rest, <<"#{">>) orelse starts(Rest, <<"[">>)} of
                {true, _} -> [["-module(markup).\n\n-rpc.\ndelete_task(Id) -> Id.\n\n-component.\nsprint_analytics_card(#{<<\"projectId\">> := P}) -> <b>{P}</b>.\n\n",
                                  "-component.\nmarkup(#{<<\"task\">> := Task, <<\"projectId\">> := ProjectId}) ->\n<section>", re:replace(Rest, <<"%%[^\n]*\n">>, <<>>, [global]), "</section>.\n"]];
                {_, true} -> [["-module(value).\n\nvalue() ->\n", Rest, "\n"]];
                _ -> [["-module(functions).\n\n", Rest, "\n"]]
            end
    end.

comment(P) -> without_comments(P) =:= <<>>.
starts(P, With) -> string:prefix(without_comments(P), With) =/= nomatch.
without_comments(P) -> string:trim(re:replace(P, <<"^\\s*%[^\n]*(\n|$)">>, <<>>, [global, multiline, {return, binary}])).

page_samples_test_() ->
    {timeout, 120, fun() ->
        application:ensure_all_started(lyn),
        Samples = [S || {_, T} = S <- all_samples(), not starts(T, <<"erl ">>)],
        ?assert(length(Samples) >= 18),
        ?assertEqual([], lists:append([compile_problems(N, modules(T)) || {N, T} <- Samples])),
        %% (the check does find what isn't there)
        ?assertMatch([_], compile_problems(<<"x">>, modules(<<"lyn_admin:groop(<<\"a\">>, #{}),">>))),
        ?assertMatch([_ | _], compile_problems(<<"x">>, modules(<<"-admin(#{group => \"A\"}).\nf() -> no_such_function().">>)))
    end}.

compile_problems(Sample, Modules) ->
    Dir = lyn_test:tmp_dir("samples"),
    try
        lists:foreach(fun(M0) ->
            M = iolist_to_binary(M0),
            {match, [Name]} = re:run(M, <<"^-module\\(([a-z_]+)\\)">>, [{capture, [1], list}]),
            File = filename:join([Dir, "ui", Name ++ ".lyne"]),
            ok = filelib:ensure_dir(File),
            ok = file:write_file(File, M)
        end, Modules),
        ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{}">>),
        #{errors := Found} = lyn_project:check_all(Dir),
        [unicode:characters_to_binary([Sample, ": ", lyn_compile_error:format(E)]) || {_, E} <- Found]
    after file:del_dir_r(Dir)
    end.

%% The command that makes a password's hash, as it stands there
hash_command_test() ->
    application:ensure_all_started(lyn),
    [Command] = [T || {_, T} <- all_samples(), starts(T, <<"erl ">>)],
    Ebin = filename:join(code:lib_dir(lyn), "ebin"),
    Out = os:cmd(binary_to_list(binary:replace(Command, <<"_build/default/lib/lyn/ebin">>, iolist_to_binary(["'", Ebin, "'"])))),
    ?assert(lyn_auth:verify_password(<<"secret">>, list_to_binary(string:trim(Out)))).

%% Every function of Lyn's that a text names is there, with that many arguments when it says how many
page_functions_test() ->
    application:ensure_all_started(lyn),
    {ok, Studio} = file:read_file("src/lyn_studio.erl"),
    Texts = [{K, V} || {K, V} <- maps:to_list(lyn_port_info:studio_text()) ++ maps:to_list(lyn_port_info:admin_text())]
        ++ [{I, H} || #{<<"id">> := I, <<"html">> := H} <- maps:get(<<"sections">>, lyn_port_info:admin_docs())]
        ++ [{<<"lyn_studio.erl">>, Studio}],
    Named = lists:append([named(K, text(V)) || {K, V} <- Texts]),
    ?assert(length(Named) > 100),
    ?assertEqual([], [N || {_, M, F, A} = N <- Named, not exported(M, F, A)]),
    ?assertNot(exported("lyn_admin", "groop", any)),
    ?assertNot(exported("lyn_admin", "group", 7)).

named(Key, Text) ->
    case re:run(Text, <<"\\b(lyn(?:_[a-z_]+)?):([a-z_0-9]+)(?:/(\\d))?">>, [global, {capture, all_but_first, list}]) of
        {match, L} -> [case Rest of [N] -> {Key, M, F, list_to_integer(N)}; [] -> {Key, M, F, any} end || [M, F | Rest] <- L];
        nomatch -> []
    end.

exported(M0, F, A) ->
    M = list_to_atom(M0),
    {module, M} =:= code:ensure_loaded(M) andalso
        lists:any(fun({Name, Arity}) -> atom_to_list(Name) =:= F andalso (A =:= any orelse A =:= Arity) end, M:module_info(exports)).

%% The quickstart, the import recipes, the form and the page of the docs, as one app: each does what its text says
docs_app_test_() -> {timeout, 60, fun docs_app/0}.
docs_app() ->
    application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    [Bootstrap, Endpoints] = samples(<<"quickstart">>),
    [Form] = samples(<<"fields">>),
    [Import, Files] = samples(<<"csv">>),
    [_, Page, _] = samples(<<"rbac">>),
    Dir = lyn_test:tmp_dir("docs app"),
    [begin
         ok = filelib:ensure_dir(filename:join(Dir, F)),
         ok = file:write_file(filename:join(Dir, F), T)
     end || {F, T} <- [{"lyn.json", <<"{\"database\": \"database/app.sqlite\"}">>}, {"app/bootstrap.erl", Bootstrap}, {"ui/api/admin_endpoints.lyne", Endpoints},
                       {"ui/api/users_admin.lyne", Form}, {"ui/api/members_admin.lyne", Import}, {"ui/api/member_files_admin.lyne", Files}, {"ui/pages/analytics_page.lyne", Page}]],
    lyn_auth:set_user_loader(undefined),
    lyn_auth:set_accounts_resolver(undefined),
    try
        ?assertMatch(#{errors := []}, lyn_project:check_all(Dir)),
        C0 = lyn_test:new(Dir),
        {ok, _} = lyn_db:connect(filename:join(Dir, "database/app.sqlite")),
        [ok = lyn_db:exec_raw(S) || S <- [<<"CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT, title TEXT, password_hash TEXT)">>,
            <<"CREATE TABLE orders (id INTEGER PRIMARY KEY, status TEXT)">>, <<"CREATE TABLE velocity (sprint TEXT, points INTEGER, project_id INTEGER)">>,
            <<"INSERT INTO users (id, name, email, role) VALUES (1, 'Ada', 'ada@example.com', 'admin')">>, <<"INSERT INTO orders (status) VALUES ('open'), ('done')">>]],
        _ = lyn_db:execute(<<"UPDATE users SET password_hash = ?">>, [lyn_auth:hash_password(<<"a long password">>)]),
        #{status := 200, client := C} = lyn_test:post_json(C0, <<"/_lyn/admin/api/login">>, #{<<"email">> => <<"ada@example.com">>, <<"password">> => <<"a long password">>}, #{headers => ?ADMIN}),
        #{json := #{<<"title">> := <<"Acme Admin">>, <<"groups">> := Groups, <<"items">> := Items}} = lyn_test:get(C, <<"/_lyn/admin/api/schema">>, #{headers => ?ADMIN}),
        %% (a group without items isn't a tab)
        ?assertEqual([<<"Dashboard">>, <<"Users">>, <<"Users & Team">>], [N || #{<<"name">> := N} <- Groups]),
        Id = fun(Title) -> [I] = [maps:get(<<"id">>, It) || #{<<"title">> := T} = It <- Items, T =:= Title], I end,
        Invoke = fun(Title, Args) -> maps:get(json, lyn_test:post_json(C, <<"/_lyn/admin/api/invoke">>, #{<<"id">> => Id(Title), <<"args">> => Args}, #{headers => ?ADMIN})) end,
        ?assertEqual(#{<<"healthy">> => true, <<"users">> => 1, <<"openOrders">> => 1}, maps:get(json, lyn_test:get(C, <<"/api/admin/kpis">>))),
        ?assertMatch(#{<<"items">> := [#{<<"name">> := <<"Ada">>}]}, maps:get(json, lyn_test:get(C, <<"/api/admin/users?role=admin&search=Ad">>))),
        ?assertMatch(#{<<"items">> := []}, maps:get(json, lyn_test:get(C, <<"/api/admin/users?role=lead">>))),
        ?assertMatch(#{<<"ok">> := true, <<"result">> := #{<<"id">> := 2, <<"email">> := <<"bo@example.com">>}},
                     Invoke(<<"Create User">>, #{<<"name">> => <<" Bo ">>, <<"email">> => <<"BO@example.com">>, <<"role">> => <<"member">>})),
        ?assertMatch(#{<<"errors">> := #{<<"email">> := [_ | _]}}, Invoke(<<"Create User">>, #{<<"name">> => <<"Bo">>, <<"email">> => <<"no">>, <<"role">> => <<"member">>})),
        ?assertMatch(#{status := 200, json := #{<<"role">> := <<"lead">>}},
                     lyn_test:dispatch(C, <<"PATCH">>, <<"/api/admin/users/2/role">>, <<"{\"role\":\"lead\"}">>, #{headers => #{<<"content-type">> => <<"application/json">>, <<"origin">> => <<"http://localhost">>, <<"host">> => <<"localhost">>}})),
        Rows = [#{<<"name">> => <<"Cy">>, <<"email">> => <<"cy@example.com">>}, #{<<"name">> => <<"Ada">>, <<"email">> => <<"ada@example.com">>}, #{<<"name">> => <<"x">>, <<"email">> => <<"no">>}],
        Counts = fun(Dry) -> #{<<"ok">> := true, <<"result">> := #{<<"imported">> := N, <<"skipped">> := S}} = Invoke(<<"Import Members CSV">>, #{<<"rows">> => Rows, <<"dry_run">> => Dry}), {N, S} end,
        ?assertEqual({1, 2}, Counts(true)),
        ?assertEqual(2, maps:get(<<"n">>, lyn_db:query_one(<<"SELECT COUNT(*) AS n FROM users">>, []))),
        ?assertEqual({1, 2}, Counts(false)),
        ?assertEqual({0, 3}, Counts(false)),
        ?assertEqual(200, maps:get(status, lyn_test:get(C, <<"/analytics">>))),
        ?assertNotEqual(200, maps:get(status, lyn_test:get(C0, <<"/analytics">>)))
    after
        lyn_admin:configure(#{}),
        lyn_state:clear_req(),
        try lyn_db:close() catch _:_ -> ok end,
        file:del_dir_r(Dir)
    end.
