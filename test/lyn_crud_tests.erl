-module(lyn_crud_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").

%% The page that `make:crud` and Studio make from a table: which column it shows, what goes to the browser, and that
%% Delete takes the row it was clicked for.

with_app(Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    try lyn_db:close() catch _:_ -> ok end,
    Dir = lyn_test:tmp_dir("crud"),
    ok = filelib:ensure_path(filename:join(Dir, "database")),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"name\": \"Crud\"}">>),
    Cfg = lyn_config:load_file(Dir),
    {ok, _} = lyn_db:connect(lyn_config:resolve_path(Cfg, Cfg#lyn_config.db_path)),
    try Fun(Cfg, Dir)
    after
        try lyn_db:close() catch _:_ -> ok end,
        %% (a test after this one that asks for a database would make this project's again)
        lyn_state:delete_global(project, current),
        file:del_dir_r(Dir)
    end.

%% The page's module, its source and the page as a browser gets it
page(Table, Cfg, Dir) ->
    {ok, Source} = file:read_file(lyn_cli:generate_crud_for_table(Table, Cfg)),
    _ = lyn_project:load(Dir),
    M = binary_to_atom(<<Table/binary, "_crud">>),
    lyn_component_registry:reset_page_usage(),
    Html = lyn_html:render_children(M:(binary_to_atom(<<Table/binary, "_page">>))()),
    Js = lyn_component_registry:page_js(#{rpc_url => <<"/_lyn/rpc">>}),
    {M, Source, <<"<!DOCTYPE html><html><body>", Html/binary, "<script data-lyn-components>", Js/binary, "</script></body></html>">>}.

%% What the page sends when Delete is clicked in its row number N, as the server reads it
clicked(Page, N) ->
    {ok, #{<<"result">> := [Args]}} = lyn_test:browser_eval(Page, <<"
        const sent = [];
        window.fetch = globalThis.fetch = async (url, o) => {
            sent.push(o.body);
            const text = JSON.stringify({ ok: true, result: [] });
            return { ok: true, status: 200, headers: { get: () => 'application/json' }, text: async () => text, json: async () => JSON.parse(text) };
        };
        [...document.querySelectorAll('button')].filter((b) => b.textContent === 'Delete')[", (integer_to_binary(N))/binary, "].click();
        for (let i = 0; i < 5; i++) { await flush(); await new Promise((r) => setTimeout(r, 5)); }
        return sent;
    ">>),
    #{<<"args">> := [Id]} = lyn_json:decode(Args),
    Id.

%% A table of accounts: no password's hash, token or right in the page, nor in any answer to the browser
secrets_and_rights_test() ->
    with_app(fun(Cfg, Dir) ->
        ok = lyn_db:exec_raw(<<"CREATE TABLE users (id INTEGER PRIMARY KEY, password_hash TEXT NOT NULL DEFAULT 'x', apiToken TEXT, salt TEXT, otp TEXT, role TEXT DEFAULT 'member', "
                               "is_admin INTEGER, permissions TEXT, \"Reset-Token\" TEXT, name TEXT, phone TEXT)">>),
        ok = lyn_db:exec_raw(<<"INSERT INTO users VALUES (1, 'HUSH-hash', 'HUSH-token', 'HUSH-salt', 'HUSH-otp', 'HUSH-role', 7, 'HUSH-perm', 'HUSH-reset', 'Al', 'HUSH-phone')">>),
        {M, Source, Page} = page(<<"users">>, Cfg, Dir),
        ?assertEqual(nomatch, binary:match(Page, [<<"HUSH-hash">>, <<"HUSH">>, <<"password_hash">>])),
        ?assertMatch({_, _}, binary:match(Source, <<"%% Left out, as they hold secrets or rights: password_hash, apiToken, salt, otp, role, is_admin, permissions, Reset_Token.\n">>)),
        ?assertMatch({_, _}, binary:match(Page, <<"<li>Al <button>">>)),
        Rows = M:create_row(<<"Bo">>),
        ?assertEqual([#{<<"id">> => 2, <<"name">> => <<"Bo">>}, #{<<"id">> => 1, <<"name">> => <<"Al">>}], Rows),
        ?assertEqual([#{<<"id">> => 1, <<"name">> => <<"Al">>}], M:delete_row(2)),
        ?assertEqual([#{<<"role">> => <<"HUSH-role">>, <<"password_hash">> => <<"HUSH-hash">>}], lyn_db:query(<<"SELECT role, password_hash FROM users">>))
    end).

%% The other ways to write such names; and names that only look like one
kept_off_names_test() ->
    with_app(fun(Cfg, Dir) ->
        Left = [<<"password">>, <<"PassWord">>, <<"user_pwd">>, <<"passphrase">>, <<"api-key">>, <<"client_secret">>, <<"remember_token">>, <<"private_key">>, <<"credentials">>,
                <<"otp_code">>, <<"password_salt">>, <<"roles">>, <<"admin">>, <<"isAdmin">>, <<"is_staff">>, <<"is_superuser">>, <<"permission">>, <<"card_number">>, <<"cvv">>, <<"ssn">>],
        [begin
             T = <<"t", (integer_to_binary(I))/binary>>,
             ok = lyn_db:exec_raw(iolist_to_binary([<<"CREATE TABLE ">>, T, <<" (id INTEGER PRIMARY KEY, \"">>, Name, <<"\" TEXT)">>])),
             ?assertEqual({Name, <<"Every column of the table besides id holds secrets or rights, by its name: write its page yourself">>},
                          {Name, try lyn_cli:generate_crud_for_table(T, Cfg) catch error:{crud, Why} -> Why end}),
             ?assertNot(filelib:is_file(filename:join([Dir, "ui", "pages", <<T/binary, ".lyne">>])))
         end || {I, Name} <- lists:enumerate(Left)],
        [begin
             T = <<"s", (integer_to_binary(I))/binary>>,
             ok = lyn_db:exec_raw(iolist_to_binary([<<"CREATE TABLE ">>, T, <<" (id INTEGER PRIMARY KEY, ">>, Name, <<" TEXT)">>])),
             {ok, Source} = file:read_file(lyn_cli:generate_crud_for_table(T, Cfg)),
             ?assertMatch({_, {_, _}}, {Name, binary:match(Source, <<"New ", Name/binary, "...">>)}),
             ?assertEqual(nomatch, binary:match(Source, <<"Left out">>))
         end || {I, Name} <- lists:enumerate([<<"rolename">>, <<"saltwater">>, <<"class_name">>, <<"administrator">>, <<"lesson">>])],
        ok = lyn_db:exec_raw(<<"CREATE TABLE bare (id INTEGER PRIMARY KEY)">>),
        ?assertError({crud, <<"The table has no column besides id">>}, lyn_cli:generate_crud_for_table(<<"bare">>, Cfg))
    end).

%% A column that must have a value and isn't in the page is named there
needed_test() ->
    with_app(fun(Cfg, Dir) ->
        ok = lyn_db:exec_raw(<<"CREATE TABLE members (id INTEGER PRIMARY KEY, name TEXT, password_hash TEXT NOT NULL, role TEXT NOT NULL DEFAULT 'guest')">>),
        {_, Source, _} = page(<<"members">>, Cfg, Dir),
        ?assertMatch({_, _}, binary:match(Source, <<"%% Left out, as they hold secrets or rights: password_hash (can't be empty), role.\n"
                                                    "%% A new row needs a value for what can't be empty: set it in create_row, as in <<\"name\">> => Value.\n">>))
    end).

%% Ids that a browser would round: Delete takes the row it was clicked for, not its neighbour
large_ids_test() ->
    with_app(fun(Cfg, Dir) ->
        ok = lyn_db:exec_raw(<<"CREATE TABLE posts (id INTEGER PRIMARY KEY, stamp INTEGER)">>),
        ok = lyn_db:exec_raw(<<"INSERT INTO posts VALUES (5, 1), (9007199254740991, 2), (9007199254740992, 9007199254740993), (9007199254740993, -9223372036854775808)">>),
        Ids = fun() -> [I || #{<<"id">> := I} <- lyn_db:query(<<"SELECT id FROM posts ORDER BY id">>)] end,
        {M, _, Page} = page(<<"posts">>, Cfg, Dir),
        [Odd, Even, Last, Five] = [clicked(Page, N) || N <- [0, 1, 2, 3]],
        ?assertEqual([<<"9007199254740993">>, <<"9007199254740992">>, 9007199254740991, 5], [Odd, Even, Last, Five]),
        ?assertMatch({_, _}, binary:match(Page, <<"-9223372036854775808">>)),
        ?assertEqual([#{<<"id">> => <<"9007199254740992">>, <<"stamp">> => <<"9007199254740993">>}, #{<<"id">> => 9007199254740991, <<"stamp">> => 2}, #{<<"id">> => 5, <<"stamp">> => 1}],
                     M:delete_row(Odd)),
        ?assertEqual([5, 9007199254740991, 9007199254740992], Ids()),
        %% (one that is gone, or no id at all, takes nothing)
        [M:delete_row(Id) || Id <- [Odd, <<"5 OR 1=1">>, <<>>]],
        ?assertEqual([5, 9007199254740991, 9007199254740992], Ids()),
        %% As a number, too
        _ = M:delete_row(9007199254740992),
        _ = M:delete_row(Five),
        ?assertEqual([9007199254740991], Ids())
    end).

exact_test() ->
    ?assertEqual(#{<<"a">> => [9007199254740991, -9007199254740991, <<"9007199254740992">>, <<"-9007199254740992">>], b => 1.0e300, <<"c">> => <<"9007199254740993">>, d => undefined},
                 lyn_json:exact(#{<<"a">> => [9007199254740991, -9007199254740991, 9007199254740992, -9007199254740992], b => 1.0e300, <<"c">> => <<"9007199254740993">>, d => undefined})).
