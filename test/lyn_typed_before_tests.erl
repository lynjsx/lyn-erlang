-module(lyn_typed_before_tests).
-include_lib("eunit/include/eunit.hrl").

%% What a visitor typed or chose in a served page before its scripts ran, in inputs inside a block: it stays when the
%% server wrote the input for the state's value. The page is served by an app and run by test/typed-before.js (lyn-php's
%% but for its paths), in the small DOM of test/fake-dom.js and, where jsdom is installed, in that.

%% Each input in a block that keeps the server's elements ({in}: keep) and in one that builds them again (copy)
fields(In) ->
    iolist_to_binary(string:replace(
        "        <input id=\"{in}-text\" value={Text} onInput={fun(Ev) -> Text := Ev.target.value end}/>\n"
        "        <input id=\"{in}-search\" type=\"search\" value={Text}/>\n"
        "        <input id=\"{in}-email\" type=\"email\" value={Mail}/>\n"
        "        <input id=\"{in}-number\" type=\"number\" value={Num} onInput={fun(Ev) -> Num := binary_to_integer(Ev.target.value) end}/>\n"
        "        <input id=\"{in}-range\" type=\"range\" value={Num}/>\n"
        "        <input id=\"{in}-date\" type=\"date\" value={Day}/>\n"
        "        <input id=\"{in}-null\" value={None}/>\n"
        "        <input id=\"{in}-false\" value={No}/>\n"
        "        <input id=\"{in}-zero\" value={Zero}/>\n"
        "        <input id=\"{in}-true\" value={Yes}/>\n"
        "        <input id=\"{in}-free\" type=\"range\"/>\n"
        "        <input id=\"{in}-hidden\" type=\"hidden\" value={Text}/>\n"
        "        <input id=\"{in}-file\" type=\"file\"/>\n"
        "        <input id=\"{in}-on\" type=\"checkbox\" value={Text} checked={Yes} onChange={fun(Ev) -> Yes := Ev.target.checked end}/>\n"
        "        <input id=\"{in}-off\" type=\"checkbox\" value={None} checked={No}/>\n"
        "        <input id=\"{in}-left\" type=\"checkbox\" checked={Yes}/>\n"
        "        <input id=\"{in}-alone\" type=\"radio\" value={None} checked={Yes}/>\n"
        "        <input id=\"{in}-a\" type=\"radio\" name=\"{in}\" value=\"a\" checked={Pick =:= <<\"a\">>}/>\n"
        "        <input id=\"{in}-b\" type=\"radio\" name=\"{in}\" value=\"b\" checked={Pick =:= <<\"b\">>}/>\n"
        "        <input id=\"{in}-c\" type=\"radio\" name=\"{in}\" value=\"c\" checked={Pick =:= <<\"c\">>}/>\n", "{in}", In, all)).

source() ->
    ["-page(\"/\").\n\nindex() ->\n"
     "    N = state(0),\n    Open = state(true),\n    Text = state(<<\"saved\">>),\n    Mail = state(<<\"saved@example.com\">>),\n    Num = state(5),\n"
     "    Day = state(<<\"2026-01-02\">>),\n    None = state(null),\n    No = state(false),\n    Zero = state(0),\n    Yes = state(true),\n"
     "    Pick = state(<<\"a\">>),\n    Rows = state([1, 2, 3]),\n"
     "    <form>\n        <p id=\"n\">{N}</p>\n"
     "        <div>{case Open of true -> <section>{N}\n", fields("keep"), "<input id=\"both-keep\" type=\"radio\" name=\"both\" checked={Pick =:= <<\"b\">>}/></section>; false -> null end}</div>\n"
     "        <div>{case Open of true -> <section><b>x</b><i>{N}</i>{case N >= 0 of true -> <u>\n", fields("copy"),
     "<input id=\"both-copy\" type=\"radio\" name=\"both\" checked={Pick =:= <<\"a\">>}/></u>; false -> null end}</section>; false -> null end}</div>\n"
     "        <ul>{[<li key={R}><b>{N}</b>{case R > 0 of true -> <u><input id={<<\"row-\", (integer_to_binary(R))/binary>>} type=\"radio\" name=\"row\" checked={R =:= Zero + 1}/></u>; false -> null end}</li> || R <- Rows]}</ul>\n"
     "    </form>.\n"].

with_page(Source, Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    Dir = lyn_test:tmp_dir("typed"),
    ok = filelib:ensure_dir(filename:join([Dir, "ui", "x"])),
    ok = file:write_file(filename:join(Dir, "lyn.json"), <<"{\"navigation\": \"mpa\", \"hotReload\": false}">>),
    ok = file:write_file(filename:join([Dir, "ui", "index.lyne"]), Source),
    lyn_state:clear_req(),
    try
        C = lyn_test:new(Dir),
        #{status := 200, body := Html} = lyn_test:get(C, <<"/">>),
        Fun(Dir, whole(C, Html))
    after lyn_state:clear_req(), file:del_dir_r(Dir) end.

%% The page with the runtime's scripts in it instead of their addresses
whole(C, Html) ->
    case re:run(Html, <<"<script src=\"([^\"]*)\"[^>]*></script>">>, [{capture, all, index}]) of
        nomatch -> Html;
        {match, [{At, L}, {A, N}]} ->
            #{status := 200, body := Script} = lyn_test:get(C, binary:part(Html, A, N)),
            Safe = binary:replace(Script, <<"</script">>, <<"<\\/script">>, [global]),
            whole(C, <<(binary:part(Html, 0, At))/binary, "<script>", Safe/binary, "</script>", (binary:part(Html, At + L, byte_size(Html) - At - L))/binary>>)
    end.

run_node(Args) ->
    Port = open_port({spawn_executable, os:find_executable("node")}, [{args, Args}, binary, exit_status, stderr_to_stdout, hide]),
    said(Port, <<>>).
said(Port, Text) ->
    receive {Port, {data, B}} -> said(Port, <<Text/binary, B/binary>>); {Port, {exit_status, S}} -> {S, string:trim(Text)} end.

typed_before_test_() ->
    case os:find_executable("node") of
        false ->
            [?_assertEqual(false, os:getenv("CI"))];
        _ ->
            Doms = case run_node(["-e", "require.resolve('jsdom', {paths: [process.cwd(), ...(process.env.NODE_PATH || '').split(':')]})"]) of
                {0, _} -> ["fake", "jsdom"];
                _ -> ["fake"]
            end,
            {timeout, 240, fun() ->
                %% (CI installs it)
                ?assert(os:getenv("CI") =:= false orelse length(Doms) =:= 2),
                with_page(source(), fun(Dir, Page) ->
                    ?assertMatch({_, _}, binary:match(Page, <<"<input id=\"keep-text\" value=\"saved\"">>)),
                    File = filename:join(Dir, "page.html"),
                    ok = file:write_file(File, Page),
                    [?assertEqual({Dom, {0, iolist_to_binary([Case, ": ok"])}}, {Dom, run_node(["test/typed-before.js", File, Case, Dom])})
                     || Dom <- Doms, Case <- ["inputs", "untouched", "typed", "reported", "chosen", "anotherState", "anotherChoice", "chosenFile"]]
                end)
            end}
    end.

%% A text that starts with a line break keeps it: browsers leave out the first one after <textarea>
textarea_test() ->
    Source = <<"-page(\"/\").\n\nindex() ->\n    <main><textarea value={<<\"\\n  two\">>}/><textarea value={<<\"\\r\\nx\">>}/><textarea value={<<\"a<b&\\nc\">>}/><textarea value={true}/>"
               "<textarea value={false}/><textarea value={null}/><textarea value={5}/><textarea value={\"\\nl\"}/><textarea>{<<\"child\">>}</textarea></main>.\n">>,
    with_page(Source, fun(_, Page) ->
        {match, Found} = re:run(Page, <<"<textarea>(.*?)</textarea>">>, [global, dotall, {capture, [1], binary}]),
        ?assertEqual([<<"\n\n  two">>, <<"\n\r\nx">>, <<"a&lt;b&amp;\nc">>, <<"1">>, <<>>, <<>>, <<"5">>, <<"\n\nl">>, <<"child">>], lists:append(Found))
    end).
