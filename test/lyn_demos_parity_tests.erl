-module(lyn_demos_parity_tests).
-include_lib("eunit/include/eunit.hrl").

all_seven_demos_compile_check_test_() ->
    [?_assertEqual(lyne_app_showcase, maps:get(module, lyn_file_compiler:compile_file(<<"examples/app.lyne">>, #{})))
        | [{Dir, {timeout, 60, ?_assertEqual([], maps:get(errors, lyn_project:check_all("examples/" ++ Dir)))}}
            || Dir <- ["board", "site", "kanban", "roster", "coop", "forum"]]].

kanban_ssr_and_drag_drop_parity_test() ->
    application:ensure_all_started(lyn),
    Client = lyn_test:new(<<"examples/kanban">>),
    R1 = lyn_test:get(Client, <<"/">>),
    ok = lyn_test:assert_status(R1, 200),
    ok = lyn_test:assert_see(R1, <<"SprintFlow">>),
    R2 = lyn_test:get(Client, <<"/api/board">>),
    ok = lyn_test:assert_status(R2, 200),
    ?assertEqual(true, is_map(maps:get(json, R2))),
    R3 = lyn_test:get(Client, <<"/style.css">>),
    ok = lyn_test:assert_status(R3, 200),
    Script = <<
        "const calls = [];\n"
        "globalThis.fetch = async (url, opts) => { calls.push({ url, body: opts && opts.body }); return { ok: true, status: 200, headers: { get: () => 'application/json' }, json: async () => ({ ok: true, result: {} }), text: async () => '{\"ok\":true,\"result\":{}}' }; };\n"
        "const card = document.querySelector('.task-card');\n"
        "const cols = document.querySelectorAll('.kanban-col');\n"
        "const dt = { data: {}, setData(k,v){ this.data[k]=v; }, getData(k){ return this.data[k]||''; }, effectAllowed:'' };\n"
        "card.dispatchEvent({ type: 'dragstart', dataTransfer: dt, target: card, currentTarget: card, preventDefault(){} });\n"
        "const targetCol = cols[1];\n"
        "targetCol.dispatchEvent({ type: 'dragover', dataTransfer: dt, target: targetCol, currentTarget: targetCol, preventDefault(){} });\n"
        "await new Promise(r => setTimeout(r, 10));\n"
        "const hasDropTarget = document.querySelectorAll('.kanban-col')[1].getAttribute('class').includes('drop-target');\n"
        "targetCol.dispatchEvent({ type: 'drop', dataTransfer: dt, target: targetCol, currentTarget: targetCol, preventDefault(){}, stopPropagation(){} });\n"
        "await new Promise(r => setTimeout(r, 20));\n"
        "return { hasCard: !!card, cols: cols.length, dragData: dt.data['text/plain'] || '', hasDropTarget, rpcCount: calls.length };\n"
    >>,
    {ok, #{<<"result">> := EvalRes}} = lyn_test:browser_eval(maps:get(body, R1), Script),
    ?assertEqual(true, maps:get(<<"hasCard">>, EvalRes)),
    ?assertEqual(true, maps:get(<<"hasDropTarget">>, EvalRes)),
    ?assertNotEqual(<<>>, maps:get(<<"dragData">>, EvalRes)),
    ?assert(maps:get(<<"rpcCount">>, EvalRes) >= 1),
    ?assert(maps:get(<<"cols">>, EvalRes) >= 4).

roster_ssr_and_apis_parity_test() ->
    application:ensure_all_started(lyn),
    Client = lyn_test:new(<<"examples/roster">>),
    R1 = lyn_test:get(Client, <<"/">>),
    ok = lyn_test:assert_status(R1, 200),
    ok = lyn_test:assert_see(R1, <<"ShiftGrid">>),
    R2 = lyn_test:get(Client, <<"/api/health">>),
    ok = lyn_test:assert_status(R2, 200),
    ?assertEqual(true, maps:get(<<"ok">>, maps:get(json, R2))),
    R3 = lyn_test:get(Client, <<"/api/roster">>),
    ok = lyn_test:assert_status(R3, 200),
    R4 = lyn_test:get(Client, <<"/staff">>),
    ok = lyn_test:assert_status(R4, 200),
    R5 = lyn_test:get(Client, <<"/requests">>),
    ok = lyn_test:assert_status(R5, 200),
    R6 = lyn_test:get(Client, <<"/analytics">>),
    ok = lyn_test:assert_status(R6, 200),
    R7 = lyn_test:get(Client, <<"/login">>),
    ok = lyn_test:assert_status(R7, 200).

coop_ssr_and_apis_parity_test() ->
    application:ensure_all_started(lyn),
    Client = lyn_test:new(<<"examples/coop">>),
    R1 = lyn_test:get(Client, <<"/">>),
    ok = lyn_test:assert_status(R1, 302),
    R2 = lyn_test:get(Client, <<"/api/v1/health">>),
    ok = lyn_test:assert_status(R2, 200),
    ?assertEqual(true, maps:get(<<"ok">>, maps:get(json, R2))),
    R3 = lyn_test:get(Client, <<"/login">>),
    ok = lyn_test:assert_status(R3, 200),
    ok = lyn_test:assert_see(R3, <<"BayaniCoop">>),
    R4 = lyn_test:get(Client, <<"/signup">>),
    ok = lyn_test:assert_status(R4, 200),
    R5 = lyn_test:get(Client, <<"/style.css">>),
    ok = lyn_test:assert_status(R5, 200).

forum_ssr_and_apis_parity_test() ->
    application:ensure_all_started(lyn),
    Client = lyn_test:new(<<"examples/forum">>),
    R1 = lyn_test:get(Client, <<"/">>),
    ok = lyn_test:assert_status(R1, 200),
    ok = lyn_test:assert_see(R1, <<"Agora">>),
    R2 = lyn_test:get(Client, <<"/api/v1/threads">>),
    ok = lyn_test:assert_status(R2, 200),
    R3 = lyn_test:get(Client, <<"/api/v1/categories">>),
    ok = lyn_test:assert_status(R3, 200),
    R4 = lyn_test:get(Client, <<"/api/v1/leaderboard">>),
    ok = lyn_test:assert_status(R4, 200),
    R5 = lyn_test:get(Client, <<"/feed.xml">>),
    ok = lyn_test:assert_status(R5, 200).
