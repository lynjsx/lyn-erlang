-module(lyn_lsp).

%% Language Server Protocol (JSON-RPC 2.0 over stdio Content-Length framing) for `.lyne`:
%%   - Real-time `.lyne` compiler diagnostics (`textDocument/publishDiagnostics`)
%%   - Completions (`textDocument/completion`) for Lyn attributes, hooks, JSX tags & Erlang stdlib
%%   - Hover documentation (`textDocument/hover`)
%%   - Works cleanly on OTP 27-29 using raw byte framing (`standard_io_encoding latin1`)

-export([
    start/0,
    handle_message/2,
    diagnostics_for/2,
    completions/0,
    hover_doc/1
]).

start() ->
    ok = io:setopts(standard_io, [binary, {encoding, latin1}]),
    loop(#{docs => #{}}).

loop(State) ->
    case read_frame() of
        eof -> ok;
        {ok, Body} ->
            case lyn_json:decode_safe(Body) of
                {ok, Msg} when is_map(Msg) ->
                    case handle_message(Msg, State) of
                        {reply, Resp, State1} ->
                            write_frame(lyn_json:encode(Resp)),
                            loop(State1);
                        {notify, Notif, State1} ->
                            write_frame(lyn_json:encode(Notif)),
                            loop(State1);
                        {stop, Resp} ->
                            case Resp of undefined -> ok; _ -> write_frame(lyn_json:encode(Resp)) end,
                            ok;
                        {noreply, State1} ->
                            loop(State1)
                    end;
                _ ->
                    loop(State)
            end
    end.

read_frame() ->
    case read_headers(#{}) of
        eof -> eof;
        Hdrs ->
            Len = maps:get(<<"content-length">>, Hdrs, 0),
            case Len > 0 of
                false -> eof;
                true ->
                    case file:read(standard_io, Len) of
                        {ok, Data} when is_binary(Data) -> {ok, Data};
                        {ok, List} when is_list(List) -> {ok, list_to_binary(List)};
                        _ -> eof
                    end
            end
    end.

read_headers(Acc) ->
    case io:get_line(standard_io, "") of
        eof -> eof;
        {error, _} -> eof;
        Line0 ->
            Line = string:trim(to_bin(Line0)),
            case Line of
                <<>> ->
                    case maps:size(Acc) of
                        0 -> read_headers(Acc);
                        _ -> Acc
                    end;
                _ ->
                    case binary:split(Line, <<":">>) of
                        [K, V] ->
                            Key = string:lowercase(string:trim(K)),
                            Val = case Key of
                                <<"content-length">> ->
                                    try binary_to_integer(string:trim(V)) catch _:_ -> 0 end;
                                _ -> string:trim(V)
                            end,
                            read_headers(Acc#{Key => Val});
                        _ ->
                            read_headers(Acc)
                    end
            end
    end.

write_frame(JsonBin) ->
    Hdr = <<"Content-Length: ", (integer_to_binary(byte_size(JsonBin)))/binary, "\r\n\r\n">>,
    ok = file:write(standard_io, <<Hdr/binary, JsonBin/binary>>).

handle_message(#{<<"method">> := <<"initialize">>, <<"id">> := Id}, State) ->
    Resp = #{
        <<"jsonrpc">> => <<"2.0">>,
        <<"id">> => Id,
        <<"result">> => #{
            <<"capabilities">> => #{
                <<"textDocumentSync">> => 1,
                <<"completionProvider">> => #{<<"triggerCharacters">> => [<<"-">>, <<"<">>, <<":">>, <<".">>]},
                <<"hoverProvider">> => true,
                <<"documentSymbolProvider">> => true
            },
            <<"serverInfo">> => #{<<"name">> => <<"lyn-erlang-lsp">>, <<"version">> => <<"0.2.0">>}
        }
    },
    {reply, Resp, State};
handle_message(#{<<"method">> := <<"shutdown">>, <<"id">> := Id}, State) ->
    {reply, #{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id, <<"result">> => null}, State};
handle_message(#{<<"method">> := <<"exit">>}, _State) ->
    {stop, undefined};
handle_message(#{<<"method">> := <<"textDocument/didOpen">>, <<"params">> := #{<<"textDocument">> := #{<<"uri">> := Uri, <<"text">> := Text}}}, #{docs := Docs} = State) ->
    Diags = diagnostics_for(Uri, Text),
    Notif = #{
        <<"jsonrpc">> => <<"2.0">>,
        <<"method">> => <<"textDocument/publishDiagnostics">>,
        <<"params">> => #{<<"uri">> => Uri, <<"diagnostics">> => Diags}
    },
    {notify, Notif, State#{docs => Docs#{Uri => Text}}};
handle_message(#{<<"method">> := <<"textDocument/didChange">>, <<"params">> := #{<<"textDocument">> := #{<<"uri">> := Uri}, <<"contentChanges">> := Changes}}, #{docs := Docs} = State) ->
    Text = case lists:last(Changes) of #{<<"text">> := T} -> T; _ -> <<>> end,
    Diags = diagnostics_for(Uri, Text),
    Notif = #{
        <<"jsonrpc">> => <<"2.0">>,
        <<"method">> => <<"textDocument/publishDiagnostics">>,
        <<"params">> => #{<<"uri">> => Uri, <<"diagnostics">> => Diags}
    },
    {notify, Notif, State#{docs => Docs#{Uri => Text}}};
handle_message(#{<<"method">> := <<"textDocument/completion">>, <<"id">> := Id}, State) ->
    Resp = #{
        <<"jsonrpc">> => <<"2.0">>,
        <<"id">> => Id,
        <<"result">> => completions()
    },
    {reply, Resp, State};
handle_message(#{<<"method">> := <<"textDocument/documentSymbol">>, <<"id">> := Id, <<"params">> := #{<<"textDocument">> := #{<<"uri">> := Uri}}}, #{docs := Docs} = State) ->
    Text = maps:get(Uri, Docs, <<>>),
    Syms = document_symbols(Text),
    {reply, #{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id, <<"result">> => Syms}, State};
handle_message(#{<<"method">> := <<"textDocument/hover">>, <<"id">> := Id, <<"params">> := #{<<"textDocument">> := #{<<"uri">> := Uri}, <<"position">> := #{<<"line">> := Line, <<"character">> := Char}}}, #{docs := Docs} = State) ->
    Text = maps:get(Uri, Docs, <<>>),
    Word = word_at(Text, Line, Char),
    Res = case hover_doc(Word) of
        undefined -> null;
        Doc -> #{<<"contents">> => #{<<"kind">> => <<"markdown">>, <<"value">> => Doc}}
    end,
    {reply, #{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id, <<"result">> => Res}, State};
handle_message(_, State) ->
    {noreply, State}.

document_symbols(Text) ->
    Lines = binary:split(Text, <<"\n">>, [global]),
    {_, Acc} = lists:foldl(fun(Line, {Idx, Syms}) ->
        case re:run(Line, <<"^([A-Za-z][A-Za-z0-9_]*)\\s*\\(">>, [{capture, [1], binary}]) of
            {match, [Name]} ->
                Kind = case binary:first(Name) of
                    C when C >= $A, C =< $Z -> 5;
                    _ -> 12
                end,
                Range = #{
                    <<"start">> => #{<<"line">> => Idx, <<"character">> => 0},
                    <<"end">> => #{<<"line">> => Idx, <<"character">> => byte_size(Name)}
                },
                Sym = #{
                    <<"name">> => Name,
                    <<"kind">> => Kind,
                    <<"range">> => Range,
                    <<"selectionRange">> => Range
                },
                {Idx + 1, [Sym | Syms]};
            nomatch ->
                {Idx + 1, Syms}
        end
    end, {0, []}, Lines),
    lists:reverse(Acc).

diagnostics_for(Uri, Text) ->
    File = uri_to_path(Uri),
    try
        _ = lyn_file_compiler:compile_source(Text, #{file => File}),
        []
    catch
        throw:{lyn_compile_error, #{message := Msg, line := L, column := C}} ->
            L0 = max(0, L - 1),
            C0 = max(0, C - 1),
            [#{
                <<"range">> => #{
                    <<"start">> => #{<<"line">> => L0, <<"character">> => C0},
                    <<"end">> => #{<<"line">> => L0, <<"character">> => C0 + 10}
                },
                <<"severity">> => 1,
                <<"source">> => <<"lyn-erlang">>,
                <<"message">> => Msg
            }];
        _:Reason ->
            [#{
                <<"range">> => #{
                    <<"start">> => #{<<"line">> => 0, <<"character">> => 0},
                    <<"end">> => #{<<"line">> => 0, <<"character">> => 1}
                },
                <<"severity">> => 1,
                <<"source">> => <<"lyn-erlang">>,
                <<"message">> => iolist_to_binary(io_lib:format("~p", [Reason]))
            }]
    end.

completions() ->
    [
        #{<<"label">> => <<"state">>, <<"kind">> => 3, <<"detail">> => <<"Reactive component state: Qty = state(0)">>},
        #{<<"label">> => <<"context">>, <<"kind">> => 3, <<"detail">> => <<"Shared page context: Theme = context(<<\"theme\">>, <<\"dark\">>)">>},
        #{<<"label">> => <<"live">>, <<"kind">> => 3, <<"detail">> => <<"Real-time reactive data: Items = live(list_items()), with an -rpc function">>},
        #{<<"label">> => <<"call">>, <<"kind">> => 3, <<"detail">> => <<"HTTP state: {Data, Loading, Err, Run} = call(<<\"/api/stats\">>, #{initial => #{}})">>},
        #{<<"label">> => <<"navigate">>, <<"kind">> => 3, <<"detail">> => <<"SPA navigation: navigate(<<\"/dashboard\">>)">>},
        #{<<"label">> => <<"can">>, <<"kind">> => 3, <<"detail">> => <<"Permission check: can(<<\"tasks.write\">>)">>},
        #{<<"label">> => <<"classes">>, <<"kind">> => 3, <<"detail">> => <<"Conditional CSS class list helper">>},
        #{<<"label">> => <<"-page(\"/\").">>, <<"kind">> => 14, <<"detail">> => <<"Expose component as an HTTP page route">>},
        #{<<"label">> => <<"-route({get, \"/api/\"}).">>, <<"kind">> => 14, <<"detail">> => <<"Expose function as a JSON HTTP endpoint">>},
        #{<<"label">> => <<"-rpc.">>, <<"kind">> => 14, <<"detail">> => <<"Browser code of this app may call this function">>},
        #{<<"label">> => <<"-admin(#{title => <<\"...\">>}).">>, <<"kind">> => 14, <<"detail">> => <<"A form for this function in /_lyn/admin">>},
        #{<<"label">> => <<"-permission(<<\"...\">>).">>, <<"kind">> => 14, <<"detail">> => <<"Require RBAC permission">>},
        #{<<"label">> => <<"-rate_limit({60, 60}).">>, <<"kind">> => 14, <<"detail">> => <<"{Requests, Seconds}">>},
        #{<<"label">> => <<"-service(<<\"name\">>).">>, <<"kind">> => 14, <<"detail">> => <<"Assign function to a microservice">>}
    ].

hover_doc(<<"state">>) -> <<"**`state(Initial)`** — Declares client-side reactive state inside a `.lyne` component. Mutate via `Var := NewVal` or `set(Var, NewVal)`.">>;
hover_doc(<<"live">>) -> <<"**`live(list_items())` / `live(Channel, job_percent(Id))`** — State that follows the server. The function is marked `-rpc.`, and the browser asks it again after a change.">>;
hover_doc(<<"context">>) -> <<"**`context(Key, Default)`** — Reads shared context provided via `lyn:provide(Key, Val)` and stays synchronized across components.">>;
hover_doc(<<"call">>) -> <<"**`call(Url, Opts)`** — State of an HTTP request: `{Data, Loading, Error, Run, Status, Progress}`.">>;
hover_doc(<<"navigate">>) -> <<"**`navigate(Url)`** — Navigates to another page without a full reload when SPA navigation is enabled.">>;
hover_doc(<<"can">>) -> <<"**`can(Permission)`** — Checks whether the signed-in user holds `Permission` (supports wildcards like `tasks.*`). Server-ruled-out branches are pruned via BDD analysis.">>;
hover_doc(<<"page">>) -> <<"**`-page(Path).`** — Registers the following component function as a page route (supports `:id::int` typed params).">>;
hover_doc(<<"route">>) -> <<"**`-route({Method, Path}).`** — The following function answers this address with JSON, or with a `lyn_response`.">>;
hover_doc(<<"admin">>) -> <<"**`-admin(#{title => ...}).`** — Exposes the following function inside the `/_lyn/admin` console, and nowhere else.">>;
hover_doc(<<"rpc">>) -> <<"**`-rpc.`** — Browser code of this app may call the following function. Anybody can send that request: guard it.">>;
hover_doc(<<"auth">>) -> <<"**`-auth(true).`** / **`-auth(#{role => <<\"admin\">>}).`** — Only for signed-in users, or those with the role.">>;
hover_doc(<<"permission">>) -> <<"**`-permission(<<\"tasks.write\">>).`** — Only for users with this permission.">>;
hover_doc(<<"rate_limit">>) -> <<"**`-rate_limit({60, 10}).`** — 60 calls in 10 seconds for each visitor.">>;
hover_doc(<<"middleware">>) -> <<"**`-middleware([my_mw]).`** — Goes through `my_mw:call(Req, Next)` first.">>;
hover_doc(_) -> undefined.

word_at(Text, LineIdx, CharIdx) ->
    Lines = binary:split(Text, [<<"\r\n">>, <<"\n">>], [global]),
    case LineIdx >= 0 andalso LineIdx < length(Lines) of
        false -> <<>>;
        true ->
            Line = lists:nth(LineIdx + 1, Lines),
            case re:run(Line, <<"[A-Za-z_][A-Za-z0-9_]*">>, [global, {capture, all, index}]) of
                {match, Matches} ->
                    case [binary:part(Line, S, L) || [{S, L}] <- Matches, CharIdx >= S, CharIdx =< S + L] of
                        [W | _] -> W;
                        [] -> <<>>
                    end;
                nomatch -> <<>>
            end
    end.

uri_to_path(<<"file://", Rest/binary>>) -> Rest;
uri_to_path(U) -> U.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> list_to_binary(L).
