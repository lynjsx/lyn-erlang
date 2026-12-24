-module(lyn_compiler_tests).
-include_lib("eunit/include/eunit.hrl").

jsx_parser_basic_test() ->
    Src = <<"index() ->\n    <div class=\"box\"><span>Hello</span></div>.\n">>,
    {Template, Nodes} = lyn_jsx_parser:extract(Src, <<"test.lyne">>),
    ?assertNotEqual(nomatch, binary:match(Template, <<"'__lyn_jsx_0__'">>)),
    ?assertEqual(1, maps:size(Nodes)),
    #{tag := <<"div">>, attrs := [#{name := <<"class">>, value := <<"box">>}], children := [#{tag := <<"span">>}]} = maps:get(0, Nodes).

jsx_parser_preserves_comparisons_and_binaries_test() ->
    Src = <<"f(A, B) ->\n    Bin = <<\"hello\">>,\n    case A < B of true -> <p>{Bin}</p>; false -> undefined end.\n">>,
    {Template, Nodes} = lyn_jsx_parser:extract(Src, <<"cmp.lyne">>),
    ?assertNotEqual(nomatch, binary:match(Template, <<"A < B">>)),
    ?assertNotEqual(nomatch, binary:match(Template, <<"<<\"hello\">>">>)),
    ?assertEqual(1, maps:size(Nodes)).

static_component_emits_zero_js_test() ->
    application:ensure_all_started(lyn),
    Src = <<"-module(test_static_comp).\n-page(\"/static\").\nview() -> <article><h1>Zero JS</h1><p>Pure SSR</p></article>.\n">>,
    Compiled = lyn_file_compiler:compile_and_load(Src, #{file => <<"static.lyne">>}),
    ?assertEqual(<<>>, maps:get(js_code, Compiled)),
    Html = lyn_html:render_children(test_static_comp:view()),
    ?assertEqual(<<"<article><h1>Zero JS</h1><p>Pure SSR</p></article>">>, Html).

reactive_tickets_component_ssr_and_dom_test() ->
    application:ensure_all_started(lyn),
    Src = <<"-module(test_tickets).\n"
            "-page(\"/tickets\").\n"
            "tickets() ->\n"
            "    Qty = state(2),\n"
            "    <section>\n"
            "        <button class=\"dec\" disabled={Qty =:= 0} onClick={fun() -> Qty := Qty - 1 end}>-</button>\n"
            "        <span class=\"qty\">{Qty}</span>\n"
            "        <button class=\"inc\" onClick={fun() -> Qty := Qty + 1 end}>+</button>\n"
            "        <p class=\"total\">Total: ${Qty * 25}</p>\n"
            "    </section>.\n">>,
    Compiled = lyn_file_compiler:compile_and_load(Src, #{file => <<"tickets.lyne">>}),
    ?assertNotEqual(<<>>, maps:get(js_code, Compiled)),
    lyn_component_registry:reset_page_usage(),
    Rendered = lyn_html:render_children(test_tickets:tickets()),
    ?assertNotEqual(nomatch, binary:match(Rendered, <<"data-pe-comp=\"test_tickets:tickets\"">>)),
    ?assertNotEqual(nomatch, binary:match(Rendered, <<"<!--pe:t:0-->2<!--/pe:t:0-->">>)),
    ?assertNotEqual(nomatch, binary:match(Rendered, <<"<!--pe:t:1-->50<!--/pe:t:1-->">>)),
    CompJs = lyn_component_registry:page_js(#{}),
    Doc = <<"<!DOCTYPE html><html><body>", Rendered/binary, "<script data-lyn-components>", CompJs/binary, "</script></body></html>">>,
    {ok, #{<<"result">> := Res}} = lyn_test:browser_eval(Doc, <<"
        document.querySelector('.inc').click();
        await flush();
        const qty1 = document.querySelector('.qty').textContent.trim();
        const tot1 = document.querySelector('.total').textContent.trim();
        document.querySelector('.dec').click();
        document.querySelector('.dec').click();
        document.querySelector('.dec').click();
        await flush();
        const qty0 = document.querySelector('.qty').textContent.trim();
        const dis = document.querySelector('.dec').disabled;
        return { qty1, tot1, qty0, dis };
    ">>),
    ?assertEqual(<<"3">>, maps:get(<<"qty1">>, Res)),
    ?assertEqual(<<"Total: $75">>, maps:get(<<"tot1">>, Res)),
    ?assertEqual(<<"0">>, maps:get(<<"qty0">>, Res)),
    ?assertEqual(true, maps:get(<<"dis">>, Res)).

bdd_branch_pruning_hides_server_secret_test() ->
    application:ensure_all_started(lyn),
    Src = <<"-module(test_bdd_secret).\n"
            "panel(IsAdmin) ->\n"
            "    Secret = <<\"TOP_SECRET_ADMIN_KEY\">>,\n"
            "    Tab = state(<<\"main\">>),\n"
            "    <div>\n"
            "        <button onClick={fun() -> Tab := <<\"other\">> end}>{Tab}</button>\n"
            "        {case IsAdmin of\n"
            "            true -> <p>{Tab}: {Secret}</p>;\n"
            "            false -> <p>{Tab}: guest</p>\n"
            "        end}\n"
            "    </div>.\n">>,
    _ = lyn_file_compiler:compile_and_load(Src, #{file => <<"bdd.lyne">>}),
    %% Non-admin visitor: Secret MUST NOT appear in HTML OR embedded JSON props!
    GuestHtml = lyn_html:render_children(test_bdd_secret:panel(false)),
    ?assertEqual(nomatch, binary:match(GuestHtml, <<"TOP_SECRET_ADMIN_KEY">>)),
    %% Admin visitor: Secret appears properly!
    AdminHtml = lyn_html:render_children(test_bdd_secret:panel(true)),
    ?assertNotEqual(nomatch, binary:match(AdminHtml, <<"TOP_SECRET_ADMIN_KEY">>)).

bdd_operations_test() ->
    lyn_bdd:reset(),
    A = lyn_bdd:var(0),
    B = lyn_bdd:var(1),
    ?assertEqual(0, lyn_bdd:f_and(A, lyn_bdd:f_not(A))),
    ?assertEqual(1, lyn_bdd:f_or(A, lyn_bdd:f_not(A))),
    And = lyn_bdd:f_and(A, B),
    ?assertEqual([0, 1], lyn_bdd:support(And)),
    ?assertEqual(B, lyn_bdd:exists(And, fun(V) -> V =:= 0 end)).

drag_and_drop_dom_test() ->
    application:ensure_all_started(lyn),
    Src = <<"-module(test_dnd).\n"
            "board() ->\n"
            "    DragId = state(0),\n"
            "    Items = state([#{<<\"id\">> => 1, <<\"col\">> => 1, <<\"title\">> => <<\"Task A\">>}]),\n"
            "    <div class=\"wrap\">\n"
            "        <div class=\"col1\">\n"
            "            {[ <div class=\"card\" key={maps:get(<<\"id\">>, I)} draggable=\"true\" "
            "                 onDragStart={fun(E) -> DragId := maps:get(<<\"id\">>, I), E.dataTransfer.setData(<<\"text/plain\">>, integer_to_binary(maps:get(<<\"id\">>, I))) end}>"
            "                 {maps:get(<<\"title\">>, I)}</div> || I <- Items, maps:get(<<\"col\">>, I) =:= 1 ]}\n"
            "        </div>\n"
            "        <div class=\"col2\" onDragOver={fun(E) -> E.preventDefault() end} "
            "             onDrop={fun(E) -> E.preventDefault(), Tid = case DragId > 0 of true -> DragId; false -> binary_to_integer(E.dataTransfer.getData(<<\"text/plain\">>)) end, "
            "               Items := lists:map(fun(X) -> case maps:get(<<\"id\">>, X) =:= Tid of true -> maps:put(<<\"col\">>, 2, X); false -> X end end, Items), DragId := 0 end}>\n"
            "            {[ <div class=\"card\" key={maps:get(<<\"id\">>, I)}>{maps:get(<<\"title\">>, I)}</div> || I <- Items, maps:get(<<\"col\">>, I) =:= 2 ]}\n"
            "        </div>\n"
            "    </div>.\n">>,
    _ = lyn_file_compiler:compile_and_load(Src, #{file => <<"dnd.lyne">>}),
    lyn_component_registry:reset_page_usage(),
    Html = lyn_html:render_children(test_dnd:board()),
    CompJs = lyn_component_registry:page_js(#{}),
    Doc = <<"<!DOCTYPE html><html><body>", Html/binary, "<script data-lyn-components>", CompJs/binary, "</script></body></html>">>,
    {ok, #{<<"result">> := Res}} = lyn_test:browser_eval(Doc, <<"
        const card = document.querySelector('.col1 .card');
        const col2 = document.querySelector('.col2');
        const dt = createDataTransfer();
        card.dispatchEvent(new Event('dragstart', { dataTransfer: dt }));
        await flush();
        const overEv = new Event('dragover', { dataTransfer: dt });
        col2.dispatchEvent(overEv);
        col2.dispatchEvent(new Event('drop', { dataTransfer: dt }));
        await flush();
        return {
            overPrevented: overEv.defaultPrevented,
            col1Count: document.querySelectorAll('.col1 .card').length,
            col2Count: document.querySelectorAll('.col2 .card').length,
            col2Text: document.querySelector('.col2 .card')?.textContent.trim()
        };
    ">>),
    ?assertEqual(true, maps:get(<<"overPrevented">>, Res)),
    ?assertEqual(0, maps:get(<<"col1Count">>, Res)),
    ?assertEqual(1, maps:get(<<"col2Count">>, Res)),
    ?assertEqual(<<"Task A">>, maps:get(<<"col2Text">>, Res)).

source_map_vlq_test() ->
    Map = lyn_source_map:v3(<<"out.js">>, <<"in.lyne">>, <<"a() -> <div/>.\n">>, [{1, 1}, {2, 1}]),
    Decoded = lyn_json:decode(Map),
    ?assertEqual(3, maps:get(<<"version">>, Decoded)),
    ?assertEqual([<<"in.lyne">>], maps:get(<<"sources">>, Decoded)).

%% `<b>{12}</b>` is the number 12, not the character with that code; text given as a list of characters stays text
numbers_and_character_lists_test() ->
    {ok, _} = application:ensure_all_started(lyn),
    Src = <<"-module(numbers_page).\n-component.\nnumbers_page(P) ->\n    A = maps:get(<<\"a\">>, P),\n    <p><b>{A}</b><i>{[<s>{X}</s> || X <- [A]]}</i><u>{[X || X <- [A, A]]}</u></p>.\n">>,
    lyn_file_compiler:compile_and_load(Src, #{file => <<"numbers_page.lyne">>}),
    Draw = fun(A) -> lyn_html:render_children(numbers_page:'__lyn_render_numbers_page'(#{<<"a">> => A})) end,
    [?assertEqual(<<"<p><b>", N/binary, "</b><i><s>", N/binary, "</s></i><u>", N/binary, N/binary, "</u></p>">>, Draw(binary_to_integer(N)))
        || N <- [<<"0">>, <<"8">>, <<"12">>, <<"32">>, <<"65">>, <<"126">>, <<"233">>, <<"8364">>]],
    ?assertEqual(<<"<p><b>ab</b><i><s>ab</s></i><u>abab</u></p>">>, Draw("ab")).

%% `window.prompt(...)` is the browser's own, not the text "window" with a dot behind it; a name that the browser
%% doesn't have is a mistake when it is compiled, not when somebody clicks
browser_objects_test() ->
    application:ensure_all_started(lyn),
    Src = fun(Obj) -> <<"-module(test_objects).\nask() ->\n    Answer = state(<<\"none\">>),\n"
        "    <button onClick={fun() -> Answer := ", Obj/binary, ".prompt(<<\"Why?\">>) end}>{Answer}</button>.\n">> end,
    _ = lyn_file_compiler:compile_and_load(Src(<<"window">>), #{file => <<"objects.lyne">>}),
    lyn_component_registry:reset_page_usage(),
    Rendered = lyn_html:render_children(test_objects:ask()),
    Doc = <<"<!DOCTYPE html><html><body>", Rendered/binary, "<script data-lyn-components>", (lyn_component_registry:page_js(#{}))/binary, "</script></body></html>">>,
    ?assertMatch({ok, #{<<"result">> := <<"Why? Because">>}}, lyn_test:browser_eval(Doc, <<"
        window.prompt = (q) => q + ' Because';
        document.querySelector('button').click();
        await flush();
        return document.querySelector('button').textContent;
    ">>)),
    ?assertThrow({lyn_compile_error, #{line := 4, message := <<"The browser has no object widnow here", _/binary>>}},
        lyn_file_compiler:compile_and_load(Src(<<"widnow">>), #{file => <<"objects.lyne">>})).

%% `Var := Value` ends where an expression ends in Erlang: also at `of`, `catch` and `after`
assignments_in_try_test() ->
    application:ensure_all_started(lyn),
    Src = <<"-module(test_try_set).\n"
            "-page(\"/try-set\").\n"
            "try_set() ->\n"
            "    Said = state(<<\"nothing\">>),\n"
            "    Ask = fun(N) -> try Said := sprintf(<<\"got %d\">>, hd(N)) catch _:_ -> Said := <<\"failed\">> end end,\n"
            "    <p><b>{Said}</b><button class=\"good\" onClick={fun() -> Ask([7]) end}>a</button>"
            "<button class=\"bad\" onClick={fun() -> Ask([]) end}>b</button></p>.\n">>,
    _ = lyn_file_compiler:compile_and_load(Src, #{file => <<"try_set.lyne">>}),
    lyn_component_registry:reset_page_usage(),
    Rendered = lyn_html:render_children(test_try_set:try_set()),
    Doc = <<"<!DOCTYPE html><html><body>", Rendered/binary, "<script data-lyn-components>", (lyn_component_registry:page_js(#{}))/binary, "</script></body></html>">>,
    {ok, #{<<"result">> := Said}} = lyn_test:browser_eval(Doc, <<"
        const said = [];
        for (const name of ['good', 'bad']) {
            document.querySelector('.' + name).click();
            await flush();
            said.push(document.querySelector('b').textContent);
        }
        return said;
    ">>),
    ?assertEqual([<<"got 7">>, <<"failed">>], Said).

%% An attribute's text keeps its backslashes, on the server and in the browser; comments in markup are nothing, whatever
%% they hold, and a line of text may start like an attribute of the module
texts_and_comments_test() ->
    application:ensure_all_started(lyn),
    Field = <<"<input pattern=\"\\d+\" title=\"a\\nb, \\\"c\\\"\" />">>,
    Src = <<"%% it's a comment above the module\n"
            "-module(test_plain_texts). %% it's one behind it\n"
            "%% and \"one\" below\n"
            "-page(\"/plain-texts\").\n"
            "plain_texts(\n"
            "    Props %% it's (what the caller gives)\n"
            ") ->\n"
            "    Open = state(maps:get(<<\"open\">>, Props, false)),\n"
            "    <main>{/* it's a \"comment */}{%% it's one\n%% as well\n}\n"
            "-import(tea).\n"
            "        ", Field/binary, "<button onClick={fun() -> Open := true end}>open</button>\n"
            "        {case Open of true -> <i>{/* don't */}", Field/binary, "</i>; false -> <<>> end}</main>.\n">>,
    _ = lyn_file_compiler:compile_and_load(Src, #{file => <<"plain_texts.lyne">>}),
    lyn_component_registry:reset_page_usage(),
    Rendered = iolist_to_binary(lyn_html:render_children(test_plain_texts:plain_texts(#{}))),
    ?assertMatch({_, _}, binary:match(Rendered, <<"-import(tea).">>)),
    ?assertEqual(nomatch, binary:match(Rendered, <<"it's">>)),
    Doc = <<"<!DOCTYPE html><html><body>", Rendered/binary, "<script data-lyn-components>", (lyn_component_registry:page_js(#{}))/binary, "</script></body></html>">>,
    {ok, #{<<"result">> := Seen}} = lyn_test:browser_eval(Doc, <<"
        document.querySelector('button').click();
        await flush();
        return [...document.querySelectorAll('input')].map((i) => [i.getAttribute('pattern'), i.getAttribute('title')]);
    ">>),
    Texts = [<<"\\d+">>, <<"a\\nb, \"c\"">>],
    ?assertEqual([Texts, Texts], Seen),
    ?assertThrow({lyn_compile_error, #{message := <<"The value of title={...} is empty">>}},
                 lyn_jsx_parser:extract(<<"a() -> <p title={%% none\n}>x</p>.">>, <<"empty.lyne">>)).

%% `&amp;` is a `&` between tags and in quotes, as in HTML; a name that isn't known stays as written
names_of_characters_test() ->
    {_, #{0 := #{attrs := [#{value := Title}], children := [#{value := Text}]}}} =
        lyn_jsx_parser:extract(<<"a() -> <p title='a &amp; b &quot;&#8364;&#x20ac;&nope;'>&copy; x &amp;lt; &#0;&#55296; & y</p>.">>, <<"names.lyne">>),
    ?assertEqual({<<"a & b \"€€&nope;"/utf8>>, <<"© x &lt; &#0;&#55296; & y"/utf8>>}, {Title, Text}).

%% The order of a map's keys that both sides have, also in what is written as JSON
order_of_keys_test() ->
    M = #{b => 1, <<"a">> => 2, 10 => 3, <<"9">> => 4, <<"-3">> => 5, <<"007">> => 6, 1.5 => 7},
    ?assertEqual([<<"-3">>, <<"9">>, 10, <<"007">>, 1.5, <<"a">>, b], lyn_maps:keys(M)),
    ?assertEqual([5, 4, 3, 6, 7, 2, 1], lyn_maps:values(M)),
    ?assertEqual(<<"{\"-3\":5,\"9\":4,\"10\":3,\"007\":6,\"1.5\":7,\"a\":2,\"b\":1}">>, lyn_json:encode(M)),
    ?assertEqual(lyn_maps:values(M), lists:reverse(lyn_maps:fold(fun(_, V, A) -> [V | A] end, [], M))),
    ?assertEqual(1, lyn_maps:fold(fun(_, V, A) -> V + A end, 0, maps:iterator(#{x => 1}))),
    ?assertError({badmap, []}, lyn_maps:keys([])),
    ?assertError({badmap, x}, lyn_maps:to_list(x)).

%% Text outside ASCII needs no /utf8, alone, beside other segments and in patterns, and both sides show the same
text_is_utf8_test() ->
    application:ensure_all_started(lyn),
    Src = <<"-module(test_utf8_text).\n"
            "-page(\"/utf8-text\").\n"
            "utf8_text() ->\n"
            "    Name = state(<<\"Žofie…\">>),\n"
            "    Short = fun(<<\"Ž\", Rest/binary>>) -> Rest; (Other) -> Other end,\n"
            "    <p title={<<\"é\">>}><b>{sprintf(<<\"%d °C\">>, 7)} {Name} {Short(Name)} {<<\"→ \", (<<\"ä\"/utf8>>)/binary, \" €\">>}</b>"
            "<button onClick={fun() -> Name := <<\"Ždár\">> end}>a</button></p>.\n"/utf8>>,
    _ = lyn_file_compiler:compile_and_load(Src, #{file => <<"utf8_text.lyne">>}),
    lyn_component_registry:reset_page_usage(),
    Rendered = lyn_html:render_children(test_utf8_text:utf8_text()),
    Doc = <<"<!DOCTYPE html><html><body>", Rendered/binary, "<script data-lyn-components>", (lyn_component_registry:page_js(#{}))/binary, "</script></body></html>">>,
    {ok, #{<<"result">> := Seen}} = lyn_test:browser_eval(Doc, <<"
        const seen = [document.querySelector('p').getAttribute('title'), document.querySelector('b').textContent];
        document.querySelector('button').click();
        await flush();
        return [...seen, document.querySelector('b').textContent];
    ">>),
    ?assertEqual([<<"é"/utf8>>, <<"7 °C Žofie… ofie… → ä €"/utf8>>, <<"7 °C Ždár dár → ä €"/utf8>>], Seen).
