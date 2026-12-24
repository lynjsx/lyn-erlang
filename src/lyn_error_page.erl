-module(lyn_error_page).

%% The answer to an error that the app didn't answer itself.
%%
%% What an error tells (its message, the file and line, the source code, the stack) goes only to the developer: somebody
%% at this computer, by the rule of Lyn Studio (lyn_devguard), and in development. `lyne dev --host 0.0.0.0` and tunnels
%% let others in too: they get a plain page that says nothing about it. The terminal always has the details. Passwords
%% and keys are masked for everybody.

-include("lyn.hrl").

-export([compile_error/3, exception/5]).

-spec compile_error(map(), #lyn_req{}, #lyn_config{}) -> #lyn_res{}.
compile_error(#{file := File, line := Line, column := Col} = Err, Req, Cfg) ->
    Said = lyn_mask:secrets(lyn_compile_error:format(Err)),
    logger:error("~ts", [Said]),
    Msg = lyn_mask:message(maps:get(message, Err)),
    respond(Req, Cfg, #{<<"error">> => Said, <<"file">> => File, <<"line">> => Line}, fun() ->
        page(<<"Compile Error">>, <<".lyne Compile Error">>, [place(File, Line), $:, integer_to_binary(Col)], Msg, [snippet(File, Line)])
    end).

-spec exception(error | exit | throw, term(), list(), #lyn_req{}, #lyn_config{}) -> #lyn_res{}.
exception(Class, Reason, Stack, #lyn_req{method = M, path = P} = Req, Cfg) ->
    logger:error("~ts ~ts failed: ~ts~n~ts", [M, lyn_mask:secrets(P), lyn_mask:reason(Class, Reason), frames(Stack)]),
    Msg = lyn_mask:reason(Class, Reason),
    {File, Line} = source(Stack, Cfg#lyn_config.root),
    respond(Req, Cfg, #{<<"error">> => Msg, <<"file">> => File, <<"line">> => Line}, fun() ->
        Where = case File of null -> []; _ -> [place(File, Line)] end,
        Snippet = case File of null -> []; _ -> [snippet(filename:join(Cfg#lyn_config.root, File), Line)] end,
        page(<<"Server Error">>, <<"Unhandled Exception">>, [M, " ", lyn_mask:secrets(P), [[" in ", W] || W <- Where]], Msg,
             Snippet ++ [lyn_html:escape(unicode:characters_to_binary(frames(lists:sublist(Stack, 15))))])
    end).

respond(Req, #lyn_config{debug = Debug} = Cfg, Details, Page) ->
    Developer = Debug andalso not lyn_config:is_prod(Cfg) andalso lyn_devguard:developer(Req),
    Res = case {lyn_request:wants_json(Req), Developer} of
        {true, true} -> lyn_response:json(Details#{<<"ok">> => false}, 500);
        {true, false} -> lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Internal server error">>}, 500);
        {false, true} -> lyn_response:html(Page(), 500);
        {false, false} -> lyn_response:html(plain(Cfg), 500)
    end,
    lyn_response:with_header(Res, <<"cache-control">>, <<"no-store">>).

plain(Cfg) ->
    case lyn_config:is_prod(Cfg) of
        true -> <<"<h1>500 Internal Server Error</h1>">>;
        %% (the title and the line breaks: a page that is open shows this text over itself, see errorText() in hmr.js)
        false ->
            <<"<!DOCTYPE html>\n<html lang=\"en\">\n<head><meta charset=\"utf-8\"><title>Lyn error</title></head>\n"
              "<body>\n<h1>Something went wrong</h1>\n<p>The details are in the terminal of the development server, and in a browser"
              " on the developer's own computer.</p>\n</body>\n</html>\n">>
    end.

page(Title, Heading, Where, Msg, Blocks) ->
    unicode:characters_to_binary([
        <<"<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>">>, Title, <<" — Lyn Erlang</title>"/utf8,
          "<style>body{font-family:ui-sans-serif,system-ui,sans-serif;background:#0b0b14;color:#f1f5f9;margin:0;padding:32px}"
          ".card{max-width:900px;margin:0 auto;background:#141424;border:1px solid #2e2c44;border-radius:12px;padding:24px}"
          "h1{color:#f87171;margin:0 0 8px;font-size:22px}.loc{color:#a5b4fc;font-family:monospace;margin-bottom:16px}"
          "pre{background:#090912;padding:16px;border-radius:8px;overflow:auto;font-size:13px;line-height:1.6}"
          ".hl{background:#3b1824;display:block;margin:0 -16px;padding:0 16px}</style></head><body>"
          "<div class=\"card\"><h1>">>, Heading, <<"</h1><div class=\"loc\">">>, lyn_html:escape(iolist_to_binary(Where)), <<"</div><p>">>,
        lyn_html:escape(Msg), <<"</p>">>, [[<<"<pre>">>, B, <<"</pre>">>] || B <- Blocks, B =/= <<>>], <<"</div></body></html>">>
    ]).

place(File, Line) -> [File, $:, integer_to_binary(Line)].

%% The first place in the app's own files, named from its folder on
source(Stack, Root0) ->
    Root = unicode:characters_to_list(Root0),
    Places = [{filename:absname(F, Root), L} || {M, _, _, At} <- Stack, is_list(At), not lyn_check:is_erlang_module(M), {file, F} <- At, {line, L} <- At],
    case [{string:prefix(F, Root ++ "/"), L} || {F, L} <- Places, lists:prefix(Root ++ "/", F), filelib:is_regular(F)] of
        [{F, L} | _] -> {unicode:characters_to_binary(F), L};
        [] -> {null, null}
    end.

%% (the arguments of a call may hold a password: how many there were is enough)
frames(Stack) ->
    [io_lib:format("  ~ts:~ts/~w~ts~n", [atom_to_binary(M), atom_to_binary(F), A, case {proplists:get_value(file, At), proplists:get_value(line, At)} of
        {undefined, _} -> "";
        {File, Line} -> io_lib:format(" (~ts:~w)", [File, Line])
    end]) || {M, F, A, At} <- lyn_mask:stack(Stack), is_atom(M), is_atom(F)].

snippet(File, ErrLine) ->
    case file:read_file(File) of
        {ok, Bin} ->
            Lines = binary:split(Bin, [<<"\r\n">>, <<"\n">>], [global]),
            Start = max(1, ErrLine - 3),
            End = min(length(Lines), ErrLine + 3),
            iolist_to_binary([begin
                Text = [integer_to_binary(N), " | ", lyn_html:escape(lyn_mask:secrets(L))],
                case N =:= ErrLine of
                    true -> [<<"<span class=\"hl\">">>, Text, <<"</span>">>];
                    false -> [Text, "\n"]
                end
            end || {N, L} <- lists:enumerate(Start, lists:sublist(Lines, Start, max(0, End - Start + 1)))]);
        _ ->
            <<>>
    end.
