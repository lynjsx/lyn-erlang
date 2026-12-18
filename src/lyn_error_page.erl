-module(lyn_error_page).

-include("lyn.hrl").

-export([
    render_compile_error/2,
    render_exception/5
]).

render_compile_error(#{message := Msg, file := File, line := Line, column := Col}, #lyn_config{debug = true}) ->
    Snippet = read_snippet(File, Line),
    Html = <<"<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Compile Error — Lyn Erlang</title>"
             "<style>body{font-family:ui-sans-serif,system-ui,sans-serif;background:#0b0b14;color:#f1f5f9;margin:0;padding:32px}"
             ".card{max-width:900px;margin:0 auto;background:#141424;border:1px solid #2e2c44;border-radius:12px;padding:24px}"
             "h1{color:#f87171;margin:0 0 8px;font-size:22px}.loc{color:#a5b4fc;font-family:monospace;margin-bottom:16px}"
             "pre{background:#090912;padding:16px;border-radius:8px;overflow:auto;font-size:13px;line-height:1.6}"
             ".hl{background:#3b1824;display:block;margin:0 -16px;padding:0 16px}</style></head><body>"
             "<div class=\"card\"><h1>.lyne Compile Error</h1>"
             "<div class=\"loc\">", (lyn_html:escape(File))/binary, ":", (integer_to_binary(Line))/binary, ":", (integer_to_binary(Col))/binary, "</div>"
             "<p>", (lyn_html:escape(Msg))/binary, "</p>"
             "<pre>", Snippet/binary, "</pre></div></body></html>">>,
    lyn_response:html(Html, 500);
render_compile_error(_Err, _Cfg) ->
    lyn_response:html(<<"<h1>500 Internal Server Error</h1>">>, 500).

render_exception(Class, Reason, Stack, #lyn_req{method = M, path = P}, #lyn_config{debug = true}) ->
    Msg = iolist_to_binary(io_lib:format("~p: ~p", [Class, Reason])),
    StackText = iolist_to_binary([io_lib:format("  ~p~n", [Frame]) || Frame <- lists:sublist(Stack, 15)]),
    Html = <<"<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Server Error — Lyn Erlang</title>"
             "<style>body{font-family:ui-sans-serif,system-ui,sans-serif;background:#0b0b14;color:#f1f5f9;margin:0;padding:32px}"
             ".card{max-width:900px;margin:0 auto;background:#141424;border:1px solid #2e2c44;border-radius:12px;padding:24px}"
             "h1{color:#f87171;margin:0 0 8px;font-size:22px}.req{color:#a5b4fc;font-family:monospace;margin-bottom:16px}"
             "pre{background:#090912;padding:16px;border-radius:8px;overflow:auto;font-size:13px;line-height:1.5}</style></head><body>"
             "<div class=\"card\"><h1>Unhandled Exception</h1>"
             "<div class=\"req\">", (lyn_html:escape(M))/binary, " ", (lyn_html:escape(P))/binary, "</div>"
             "<p>", (lyn_html:escape(Msg))/binary, "</p>"
             "<pre>", (lyn_html:escape(StackText))/binary, "</pre></div></body></html>">>,
    lyn_response:html(Html, 500);
render_exception(_Class, _Reason, _Stack, _Req, _Cfg) ->
    lyn_response:html(<<"<h1>500 Internal Server Error</h1>">>, 500).

read_snippet(File, ErrLine) ->
    case file:read_file(binary_to_list(File)) of
        {ok, Bin} ->
            Lines = binary:split(Bin, [<<"\r\n">>, <<"\n">>], [global]),
            Start = max(1, ErrLine - 3),
            End = min(length(Lines), ErrLine + 3),
            Slice = lists:sublist(Lines, Start, max(0, End - Start + 1)),
            iolist_to_binary(lists:map(
                fun({Idx, L}) ->
                    Num = integer_to_binary(Idx),
                    Esc = lyn_html:escape(L),
                    case Idx =:= ErrLine of
                        true -> <<"<span class=\"hl\">", Num/binary, " | ", Esc/binary, "</span>">>;
                        false -> <<Num/binary, " | ", Esc/binary, "\n">>
                    end
                end,
                lists:enumerate(Start, Slice)
            ));
        _ ->
            <<>>
    end.
