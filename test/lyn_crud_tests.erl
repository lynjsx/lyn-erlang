-module(lyn_crud_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").
-export([capture/1]).

%% The CRUD generator: fields from a table's columns or from a spec, the table's name from a model's, the page it
%% writes (which compiles, and whose server functions store what a form sends), the migration for a new table,
%% and every way it says no.

with_app(Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    try lyn_db:close() catch _:_ -> ok end,
    Dir = lyn_test:tmp_dir("crud"),
    ok = filelib:ensure_dir(filename:join([Dir, "database", "migrations", "x"])),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"name\": \"Crud\"}">>),
    Cfg = lyn_config:load(Dir),
    {ok, _} = lyn_db:connect(filename:join([Dir, "database", "app.sqlite"])),
    try Fun(Cfg, Dir)
    after
        try lyn_db:close() catch _:_ -> ok end,
        %% (a test after this one that asks for a database would make this project's again)
        lyn_state:delete_global(project, current),
        file:del_dir_r(Dir)
    end.

err(Fun) ->
    try Fun(), no_error
    catch error:{crud, Msg} -> Msg
    end.

page_module(Dir, File) ->
    #{compiled := Compiled} = lyn_project:load(Dir),
    [M] = [M || #{file := F, module := M} <- Compiled, filename:basename(unicode:characters_to_list(F)) =:= File],
    M.

%% ---------------------------------------------------------------------------------------------

from_table_test() ->
    with_app(fun(Cfg, Dir) ->
        ok = lyn_db:exec_raw(<<"CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT NOT NULL, price REAL, qty INTEGER, active BOOLEAN, "
                               "weight DOUBLE, amount NUMERIC(10,2), \"Bad-Name\" TEXT, created_at TEXT, updated_at TEXT)">>),
        R = lyn_crud:generate(<<"Product">>, Cfg, #{}),
        ?assertMatch(#{table := <<"products">>, component := <<"products_page">>, route := <<"/products">>, mode := <<"Paginated DataTable">>,
                       migration := undefined}, R),
        ?assertEqual([{<<"name">>, <<"string">>, true}, {<<"price">>, <<"float">>, false}, {<<"qty">>, <<"int">>, false},
                      {<<"active">>, <<"bool">>, false}, {<<"weight">>, <<"float">>, false}, {<<"amount">>, <<"float">>, false}],
                     [{N, T, Req} || #{name := N, type := T, required := Req} <- maps:get(fields, R)]),
        ?assertEqual(list_to_binary(filename:join([Dir, "ui", "pages", "products.lyne"])), maps:get(path, R)),
        {ok, Source} = file:read_file(maps:get(path, R)),
        ?assertNotEqual(nomatch, binary:match(Source, <<"-permission(<<\"products.manage\">>).">>)),
        ?assertEqual(nomatch, binary:match(Source, <<"-auth(true)">>)),
        ?assertNotEqual(nomatch, binary:match(Source, <<"<nav ">>)),
        ?assertNotEqual(nomatch, binary:match(Source, <<"type=\"checkbox\"">>)),
        %% The page's server functions store what the form sends, as the column wants it
        M = page_module(Dir, "products.lyne"),
        #{<<"items">> := [Mug], <<"page">> := 1, <<"lastPage">> := 1, <<"total">> := 1} =
            M:save_row(null, #{<<"name">> => <<" Mug ">>, <<"price">> => <<"2.5">>, <<"qty">> => <<"3">>, <<"active">> => true,
                               <<"weight">> => <<"2">>, <<"amount">> => <<>>, <<"id">> => 99, <<"other">> => <<"ignored">>}, 1),
        ?assertMatch(#{<<"name">> := <<"Mug">>, <<"price">> := 2.5, <<"qty">> := 3, <<"active">> := 1, <<"weight">> := 2.0, <<"amount">> := undefined}, Mug),
        Id = maps:get(<<"id">>, Mug),
        #{<<"items">> := [Mug2]} = M:save_row(Id, #{<<"name">> => <<"Cup 🍵 </script>"/utf8>>, <<"price">> => 4, <<"qty">> => 5, <<"active">> => <<"false">>,
                                                    <<"weight">> => null, <<"amount">> => 1.25}, 1),
        ?assertMatch(#{<<"name">> := <<"Cup 🍵 </script>"/utf8>>, <<"price">> := 4.0, <<"qty">> := 5, <<"active">> := 0, <<"weight">> := undefined, <<"amount">> := 1.25}, Mug2),
        %% A required field left empty
        ?assertThrow({lyn_rpc_error, 422, _, #{<<"name">> := [<<"Required">>]}}, M:save_row(null, #{<<"name">> => <<"   ">>}, 1)),
        ?assertThrow({lyn_rpc_error, 422, _, _}, M:save_row(null, #{}, 1)),
        %% Pages past the last are the last; delete
        _ = [M:save_row(null, #{<<"name">> => integer_to_binary(N)}, 1) || N <- lists:seq(1, 30)],
        ?assertMatch(#{<<"page">> := 2, <<"lastPage">> := 2, <<"total">> := 31}, M:list_rows(7)),
        ?assertMatch(#{<<"page">> := 1}, M:list_rows(0)),
        ?assertMatch(#{<<"total">> := 30}, M:delete_row(Id, 1)),
        %% There already: not without force
        ?assertEqual(<<"ui/pages/products.lyne is there already (tick Overwrite in Studio, or pass --force, to replace it)">>,
                     err(fun() -> lyn_crud:generate(<<"products">>, Cfg, #{}) end)),
        ?assertMatch(#{table := <<"products">>}, lyn_crud:generate(<<"products">>, Cfg, #{force => true, virtual => true, auth => true})),
        {ok, Virtual} = file:read_file(maps:get(path, R)),
        ?assertNotEqual(nomatch, binary:match(Virtual, <<"-auth(true).">>)),
        ?assertNotEqual(nomatch, binary:match(Virtual, <<"lyn_query:limit(Q, 10000)">>)),
        ?assertEqual(nomatch, binary:match(Virtual, <<"<nav ">>)),
        M2 = page_module(Dir, "products.lyne"),
        ?assertMatch(#{<<"page">> := 1, <<"lastPage">> := 1, <<"items">> := [_ | _]}, M2:list_rows(5))
    end).

%% A table of accounts: no password's hash, token or right in the page, nor in any answer to the browser
secrets_and_rights_test() ->
    with_app(fun(Cfg, Dir) ->
        ok = lyn_db:exec_raw(<<"CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL, email TEXT, age INTEGER, score REAL, password_hash TEXT NOT NULL, "
                               "api_token TEXT, salt TEXT, otp TEXT, two_factor_secret TEXT, role TEXT NOT NULL DEFAULT 'member', is_admin INTEGER, permissions TEXT, "
                               "\"Reset-Token\" TEXT, rolename TEXT, saltwater TEXT, created_at TEXT)">>),
        ok = lyn_db:exec_raw(<<"INSERT INTO users VALUES (1, 'Al', 'al@example.com', 30, 1.5, 'HUSH-hash', 'HUSH-token', 'HUSH-salt', 'HUSH-otp', 'HUSH-2fa', 'HUSH-role', 7, 'HUSH-perm', "
                               "'HUSH-reset', 'plain', 'sea', 'HUSH-created')">>),
        Shown = [<<"name">>, <<"email">>, <<"age">>, <<"score">>, <<"rolename">>, <<"saltwater">>],
        [begin
             R = lyn_crud:generate(<<"user">>, Cfg, #{virtual => Virtual, force => true}),
             ?assertEqual(Shown, [N || #{name := N} <- maps:get(fields, R)]),
             {ok, Source} = file:read_file(maps:get(path, R)),
             ?assertMatch({_, _}, binary:match(Source, <<"%% Left out, as they hold secrets or rights: password_hash (can't be empty), api_token, salt, otp, two_factor_secret, role, is_admin, permissions, Reset_Token.\n">>)),
             ?assertMatch({_, _}, binary:match(Source, <<"%% A new row needs a value for what can't be empty">>)),
             M = page_module(Dir, "users.lyne"),
             Saved = M:save_row(1, #{<<"name">> => <<"Al">>, <<"age">> => <<"31">>, <<"score">> => <<"2">>, <<"role">> => <<"admin">>, <<"is_admin">> => 1, <<"password_hash">> => <<"mine">>}, 1),
             [begin
                  Text = lyn_json:encode(Answer),
                  ?assertEqual({Text, nomatch}, {Text, binary:match(Text, [<<"HUSH">>, <<"password">>, <<"role\"">>, <<"created_at">>])}),
                  ?assertEqual([lists:sort([<<"id">> | Shown])], [lists:sort(maps:keys(Row)) || Row <- maps:get(<<"items">>, Answer)])
              end || Answer <- [M:list_rows(1), Saved]],
             ?assertEqual([#{<<"role">> => <<"HUSH-role">>, <<"is_admin">> => 7, <<"password_hash">> => <<"HUSH-hash">>}], lyn_db:query(<<"SELECT role, is_admin, password_hash FROM users">>)),
             %% What isn't a number is the visitor's mistake
             [?assertThrow({lyn_rpc_error, 422, _, #{K := [_]}}, M:save_row(1, #{<<"name">> => <<"Al">>, K => V}, 1)) || {K, V} <- [{<<"age">>, <<"abc">>}, {<<"age">>, <<"1.5">>}, {<<"score">>, <<"abc">>}]]
         end || Virtual <- [false, true]],
        %% Named, they are taken as named
        Named = lyn_crud:generate(<<"user">>, Cfg, #{fields => <<"name:string,role:string">>, force => true}),
        ?assertEqual([<<"name">>, <<"role">>], [N || #{name := N} <- maps:get(fields, Named)]),
        {ok, NamedSource} = file:read_file(maps:get(path, Named)),
        ?assertEqual(nomatch, binary:match(NamedSource, <<"Left out">>)),
        %% None of them needs a value: nothing is said about new rows
        ok = lyn_db:exec_raw(<<"CREATE TABLE guests (id INTEGER PRIMARY KEY, name TEXT, api_token TEXT, role TEXT NOT NULL DEFAULT 'guest')">>),
        {ok, Guests} = file:read_file(maps:get(path, lyn_crud:generate(<<"guest">>, Cfg, #{}))),
        ?assertMatch({_, _}, binary:match(Guests, <<"%% Left out, as they hold secrets or rights: api_token, role.\nclean(">>)),
        %% A table of nothing else has no page until they are named
        ok = lyn_db:exec_raw(<<"CREATE TABLE vaults (id INTEGER PRIMARY KEY, secret TEXT, api_key TEXT, created_at TEXT)">>),
        ?assertEqual(<<"The columns of vaults hold secrets or rights by their names (secret, api_key): name the ones the page shows with --fields">>,
                     err(fun() -> lyn_crud:generate(<<"vault">>, Cfg, #{}) end)),
        ?assertNot(filelib:is_regular(filename:join([Dir, "ui", "pages", "vaults.lyne"])))
    end).

%% Ids and values that a browser would round are texts there, and a form or a button gives the same row back. What is
%% said is what the database did.
whole_numbers_test() ->
    with_app(fun(Cfg, Dir) ->
        ok = lyn_db:exec_raw(<<"CREATE TABLE \"order\" (id INTEGER PRIMARY KEY, name TEXT NOT NULL, stamp INTEGER, total NUMERIC)">>),
        ok = lyn_db:exec_raw(<<"INSERT INTO \"order\" VALUES (5, 'five', 1, 0.5), (9007199254740992, 'even', 9007199254740993, 9007199254740993), (9007199254740993, 'odd', -9223372036854775808, NULL)">>),
        ok = lyn_db:exec_raw(<<"CREATE TRIGGER kept BEFORE DELETE ON \"order\" WHEN old.name = 'kept' BEGIN SELECT RAISE(IGNORE); END">>),
        ok = lyn_db:exec_raw(<<"CREATE TRIGGER same BEFORE UPDATE ON \"order\" WHEN new.name = 'no' BEGIN SELECT RAISE(IGNORE); END">>),
        ok = lyn_db:exec_raw(<<"CREATE TRIGGER out BEFORE INSERT ON \"order\" WHEN new.name = 'no' BEGIN SELECT RAISE(IGNORE); END">>),
        All = fun() -> lyn_db:query(<<"SELECT id, name, stamp, total FROM \"order\" ORDER BY id">>) end,
        Names = fun() -> [N || #{<<"name">> := N} <- All()] end,
        [begin
             _ = lyn_crud:generate(<<"order">>, Cfg, #{virtual => Virtual, force => true}),
             M = page_module(Dir, "order.lyne"),
             #{<<"items">> := [Odd, Even, Five]} = M:list_rows(1),
             ?assertMatch(#{<<"id">> := <<"9007199254740993">>, <<"stamp">> := <<"-9223372036854775808">>}, Odd),
             ?assertMatch(#{<<"id">> := <<"9007199254740992">>, <<"stamp">> := <<"9007199254740993">>, <<"total">> := <<"9007199254740993">>}, Even),
             ?assertMatch(#{<<"id">> := 5, <<"stamp">> := 1, <<"total">> := 0.5}, Five),
             Before = All(),
             _ = M:save_row(maps:get(<<"id">>, Even), Even, 1),
             ?assertEqual(Before, All())
         end || Virtual <- [true, false]],
        M = page_module(Dir, "order.lyne"),
        #{<<"items">> := [_, Even, _]} = M:list_rows(1),
        Id = maps:get(<<"id">>, Even),
        _ = M:save_row(Id, Even#{<<"name">> => <<"changed">>}, 1),
        ?assertEqual([<<"five">>, <<"changed">>, <<"odd">>], Names()),
        ?assertMatch(#{<<"total">> := 2}, M:delete_row(Id, 1)),
        ?assertEqual([<<"five">>, <<"odd">>], Names()),
        Said = fun(F) -> try F(), saved catch throw:{lyn_rpc_error, Status, Msg, _} -> {Status, Msg} end end,
        ?assertEqual({404, <<"This row is gone, or the database keeps it">>}, Said(fun() -> M:delete_row(Id, 1) end)),
        ?assertEqual({404, <<"This row is gone">>}, Said(fun() -> M:save_row(Id, Even, 1) end)),
        ?assertEqual({422, <<"The database didn't take this row">>}, Said(fun() -> M:save_row(null, #{<<"name">> => <<"no">>}, 1) end)),
        ?assertEqual({422, <<"The database didn't take this change">>}, Said(fun() -> M:save_row(5, #{<<"name">> => <<"no">>}, 1) end)),
        _ = M:save_row(5, #{<<"name">> => <<"kept">>}, 1),
        ?assertEqual({404, <<"This row is gone, or the database keeps it">>}, Said(fun() -> M:delete_row(5, 1) end)),
        ?assertEqual({404, <<"This row is gone, or the database keeps it">>}, Said(fun() -> M:delete_row(<<"5 OR 1=1">>, 1) end)),
        ?assertEqual([<<"kept">>, <<"odd">>], Names()),
        %% Columns named like words of SQL, also in the migration of a new table
        #{migration := Sql} = lyn_crud:generate(<<"word">>, Cfg, #{fields => <<"group:string,select:int">>}),
        {ok, Create} = file:read_file(filename:join(Dir, Sql)),
        ok = lyn_db:exec_raw(hd(binary:split(Create, <<"-- down">>))),
        W = page_module(Dir, "words.lyne"),
        ?assertMatch(#{<<"items">> := [#{<<"group">> := <<"g">>, <<"select">> := 2}]}, W:save_row(null, #{<<"group">> => <<"g">>, <<"select">> => <<"2">>}, 1)),

        %% In the browser: the button sends the id as it is, and an error is shown
        lyn_component_registry:reset_page_usage(),
        Html = lyn_html:render_children(M:order_page()),
        Doc = <<"<!DOCTYPE html><html><body>", Html/binary, "<script data-lyn-components>", (lyn_component_registry:page_js(#{rpc_url => <<"/_lyn/rpc">>}))/binary, "</script></body></html>">>,
        {ok, #{<<"result">> := [Sent, Shown]}} = lyn_test:browser_eval(Doc, <<"
            const sent = [];
            window.fetch = globalThis.fetch = async (url, o) => {
                sent.push(JSON.parse(o.body).args);
                const text = JSON.stringify({ ok: false, error: 'This row is gone' });
                return { ok: false, status: 404, headers: { get: () => 'application/json' }, text: async () => text, json: async () => JSON.parse(text) };
            };
            [...document.querySelectorAll('button')].filter((b) => b.textContent === 'Delete')[0].click();
            for (let i = 0; i < 5; i++) { await flush(); await new Promise((r) => setTimeout(r, 5)); }
            return [sent, document.querySelector('p') && document.querySelector('p').textContent];
        ">>),
        ?assertEqual([[<<"9007199254740993">>, 1]], Sent),
        ?assertEqual(<<"This row is gone">>, Shown)
    end).

from_fields_test() ->
    with_app(fun(Cfg, Dir) ->
        Spec = <<"title:string, price:number, done:boolean, count:integer, notes:text:nullable, email:email, id, 9bad, :x, odd:weird, "
                 "Mixed-Case!:INT, blank: , tail">>,
        ?assertEqual([{<<"title">>, <<"string">>, true}, {<<"price">>, <<"float">>, true}, {<<"done">>, <<"bool">>, true},
                      {<<"count">>, <<"int">>, true}, {<<"notes">>, <<"text">>, false}, {<<"email">>, <<"email">>, true},
                      {<<"odd">>, <<"string">>, true}, {<<"mixedcase">>, <<"int">>, true}, {<<"blank">>, <<"string">>, true},
                      {<<"tail">>, <<"string">>, true}],
                     [{N, T, R} || #{name := N, type := T, required := R} <- lyn_crud:parse_fields(Spec)]),
        ?assertMatch([#{label := <<"Due Date">>}], lyn_crud:parse_fields(<<"due_date:string">>)),
        ?assertEqual([], lyn_crud:parse_fields(<<" , ,">>)),
        R = lyn_crud:generate("Category", Cfg, #{fields => <<"name:string,rank:int,score:float,shown:bool,about:text:nullable">>, virtual => true}),
        ?assertMatch(#{table := <<"categories">>, mode := <<"VirtualList">>, migration := <<"database/migrations/", _/binary>>}, R),
        {ok, Sql} = file:read_file(filename:join(Dir, maps:get(migration, R))),
        ?assertNotEqual(nomatch, binary:match(Sql, <<"name TEXT NOT NULL,\n    rank INTEGER NOT NULL,\n    score REAL NOT NULL,\n    shown INTEGER NOT NULL,\n    about TEXT,\n">>)),
        ?assertNotEqual(nomatch, binary:match(Sql, <<"-- down\nDROP TABLE IF EXISTS categories;">>)),
        {ok, Source} = file:read_file(maps:get(path, R)),
        ?assertNotEqual(nomatch, binary:match(Source, <<"<textarea value=">>)),
        %% The migration runs, and the page works on the table it made
        _ = lyn_migrator:migrate(lyn_config:resolve_path(Cfg, Cfg#lyn_config.migrations_dir)),
        M = page_module(Dir, "categories.lyne"),
        ?assertMatch(#{<<"items">> := [#{<<"name">> := <<"A">>, <<"rank">> := 2, <<"score">> := 3.0, <<"shown">> := 1, <<"about">> := <<>>}]},
                     M:save_row(null, #{<<"name">> => <<"A">>, <<"rank">> => 2, <<"score">> => <<"3">>, <<"shown">> => <<"1">>}, 1))
    end).

%% Twice at once: one page is made, the other run is told it is there; a folder that can't be written says so
twice_and_read_only_test() ->
    with_app(fun(Cfg, Dir) ->
        Self = self(),
        [spawn(fun() -> Self ! {done, try lyn_crud:generate(<<"note">>, Cfg, #{fields => <<"body:text">>}) catch error:E -> {error, E} end} end) || _ <- [1, 2]],
        Results = [receive {done, R} -> R after 20000 -> timeout end || _ <- [1, 2]],
        ?assertMatch([#{table := <<"notes">>}], [R || #{} = R <- Results]),
        ?assertMatch([{error, {crud, <<"ui/pages/notes.lyne is there already", _/binary>>}}], [R || {error, _} = R <- Results]),
        Pages = filename:join([Dir, "ui", "pages"]),
        ok = file:change_mode(Pages, 8#555),
        ok = file:change_mode(filename:join(Pages, "notes.lyne"), 8#444),
        try
            ?assertEqual(<<"Could not write ui/pages/tags.lyne: permission denied">>,
                         err(fun() -> lyn_crud:generate(<<"tag">>, Cfg, #{fields => <<"name">>}) end)),
            ?assertEqual(<<"Could not write ui/pages/notes.lyne: permission denied">>,
                         err(fun() -> lyn_crud:generate(<<"note">>, Cfg, #{fields => <<"body:text">>, force => true}) end))
        after file:change_mode(Pages, 8#755), file:change_mode(filename:join(Pages, "notes.lyne"), 8#644) end,
        %% A pages folder that can't be made
        ok = filelib:ensure_path(filename:join(Dir, "locked")),
        ok = file:change_mode(filename:join(Dir, "locked"), 8#555),
        try
            ?assertMatch(<<"Could not write locked/pages/tags.lyne: ", _/binary>>,
                         err(fun() -> lyn_crud:generate(<<"tag">>, Cfg#lyn_config{pages = <<"locked/pages">>}, #{fields => <<"name">>}) end))
        after file:change_mode(filename:join(Dir, "locked"), 8#755) end
    end).

names_test() ->
    with_app(fun(Cfg, _) ->
        ok = lyn_db:exec_raw(<<"CREATE TABLE person (id INTEGER PRIMARY KEY, name TEXT)">>),
        ok = lyn_db:exec_raw(<<"CREATE TABLE stamps (id INTEGER PRIMARY KEY, created_at TEXT, updated_at TEXT)">>),
        F = <<"name:string">>,
        Table = fun(Model) -> maps:get(table, lyn_crud:generate(Model, Cfg, #{fields => F, force => true})) end,
        [?assertEqual({Model, Want}, {Model, Table(Model)})
         || {Model, Want} <- [{<<"Person">>, <<"person">>}, {<<"box">>, <<"boxes">>}, {<<"bus">>, <<"bus">>}, {<<"church">>, <<"churches">>},
                              {<<"dish">>, <<"dishes">>}, {<<"quiz">>, <<"quizes">>}, {<<"city">>, <<"cities">>}, {<<"day">>, <<"days">>},
                              {<<"StatusReport">>, <<"status_reports">>}, {<<" order item ">>, <<"order_items">>}, {atom_model, <<"atom_models">>},
                              %% Only letters, digits and _ are kept: a path can't come through
                              {<<"../etc">>, <<"etcs">>}, {<<"_x">>, <<"xes">>}]],
        [?assertEqual({Bad, <<"Invalid model or table name: '", (string:trim(Bad))/binary, "' (letters, digits and _)">>},
                      {Bad, err(fun() -> lyn_crud:generate(Bad, Cfg, #{fields => F}) end)})
         || Bad <- [<<>>, <<"123">>, <<"🎉"/utf8>>, binary:copy(<<"a">>, 70)]],
        ?assertEqual(<<"There is no table ghosts: give its fields (title:string,price:float,done:bool)">>,
                     err(fun() -> lyn_crud:generate(<<"ghost">>, Cfg, #{}) end)),
        ?assertEqual(<<"There is no table ghosts: give its fields (title:string,price:float,done:bool)">>,
                     err(fun() -> lyn_crud:generate(<<"ghost">>, Cfg, #{fields => <<"id, 9x">>}) end)),
        ?assertEqual(<<"The table stamps has no column besides id and timestamps">>, err(fun() -> lyn_crud:generate(<<"stamps">>, Cfg, #{}) end)),
        %% Without a database the table is new
        lyn_db:close(),
        ?assertMatch(#{table := <<"widgets">>, migration := <<_/binary>>}, lyn_crud:generate(<<"widget">>, Cfg, #{fields => F}))
    end).

%% `lyne make:crud` and `lyne make:model` with their options, run in this VM (they stop the VM only on an error)
cli_test() ->
    with_app(fun(_Cfg, Dir) ->
        lyn_db:close(),
        Out = fun(Args) -> capture(fun() -> lyn_cli:main(Args) end) end,
        A = Out(["make:crud", "notes", "--fields", "title:string,done:bool", "--virtual", "--auth", Dir]),
        ?assertMatch({_, _}, binary:match(A, <<"(VirtualList) at /notes">>)),
        ?assertMatch({_, _}, binary:match(A, <<"Wrote the migration database/migrations/">>)),
        {ok, Page} = file:read_file(filename:join([Dir, "ui", "pages", "notes.lyne"])),
        ?assertMatch({_, _}, binary:match(Page, <<"-auth(true).">>)),
        B = Out(["make:crud", "notes", "--fields=title:string", "--force", Dir]),
        ?assertMatch({_, _}, binary:match(B, <<"(Paginated DataTable) at /notes">>)),
        %% The table is there now (made by the migration): its columns, no migration
        lyn_db:close(),
        {ok, _} = lyn_db:connect(filename:join([Dir, "database", "app.sqlite"])),
        ok = lyn_db:exec_raw(<<"CREATE TABLE tags (id INTEGER PRIMARY KEY, label TEXT)">>),
        lyn_db:close(),
        C = Out(["make:crud", "tag", Dir]),
        ?assertMatch({_, _}, binary:match(C, <<"/tags">>)),
        ?assertEqual({C, nomatch}, {C, binary:match(C, <<"migration">>)}),
        lyn_db:close(),
        _ = Out(["make:model", "Tag", Dir]),
        ?assert(filelib:is_regular(filename:join([Dir, "app", "tag_model.erl"])))
    end).

capture(Fun) ->
    Old = group_leader(),
    Self = self(),
    Leader = spawn(fun() -> leader_loop(Self, Old, []) end),
    group_leader(Leader, self()),
    try Fun()
    after group_leader(Old, self())
    end,
    Leader ! {stop, Self},
    receive {captured, Text} -> Text after 5000 -> <<>> end.

leader_loop(Owner, Old, Acc) ->
    receive
        {io_request, From, Ref, {put_chars, Enc, Chars}} ->
            From ! {io_reply, Ref, ok},
            leader_loop(Owner, Old, [unicode:characters_to_binary(Chars, Enc) | Acc]);
        {io_request, From, Ref, {put_chars, Enc, M, F, A}} ->
            From ! {io_reply, Ref, ok},
            leader_loop(Owner, Old, [unicode:characters_to_binary(apply(M, F, A), Enc) | Acc]);
        {io_request, From, Ref, _} ->
            From ! {io_reply, Ref, {error, enotsup}},
            leader_loop(Owner, Old, Acc);
        {stop, Owner} -> Owner ! {captured, iolist_to_binary(lists:reverse(Acc))}
    end.
