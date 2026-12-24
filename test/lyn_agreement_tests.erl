-module(lyn_agreement_tests).
-include_lib("eunit/include/eunit.hrl").

%% The same component, drawn by the server with a value and by the browser after a change to that value, must be the
%% same HTML. Each form below is a whole component whose value is V; they are all changed at once, through every value
%% and back, and compared with what the server writes for it.

values() ->
    [<<"undefined">>, <<"true">>, <<"false">>, <<"0">>, <<"1">>, <<"2">>, <<"-3">>, <<"1.5">>, <<"10">>, <<"65">>, <<"<<>>">>, <<"<<\"a\">>">>,
     <<"<<\"b & <i>c</i>\">>">>, <<"<<\"ä€\"/utf8>>"/utf8>>, <<"[]">>, <<"[1]">>, <<"[1, 2, 3]">>, <<"[<<\"x\">>, <<\"y\">>]">>, <<"#{}">>,
     <<"#{<<\"k\">> => 1}">>, <<"#{<<\"k\">> => <<\"t\">>, <<\"n\">> => [5]}">>,
     %% (keys of every kind, and more of them than Erlang keeps sorted)
     <<"#{<<\"zeta\">> => 1, 10 => 2, beta => 3, 9 => 4, <<\"-5\">> => 5, <<\"05\">> => 6, alpha => 7}">>,
     <<"maps:from_list([{<<\"k\", (integer_to_binary(I))/binary>>, I} || I <- lists:seq(1, 40)])">>, <<"maps:from_list([{integer_to_binary(I * 7), I} || I <- lists:seq(1, 40)])">>].

forms() ->
    [
        %% What the branches give: markup, text, a number, nothing
        <<"case V of 1 -> <b>one</b>; 2 -> <<\"two\">>; undefined -> undefined; _ -> 0 end">>,
        <<"case V of true -> <b>yes</b>; false -> <i>no</i>; _ -> <u>other</u> end">>,
        <<"case V of true -> true; false -> false; 1 -> <<>>; 2 -> []; _ -> <p>rest</p> end">>,
        <<"if V =:= true -> <b>t</b>; V =:= 1; V =:= 2 -> <i>few</i>; is_number(V), V < 0 -> <u>neg</u>; true -> undefined end">>,
        <<"if is_binary(V) -> <b>{V}</b>; is_number(V) -> V; true -> <i>-</i> end">>,
        %% A number is a number, also one that is the code of a letter or of a line break
        <<"if is_number(V) -> <p><b>{V}</b><i>{[V]}</i><u>{[X || X <- [V, V]]}</u><s>{case V of 65 -> [V, 66]; _ -> [10] end}</s></p>; true -> undefined end">>,
        %% Patterns
        <<"case V of [] -> <p>empty</p>; [One] -> <p>one {One}</p>; [H | T] -> <p>{H} and {length(T)}</p>; _ -> <p>no list</p> end">>,
        <<"case V of #{<<\"k\">> := K, <<\"n\">> := [N]} -> <p>{K}/{N}</p>; #{<<\"k\">> := K} -> <p>k {K}</p>; _ -> undefined end">>,
        <<"case {V, 7} of {<<\"a\">>, N} when N > 5 -> <p>pair {N}</p>; {1, _} -> <p>one</p>; _ -> <p>none</p> end">>,
        <<"case {V, V} of {X, X} when is_number(X) -> <p>{X + 1}</p>; {_, Y} when is_list(Y) -> <p>{length(Y)}</p>; _ -> <p>?</p> end">>,
        <<"case V of <<>> -> <p>blank</p>; <<\"a\">> -> <p>letter</p>; B when is_binary(B) -> <p>{string:length(B)} {string:uppercase(B)}</p>; _ -> [] end">>,
        %% Guards: only true holds, and a mistake in one is no match
        <<"case V of X when X -> <b>true only</b>; X when X > 1, is_number(X) -> <b>big</b>; X when length(X) > 1 -> <b>long</b>; _ -> <b>none</b> end">>,
        <<"case V of X when is_list(X), hd(X) =:= 1 -> <b>starts with 1</b>; X when map_size(X) =:= 1 -> <b>small map</b>; _ -> undefined end">>,
        <<"case V of X when not is_number(X) -> <b>no number</b>; X when X =< 0 orelse X rem 2 =:= 0 -> <b>even</b>; _ -> <b>odd</b> end">>,
        %% Order of terms of different kinds
        <<"if V > 1 -> <b>after</b>; V < 1 -> <b>before</b>; true -> <b>same</b> end">>,
        <<"if V =:= undefined -> <i>none</i>; V >= <<\"a\">> -> <b>text</b>; V < [] -> <b>below lists</b>; true -> <b>between</b> end">>,
        %% One in another
        <<"case is_number(V) of true -> case V > 0 of true -> <b>{V}</b>; false -> if V =:= 0 -> <<\"zero\">>; true -> <i>minus</i> end end; false -> if V =:= true -> <b>T</b>; true -> undefined end end">>,
        <<"<div>a{case V of 1 -> <b>one</b>; 2 -> <<\"two\">>; _ -> undefined end}b{if is_list(V) -> [<li>{I}</li> || I <- V]; true -> <<\"-\">> end}c</div>">>,
        <<"<>{case V of true -> <b>x</b>; _ -> undefined end}<hr/>{if V =:= 1 -> 1; true -> 0 end}</>">>,
        %% Values worked out in the branch
        <<"case V of N when is_number(N) -> Twice = N * 2, Label = <<\"twice \", (lyn:to_bin(Twice))/binary>>, <p title={Label}>{Label}</p>; _ -> Kind = <<\"none\">>, <p>{Kind}</p> end">>,
        <<"begin Is = is_binary(V), case Is of true -> <b>{V}</b>; false -> undefined end end">>,
        <<"if is_list(V) -> [First | _] = V ++ [0], <p>{First}</p>; true -> {A, B} = {1, 2}, <p>{A + B}</p> end">>,
        %% The text functions that go without a module name
        <<"if is_binary(V); is_number(V) -> <p>{to_string(V)}|{trim(<<\"  x \">>)}{trim(V)}|{strtoupper(V)}|{strtolower(V)}|{strlen(V)}|{slugify(V)}|{rawurlencode(V)}|{escape_html(V)}|{json_encode(V)}|{number_format(1234567, 2)}</p>; true -> undefined end">>,
        <<"if is_binary(V); is_number(V) -> <p>{str_contains(V, <<\"a\">>)} {str_starts_with(V, <<\"b\">>)} {str_ends_with(V, <<\">\">>)} {str_contains(V, <<>>)}</p>; true -> <p>{json_encode([V])}</p> end">>,
        <<"if is_number(V) -> <p>{sprintf(<<\"%05d|%-6s|%6s|%.2f|%x|%%\">>, V, V, V, V, 255)}</p>; is_binary(V) -> <p>{sprintf(<<\"[%s] [%.1s] [%d]\">>, V, V, V)}</p>; true -> <p>{json_encode(json_decode(<<\"{\\\"a\\\": [1, 2]}\">>))}</p> end">>,
        %% The server decides around it, with values of its own
        <<"case On of true -> case V of 1 -> <b>{Name}</b>; _ -> <i>{Name}</i> end; false -> <p>off</p> end">>,
        <<"case V of 1 -> case On of true -> <b>{Name}</b>; false -> <p>off</p> end; _ -> if Off -> <p>wrong</p>; true -> <u>{Name}</u> end end">>,
        <<"case Who of #{<<\"name\">> := Nm} when Nm =/= <<>> -> <p>{Nm}: {case V of true -> <<\"yes\">>; _ -> <<\"no\">> end}</p>; _ -> undefined end">>,
        %% Components as tags
        <<"case V of 1 -> <Badge label=\"one\" />; 2 -> <Badge label={Name}>inside {V}</Badge>; _ -> undefined end">>,
        <<"if is_number(V) -> <Badge label={<<\"n\", (lyn:to_bin(V))/binary>>} />; is_binary(V) -> <Kind of={V} />; true -> <Kind of={false} /> end">>,
        <<"case V of true -> <div><Kind of=\"a\" /><Kind of=\"zz\" /></div>; _ -> [<Kind key={K} of={K} /> || K <- [<<\"a\">>, <<\"b\">>]] end">>,
        %% Attributes
        <<"<p class={case V of 1 -> <<\"on\">>; _ -> undefined end} hidden={V =:= true} data-n={if is_number(V) -> V; true -> false end}>{case V of [_ | _] -> <<\"list\">>; _ -> <<>> end}</p>">>,
        <<"<a href={case V of <<\"a\">> -> <<\"javascript:alert(1)\">>; _ -> <<\"/x?a=1&b=2\">> end}>{V =:= <<\"a\">>}</a>">>,
        %% andalso and orelse give values
        <<"<p>{is_number(V) andalso V > 0 andalso <b>positive</b>}{V =:= true orelse <i>not true</i>}</p>">>,
        %% Comprehensions: filters, patterns that don't match, two generators
        <<"case V of L when is_list(L) -> <ul>{[<li>{X}</li> || X <- L, X =/= 2]}</ul>; _ -> undefined end">>,
        <<"<ul>{[<li>{K}={W}</li> || {K, W} <- [{1, V =:= 1}, nope, {2, 3}], K > 0]}{[<li>{X}{Y}</li> || X <- [1, 2], Y <- [V =:= X, <<\"e\">>], Y =/= false, Y =/= true]}</ul>">>,
        %% Local funs with clauses, and one that calls itself through another
        <<"begin Size = fun(0) -> <<\"nil\">>; (N) when is_number(N), N > 1 -> <<\"many\">>; (N) when is_number(N) -> <<\"few\">>; (_) -> <<\"?\">> end, <p>{Size(V)}</p> end">>,
        %% Names for characters
        <<"<p title=\"a &amp; b &lt;i&gt; &amp;lt; &quot;&#39;&#x20AC; &nope; &\" class={V =:= 1 andalso <<\"x\">>}>&copy; a &amp; b &amp;copy; &lt;b&gt; &hellip;&#8364;&#0; &nope; & {V =:= 1}</p>">>,
        %% The order of a map's keys, wherever it shows
        <<"if is_map(V) -> <p>{json_encode(V)} {[[to_string(K), <<\",\">>] || K <- maps:keys(V)]} {json_encode(maps:values(V))} {[to_string(K) || {K, _} <- maps:to_list(V)]} {maps:fold(fun(K, X, A) -> <<A/binary, (to_string(K))/binary, \"=\", (json_encode(X))/binary, \";\">> end, <<>>, V)}</p>; true -> undefined end">>,
        <<"if is_map(V) -> More = maps:merge(V#{<<\"m\">> => 0, 100 => 1}, #{a => 2}), <p>{json_encode(More)} {json_encode(maps:remove(<<\"zeta\">>, More))} {json_encode(maps:map(fun(_, X) -> [X] end, maps:put(<<\"b\">>, 1, V)))} {lists:map(fun(X) -> to_string(X) end, maps:keys(More))}</p>; true -> undefined end">>,
        <<"<p style={#{width => <<\"1px\">>, color => <<\"red\">>, 'border-top' => if is_number(V) -> V; true -> 1 end, border => 0}} class={#{zeta => true, <<\"alpha\">> => V =/= 1, mid => true}}>{classes([#{y => true, x => true}])}</p>">>,
        %% What isn't a map or a list is refused with Erlang's reason
        <<"<p>{try json_encode(maps:put(<<\"x\">>, 3, V)) catch error:{badmap, _} -> <<\"no map\">> end} {try json_encode(V#{y => 1}) catch error:{badmap, _} -> <<\"no map\">> end} {try maps:keys(V), 1 catch error:{badmap, _} -> <<\"no map\">> end} {try maps:get(<<\"k\">>, V), 1 catch error:{badmap, _} -> <<\"no map\">>; error:{badkey, W} -> W end} {try json_encode(V#{<<\"k\">> := 2}) catch error:{badmap, _} -> <<\"no map\">>; error:{badkey, W2} -> W2 end}</p>">>,
        <<"if is_binary(V) -> undefined; true -> <p>{try json_encode(V ++ [3]) catch error:badarg -> <<\"no list\">> end} {try json_encode([3] -- V) catch error:badarg -> <<\"no list\">> end} {try lists:map(fun(X) -> X end, V), 1 catch error:_ -> <<\"no list\">> end} {json_encode(maps:get(<<\"none\">>, #{}, V))}</p> end">>,
        <<"try case V of 1 -> error(one); X when is_number(X) -> <b>{10 / X}</b>; _ -> <i>none</i> end catch error:_ -> <u>caught</u> end">>
    ].

project_files() ->
    Numbered = lists:enumerate(forms()),
    Forms = [[
        "-component.\nform", integer_to_list(N), "(Props) ->\n"
        "    On = maps:get(<<\"on\">>, Props), Name = maps:get(<<\"name\">>, Props), Off = not On, Who = #{<<\"name\">> => Name},\n"
        "    V = context(<<\"v\">>, agreement_values:value(maps:get(<<\"i\">>, Props))),\n"
        "    ", F, ".\n\n"] || {N, F} <- Numbered],
    Buttons = [["<button class=\"to\" onClick={fun() -> V := ", V, " end}>", integer_to_list(I), "</button>"] || {I, V} <- lists:enumerate(values())],
    #{
        <<"lyn.json">> => <<"{\"sources\": [\"ui\"], \"debug\": false}">>,
        <<"ui/forms.lyne">> => [
            "-module(agreement_forms).\n\n"
            "-component.\nbadge(Props) -> <span class=\"badge\">{maps:get(<<\"label\">>, Props)}{maps:get(<<\"children\">>, Props, undefined)}</span>.\n\n"
            "-component.\nkind(#{<<\"of\">> := <<\"a\">>}) -> <b>letter a</b>;\n"
            "kind(#{<<\"of\">> := Of}) when is_binary(Of) -> <Badge label={Of} />;\nkind(_) -> undefined.\n\n"
            "-component.\ncontrols(Props) ->\n    V = context(<<\"v\">>, agreement_values:value(maps:get(<<\"i\">>, Props))),\n    <nav title={is_number(V)}>", Buttons, "</nav>.\n\n",
            Forms],
        <<"ui/values.lyne">> => ["-module(agreement_values).\n\n", lists:join(";\n", [["value(", integer_to_list(I), ") -> ", V] || {I, V} <- lists:enumerate(values())]), ".\n"],
        <<"ui/page.lyne">> => [
            "-module(agreement_page).\n-page(\"/\").\nindex() ->\n    I = binary_to_integer(lyn_page:query_param(<<\"i\">>, <<\"1\">>)),\n    <main><Controls i={I} />",
            [["<div id=\"f", integer_to_list(N), "\"><Form", integer_to_list(N), " i={I} on={true} name=\"Ada\" /></div>"] || {N, _} <- Numbered],
            "</main>.\n"]
    }.

case_and_if_agree_test_() ->
    {timeout, 120, fun() ->
        application:ensure_all_started(lyn),
        Dir = lyn_test:tmp_dir("agreement"),
        maps:foreach(fun(F, Text) ->
            Path = filename:join(Dir, binary_to_list(F)),
            ok = filelib:ensure_dir(Path),
            ok = file:write_file(Path, unicode:characters_to_binary(Text))
        end, project_files()),
        try
            Client = lyn_test:new(Dir),
            Pages = [begin
                R = lyn_test:get(Client, <<"/?i=", (integer_to_binary(I))/binary>>),
                ok = lyn_test:assert_status(R, 200),
                maps:get(body, R)
            end || I <- lists:seq(1, length(values()))],
            N = length(forms()),
            Script = [
                "const pages = ", lyn_json:encode(Pages), ";\n"
                "const clean = (html) => html.replace(/<script[^]*?<\\/script>/g, '').replace(/<!--[^]*?-->/g, '').replace(/ (data-pe-[a-z]+)(=\"[^\"]*\")?/g, '').replace(/;\"/g, '\"')\n"
                "  .replace(/<([a-z0-9]+)((?: [a-z-]+(?:=\"[^\"]*\")?)+)/g, (m, tag, attrs) => '<' + tag + attrs.match(/ [a-z-]+(?:=\"[^\"]*\")?/g).sort().join(''));\n"
                "const server = pages.map((html) => { const d = document.createElement('div'); d.innerHTML = html; return d; });\n"
                "const buttons = document.querySelectorAll('.to');\n"
                "const wrong = [];\n"
                "const order = [...pages.keys()].concat([...pages.keys()].reverse(), [0, 4, 2, 6, 1, 12, 8, 16, 3]);\n"
                "let before = 0;\n"
                "for (const i of order) {\n"
                "  buttons[i].click(); await flush();\n"
                "  for (let f = 1; f <= ", integer_to_list(N), "; f++) {\n"
                "    const want = clean(server[i].querySelector('#f' + f).innerHTML), got = clean(document.querySelector('#f' + f).innerHTML);\n"
                "    if (want !== got) wrong.push({ form: f, value: i + 1, before: before + 1, server: want, browser: got });\n"
                "  }\n"
                "  before = i;\n"
                "}\n"
                "return wrong;"],
            Wrong = case lyn_test:browser_eval(hd(Pages), unicode:characters_to_binary(Script)) of
                {ok, #{<<"result">> := W}} -> W;
                {error, Out} -> error({browser, binary_to_list(binary:part(Out, 0, min(3000, byte_size(Out))))})
            end,
            [?debugFmt("~ts~nvalue ~ts (after ~ts)~n server:  ~ts~n browser: ~ts", [lists:nth(F, forms()), lists:nth(I, values()), lists:nth(B, values()), S, C])
                || #{<<"form">> := F, <<"value">> := I, <<"before">> := B, <<"server">> := S, <<"browser">> := C} <- lists:sublist(Wrong, 12)],
            ?assertEqual([], [{F, I, B} || #{<<"form">> := F, <<"value">> := I, <<"before">> := B} <- Wrong])
        after
            file:del_dir_r(Dir)
        end
    end}.
