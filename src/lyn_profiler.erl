-module(lyn_profiler).

%% Request, SQL, and RPC profiler for Lyn Studio (`GET /_lyn/studio/api/profiler`, the shape of docs/studio-api.md).
%%
%% Kept in memory, newest first, at most 80 requests, each with at most 50 queries; only in development. Secrets stay
%% out (lyn_redact): by the names of headers, fields and columns, and by a server function's parameters, whose
%% arguments are sent by position.

-include("lyn.hrl").

-export([
    start_request/1,
    set_route/4,
    record_sql/3, record_sql/4, record_sql/5,
    record_error/3,
    finish_request/2,
    record_compile/3,
    last_compile/0,
    entries/0,
    recent/0,
    clear/0
]).

-define(MAX_ENTRIES, 80).
-define(MAX_QUERIES, 50).
-define(MAX_BODY, 4096).
-define(MAX_PREVIEW, 512).

start_request(#lyn_req{}) ->
    lyn_state:put_req(profiler, #{
        start_us => erlang:monotonic_time(microsecond),
        sql => [],
        sql_count => 0,
        sql_us => 0,
        error => undefined,
        route => undefined
    }),
    ok.

%% What answered the request: `Kind` page | endpoint | rpc
set_route(Kind, Pattern, Handler, Params) ->
    update(fun(P) -> P#{route => #{<<"kind">> => Kind, <<"pattern">> => Pattern, <<"handler">> => Handler,
                                   <<"params">> => Params}} end).

record_sql(Sql, Bindings, DurUs) ->
    record_sql(Sql, Bindings, DurUs, undefined).

record_sql(Sql, Bindings, DurUs, Rows) ->
    record_sql(default, Sql, Bindings, DurUs, Rows).

record_sql(Connection, Sql, Bindings, DurUs, Rows) ->
    update(fun(#{sql := Sqls, sql_count := Count, sql_us := Total} = P) ->
        Kept = case Count < ?MAX_QUERIES of
            true ->
                [#{<<"connection">> => Connection, <<"sql">> => Sql, <<"bindings">> => Bindings,
                   <<"rows">> => case Rows of N when is_integer(N) -> N; _ -> 0 end,
                   <<"durationMs">> => ms(DurUs), <<"time">> => (erlang:system_time(microsecond) - DurUs) / 1000000} | Sqls];
            false -> Sqls
        end,
        P#{sql := Kept, sql_count := Count + 1, sql_us := Total + DurUs}
    end).

%% The exception that a request ended with
record_error(Class, Reason, Stack) ->
    update(fun(P) -> P#{error := {Class, Reason, Stack}} end).

update(Fun) ->
    case lyn_state:get_req(profiler) of
        undefined -> ok;
        P -> lyn_state:put_req(profiler, Fun(P)), ok
    end.

finish_request(#lyn_req{path = Path} = Req, #lyn_res{} = Res) ->
    case lyn_state:get_req(profiler) of
        undefined -> ok;
        #{start_us := S} = Kept ->
            case tool_path(Path) of
                true -> ok;
                false ->
                    try record(Req, Res, erlang:monotonic_time(microsecond) - S, Kept)
                    catch _:_ -> ok
                    end
            end
    end.

tool_path(<<"/_lyn/studio", _/binary>>) -> true;
tool_path(<<"/_lyn/admin", _/binary>>) -> true;
tool_path(<<"/_lyn/hmr", _/binary>>) -> true;
tool_path(<<"/_lyn/runtime.js">>) -> true;
tool_path(<<"/_lyn/nav.js">>) -> true;
%% (also at another prefix: a sign-in there has a password in it)
tool_path(Path) -> lyn_admin:handles(Path).

record(#lyn_req{method = M, path = P, query_string = Qs, query = Q, remote_ip = Ip, headers = H} = Req,
       #lyn_res{status = Status, headers = RH, body = RB}, DurUs, #{sql := Sqls, sql_count := Count, sql_us := SqlUs, error := Error, route := Route}) ->
    RouteParams = case Route of #{<<"params">> := RP} -> RP; _ -> #{} end,
    {Kind, Sent} = request_body(Req),
    {Body, ArgSecrets} = case Sent of
        #{} when is_map_key(<<"fn">>, Sent); is_map_key(<<"batch">>, Sent) -> redact_rpc(Sent);
        _ -> {Sent, []}
    end,
    Secrets = lists:usort(ArgSecrets ++ lyn_redact:secrets(Q) ++ lyn_redact:secrets(RouteParams)
                          ++ case Kind of text -> []; _ -> lyn_redact:secrets(Body) end),
    ShownBody = case Kind of
        text -> body_text(Body, Secrets);
        _ -> lyn_redact:value(Body, Secrets)
    end,
    RespBody = iolist_to_binary(RB),
    Now = erlang:system_time(microsecond),
    Entry = #{
        <<"id">> => binary:encode_hex(crypto:strong_rand_bytes(4), lowercase),
        <<"time">> => clock(Now),
        <<"timestamp">> => Now / 1000000,
        <<"method">> => M,
        <<"uri">> => lyn_redact:text(case Qs of <<>> -> P; _ -> <<P/binary, "?", Qs/binary>> end, Secrets),
        <<"path">> => lyn_redact:forget(P, Secrets),
        <<"ip">> => Ip,
        <<"status">> => Status,
        <<"durationMs">> => ms(DurUs),
        <<"memoryMb">> => round(erlang:memory(total) / 10485.76) / 100,
        <<"route">> => case Route of undefined -> null; _ -> lyn_redact:value(Route, Secrets) end,
        <<"params">> => #{
            <<"query">> => lyn_redact:value(Q, Secrets),
            <<"route">> => lyn_redact:value(RouteParams, Secrets),
            <<"body">> => ShownBody,
            <<"rpc">> => case Body of #{<<"fn">> := _} -> ShownBody; #{<<"batch">> := _} -> ShownBody; _ -> null end
        },
        <<"headers">> => lyn_redact:headers(H, Secrets),
        <<"context">> => #{
            <<"user">> => user_summary(Secrets),
            <<"isImpersonating">> => safe(fun lyn_auth:is_impersonating/0, false) =:= true,
            <<"values">> => case safe(fun lyn_context:all/0, #{}) of C when is_map(C) -> lyn_redact:value(C, Secrets); _ -> #{} end
        },
        <<"response">> => #{
            <<"status">> => Status,
            <<"size">> => byte_size(RespBody),
            <<"headers">> => lyn_redact:headers(RH, Secrets),
            <<"preview">> => preview(RespBody, Secrets)
        },
        <<"queryCount">> => Count,
        <<"totalSqlMs">> => ms(SqlUs),
        <<"queries">> => [shown_query(Query, Secrets) || Query <- lists:reverse(Sqls)],
        <<"error">> => case Error of
            {Class, Reason, Stack} -> lyn_mask:secrets(lyn_redact:text(error_text(Class, Reason, Stack), Secrets));
            undefined when Status >= 500 -> lyn_mask:secrets(lyn_redact:text(error_of(RespBody), Secrets));
            undefined -> null
        end
    },
    %% (one at a time: two requests that end together must both be kept)
    global:trans({?MODULE, self()}, fun() ->
        Prev = lyn_state:get_global(profiler, entries, []),
        lyn_state:put_global(profiler, entries, lists:sublist([Entry | Prev], ?MAX_ENTRIES))
    end, [node()]),
    ok.

clock(Us) ->
    {_, {Hh, Mi, Ss}} = calendar:system_time_to_local_time(Us div 1000000, second),
    iolist_to_binary(io_lib:format("~2..0B:~2..0B:~2..0B", [Hh, Mi, Ss])).

error_text(Class, Reason, Stack) ->
    At = case [{F, L} || {_, _, _, Info} <- Stack, F <- [proplists:get_value(file, Info)], F =/= undefined, L <- [proplists:get_value(line, Info, 0)]] of
        [{File, Line} | _] -> io_lib:format(" (~ts:~p)", [File, Line]);
        [] -> []
    end,
    unicode:characters_to_binary([io_lib:format("~0tp:~0tp", [Class, Reason]), At]).

error_of(Body) ->
    case lyn_json:decode_safe(Body) of
        {ok, #{<<"error">> := E}} when is_binary(E) -> E;
        _ -> <<"Server error">>
    end.

%% The request's fields, or its text when it has none that can be read
request_body(#lyn_req{body = <<>>}) -> {none, null};
request_body(#lyn_req{json = Json}) when is_map(Json); is_list(Json) -> {json, Json};
request_body(#lyn_req{form = Form}) when map_size(Form) > 0 -> {form, Form};
request_body(#lyn_req{body = Body}) ->
    %% JSON sent as text, too
    case lyn_bytes:trim(Body) of
        <<C, _/binary>> when C =:= ${; C =:= $[ ->
            case lyn_json:decode_safe(Body) of
                {ok, V} when is_map(V); is_list(V) -> {json, V};
                _ -> {text, Body}
            end;
        _ -> {text, Body}
    end.

body_text(Body, Secrets) ->
    Part = lyn_redact:cut(Body, ?MAX_BODY),
    case {is_text(Part), byte_size(Body) > ?MAX_BODY} of
        {false, _} -> <<"(", (integer_to_binary(byte_size(Body)))/binary, " bytes)">>;
        {true, true} -> <<(lyn_redact:text(Part, Secrets))/binary, "… (truncated)"/utf8>>;
        {true, false} -> lyn_redact:text(Part, Secrets)
    end.

%% Server functions take their arguments by position: the names are the function's parameters. A function that isn't
%% known keeps none of its text arguments. Gives the masked payload, and what was masked.
redact_rpc(#{<<"batch">> := Calls} = Payload) when is_list(Calls) ->
    {Shown, Secrets} = lists:unzip([case C of #{} -> redact_rpc(C); _ -> {C, []} end || C <- Calls]),
    {Payload#{<<"batch">> := Shown}, lists:append(Secrets)};
redact_rpc(#{<<"fn">> := Fn, <<"args">> := Args} = Payload) when is_list(Args) ->
    Names = case is_binary(Fn) andalso lyn_server_registry:get_fn(Fn) of
        #{params := Ps} when Ps =/= [] -> Ps;
        _ -> undefined
    end,
    {Shown, Secrets} = lists:unzip([
        begin
            Name = case Names of undefined when is_binary(V) -> <<"secret">>; undefined -> <<>>; _ -> lists:nth(min(I, length(Names)), Names) end,
            case lyn_redact:sensitive(Name) of
                true -> {lyn_redact:mask(), lyn_redact:secrets(Name, V)};
                false -> {V, []}
            end
        end || {I, V} <- lists:enumerate(Args)]),
    {Payload#{<<"args">> := Shown}, lists:append(Secrets)};
redact_rpc(Payload) -> {Payload, []}.

shown_query(#{<<"connection">> := Connection, <<"sql">> := Sql, <<"bindings">> := Bindings} = Query, Secrets) ->
    Query#{<<"connection">> := lyn_redact:value(Connection, []), <<"sql">> := lyn_redact:statement(Sql, Secrets),
           <<"bindings">> := lyn_redact:bindings(Sql, Bindings, Secrets)}.

preview(<<>>, _) -> null;
preview(Body, Secrets) ->
    case lyn_bytes:trim(binary:part(Body, 0, min(64, byte_size(Body)))) of
        <<C, _/binary>> when C =:= ${; C =:= $[ ->
            case lyn_json:decode_safe(Body) of
                {ok, V} when is_map(V); is_list(V) -> lyn_redact:value(V, Secrets);
                _ -> preview_text(Body, Secrets)
            end;
        _ -> preview_text(Body, Secrets)
    end.

%% (the secrets go before the cut, which could leave half of one)
preview_text(Body, Secrets) ->
    Part = lyn_redact:cut(Body, 16 * ?MAX_PREVIEW),
    case is_text(Part) of
        false -> <<"(", (integer_to_binary(byte_size(Body)))/binary, " bytes)">>;
        true ->
            Text = lyn_redact:forget(Part, Secrets),
            case byte_size(Text) > ?MAX_PREVIEW of
                true -> <<(lyn_redact:text(lyn_redact:cut(Text, ?MAX_PREVIEW), Secrets))/binary, "…"/utf8>>;
                false -> lyn_redact:text(Text, Secrets)
            end
    end.

is_text(B) -> is_binary(unicode:characters_to_binary(B)).

user_summary(Secrets) ->
    case safe(fun lyn_auth:user/0, undefined) of
        U0 when is_map(U0) ->
            U = lyn_auth:with_id(U0),
            S = maps:with([<<"id">>, <<"name">>, <<"fullName">>, <<"email">>, <<"role">>, <<"status">>], U),
            case map_size(S) of 0 -> null; _ -> lyn_redact:value(S, Secrets) end;
        _ -> null
    end.

%% The last compile of the project's files, for Studio's overview
record_compile(DurUs, Compiled, Total) ->
    Now = erlang:system_time(microsecond),
    lyn_state:put_global(profiler, last_compile, #{
        <<"durationMs">> => ms(DurUs),
        <<"compiledFiles">> => Compiled,
        <<"totalFiles">> => Total,
        <<"time">> => clock(Now),
        <<"timestamp">> => Now / 1000000
    }),
    ok.

last_compile() ->
    case lyn_state:get_global(profiler, last_compile) of
        undefined -> null;
        C -> C
    end.

entries() ->
    lyn_state:get_global(profiler, entries, []).

%% (the name it had before)
recent() -> entries().

clear() ->
    lyn_state:put_global(profiler, entries, []),
    ok.

ms(Us) -> round(Us / 10) / 100.

safe(Fun, Default) ->
    try Fun() catch _:_ -> Default end.
