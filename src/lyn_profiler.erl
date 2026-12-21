-module(lyn_profiler).

%% Request, SQL, and RPC profiler for Lyn Studio (`GET /_lyn/studio/api/profiler`, the shape of docs/studio-api.md).
%%
%% Kept in memory, newest first, at most 80 requests. Secrets stay out: the Cookie, Authorization and CSRF headers,
%% request fields named like a password or a token, a server function's arguments of such names (or every text
%% argument of a function that isn't known), and SQL bindings that repeat one of those values or look like a
%% password hash.

-include("lyn.hrl").

-export([
    start_request/1,
    set_route/4,
    record_sql/3, record_sql/4,
    record_rpc/3,
    finish_request/2,
    record_compile/3,
    last_compile/0,
    entries/0,
    recent/0,
    clear/0
]).

-define(MAX_ENTRIES, 80).
-define(MAX_BODY, 4096).
-define(MASK, <<"••••••••"/utf8>>).
-define(REDACT_HEADERS, [<<"cookie">>, <<"set-cookie">>, <<"authorization">>, <<"x-csrf-token">>, <<"x-api-key">>, <<"proxy-authorization">>]).
-define(REDACT_KEYS, [<<"password">>, <<"passwd">>, <<"pwd">>, <<"passphrase">>, <<"secret">>, <<"token">>, <<"api_key">>,
                      <<"apikey">>, <<"private_key">>, <<"credit_card">>, <<"cvv">>, <<"ssn">>]).

start_request(#lyn_req{}) ->
    lyn_state:put_req(profiler, #{
        start_us => erlang:monotonic_time(microsecond),
        sql => [],
        rpcs => [],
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
    update(fun(#{sql := Sqls} = P) ->
        Entry = #{
            <<"sql">> => Sql,
            <<"bindings">> => [plain(B) || B <- Bindings],
            <<"rows">> => case Rows of N when is_integer(N) -> N; _ -> 0 end,
            <<"durationMs">> => ms(DurUs)
        },
        P#{sql => [Entry | Sqls]}
    end).

record_rpc(Fqn, DurUs, Status) ->
    update(fun(#{rpcs := Rpcs} = P) ->
        P#{rpcs => [#{<<"fn">> => Fqn, <<"status">> => atom_to_binary(Status, utf8), <<"durationMs">> => ms(DurUs)} | Rpcs]}
    end).

update(Fun) ->
    case lyn_state:get_req(profiler) of
        undefined -> ok;
        P -> lyn_state:put_req(profiler, Fun(P)), ok
    end.

finish_request(#lyn_req{path = Path} = Req, #lyn_res{} = Res) ->
    case lyn_state:get_req(profiler) of
        undefined -> ok;
        #{start_us := S, sql := Sqls, rpcs := Rpcs, route := Route} ->
            case tool_path(Path) of
                true -> ok;
                false ->
                    try record(Req, Res, erlang:monotonic_time(microsecond) - S, lists:reverse(Sqls), lists:reverse(Rpcs), Route)
                    catch _:_ -> ok
                    end
            end
    end.

tool_path(<<"/_lyn/studio", _/binary>>) -> true;
tool_path(<<"/_lyn/admin", _/binary>>) -> true;
tool_path(<<"/_lyn/hmr", _/binary>>) -> true;
tool_path(<<"/_lyn/runtime.js">>) -> true;
tool_path(<<"/_lyn/nav.js">>) -> true;
tool_path(<<"/_lyn/hmr.js">>) -> true;
tool_path(_) -> false.

record(#lyn_req{method = M, path = P, query_string = Qs, query = Q, remote_ip = Ip, headers = H} = Req,
       #lyn_res{status = Status, headers = RH, body = RB}, DurUs, Sqls, Rpcs, Route) ->
    erlang:put(lyn_profiler_secrets, []),
    Body = request_body(Req),
    Rpc = case Body of
        #{<<"fn">> := Fn} = B when is_binary(Fn) -> redact_rpc(B);
        _ -> null
    end,
    Body1 = case Rpc of null -> Body; _ -> Rpc end,
    RespBody = iolist_to_binary(RB),
    Queries = [redact_query(Qy) || Qy <- lists:sublist(Sqls, 50)],
    TotalSql = lists:sum([maps:get(<<"durationMs">>, Qy) || Qy <- Sqls]),
    Error = case Status >= 500 of
        true -> error_of(RespBody);
        false -> null
    end,
    Now = erlang:system_time(microsecond),
    Entry = #{
        <<"id">> => binary:encode_hex(crypto:strong_rand_bytes(4), lowercase),
        <<"time">> => clock(Now),
        <<"timestamp">> => Now / 1000000,
        <<"method">> => M,
        <<"uri">> => case Qs of <<>> -> P; _ -> <<P/binary, "?", Qs/binary>> end,
        <<"path">> => P,
        <<"ip">> => Ip,
        <<"status">> => Status,
        <<"durationMs">> => ms(DurUs),
        <<"memoryMb">> => round(erlang:memory(total) / 10485.76) / 100,
        <<"route">> => case Route of undefined -> null; _ -> Route end,
        <<"params">> => #{
            <<"query">> => sanitize(Q, 0),
            <<"route">> => case Route of #{<<"params">> := RP} -> sanitize(RP, 0); _ -> #{} end,
            <<"body">> => Body1,
            <<"rpc">> => Rpc
        },
        <<"headers">> => redact_headers(H),
        <<"context">> => #{
            <<"user">> => user_summary(),
            <<"isImpersonating">> => safe(fun lyn_auth:is_impersonating/0, false) =:= true,
            <<"values">> => context_values()
        },
        <<"response">> => #{
            <<"status">> => Status,
            <<"size">> => byte_size(RespBody),
            <<"headers">> => redact_headers(RH),
            <<"preview">> => preview(RespBody, maps:get(<<"content-type">>, RH, <<>>))
        },
        <<"queryCount">> => length(Sqls),
        <<"totalSqlMs">> => round(TotalSql * 100) / 100,
        <<"queries">> => Queries,
        <<"rpcs">> => Rpcs,
        <<"error">> => Error
    },
    erlang:erase(lyn_profiler_secrets),
    Prev = lyn_state:get_global(profiler, entries, []),
    lyn_state:put_global(profiler, entries, lists:sublist([Entry | Prev], ?MAX_ENTRIES)),
    ok.

clock(Us) ->
    {_, {Hh, Mi, Ss}} = calendar:system_time_to_local_time(Us div 1000000, second),
    iolist_to_binary(io_lib:format("~2..0B:~2..0B:~2..0B", [Hh, Mi, Ss])).

error_of(Body) ->
    case lyn_json:decode_safe(Body) of
        {ok, #{<<"error">> := E}} when is_binary(E) -> E;
        _ -> <<"Server error">>
    end.

request_body(#lyn_req{body = <<>>}) -> null;
request_body(#lyn_req{json = Json}) when is_map(Json); is_list(Json) -> collect_and_sanitize(Json);
request_body(#lyn_req{form = Form}) when map_size(Form) > 0 -> collect_and_sanitize(Form);
request_body(#lyn_req{body = Body}) when byte_size(Body) > ?MAX_BODY ->
    <<(plain(binary:part(Body, 0, ?MAX_BODY)))/binary, "… (truncated)"/utf8>>;
request_body(#lyn_req{body = Body}) -> plain(Body).

collect_and_sanitize(V) ->
    collect_secrets(V),
    sanitize(V, 0).

collect_secrets(M) when is_map(M) ->
    maps:foreach(fun(K, V) ->
        case is_binary(K) andalso sensitive(K) of
            true -> remember(V);
            false -> collect_secrets(V)
        end
    end, M);
collect_secrets(L) when is_list(L) -> lists:foreach(fun collect_secrets/1, L);
collect_secrets(_) -> ok.

remember(V) when is_binary(V), V =/= <<>> ->
    erlang:put(lyn_profiler_secrets, [V | case erlang:get(lyn_profiler_secrets) of L when is_list(L) -> L; _ -> [] end]);
remember(_) -> ok.

%% Server functions take their arguments by position: matched to the function's parameter names first. A function
%% that isn't known keeps none of its text arguments.
redact_rpc(#{<<"fn">> := Fn} = Payload) ->
    Args = maps:get(<<"args">>, Payload, []),
    Names = case lyn_server_registry:get_fn(Fn) of
        #{params := Ps} when Ps =/= [] -> Ps;
        _ -> undefined
    end,
    Redacted = case Args of
        L when is_list(L) ->
            lists:map(fun({I, V}) ->
                Secret = case Names of
                    undefined -> is_binary(V);
                    _ -> sensitive(snake(lists:nth(min(I, length(Names)), Names)))
                end,
                case Secret of
                    true -> remember(V), ?MASK;
                    false -> sanitize(V, 1)
                end
            end, lists:zip(lists:seq(1, length(L)), L));
        M when is_map(M) -> collect_and_sanitize(M);
        Other -> sanitize(Other, 1)
    end,
    Payload#{<<"args">> => Redacted}.

redact_query(#{<<"bindings">> := Bs} = Q) ->
    Secrets = case erlang:get(lyn_profiler_secrets) of L when is_list(L) -> L; _ -> [] end,
    Q#{<<"bindings">> => [case is_binary(B) andalso (lists:member(B, Secrets) orelse password_hash(B)) of
                               true -> ?MASK;
                               false -> B
                           end || B <- Bs]}.

password_hash(B) ->
    re:run(B, <<"^(pbkdf2_sha256\\$|\\$(2[abxy]|argon2i|argon2id)\\$)">>) =/= nomatch.

redact_headers(H) when is_map(H) ->
    maps:from_list([{key(K), case lists:member(string:lowercase(key(K)), ?REDACT_HEADERS) of
                                 true -> ?MASK;
                                 false -> plain(V)
                             end} || {K, V} <- maps:to_list(H)]);
redact_headers(_) -> #{}.

preview(<<>>, _) -> null;
preview(Body, Type) ->
    Json = binary:match(string:lowercase(key(Type)), <<"json">>) =/= nomatch,
    case Json andalso lyn_json:decode_safe(Body) of
        {ok, V} when is_map(V); is_list(V) -> sanitize(V, 0);
        _ when byte_size(Body) > 512 -> <<(plain(binary:part(Body, 0, 512)))/binary, "…"/utf8>>;
        _ -> plain(Body)
    end.

user_summary() ->
    case safe(fun lyn_auth:user/0, undefined) of
        U when is_map(U) ->
            S = maps:with([<<"id">>, <<"name">>, <<"fullName">>, <<"email">>, <<"role">>, <<"status">>], U),
            case map_size(S) of 0 -> null; _ -> sanitize(S, 1) end;
        _ -> null
    end.

context_values() ->
    case safe(fun lyn_context:all/0, #{}) of
        M when is_map(M) -> sanitize(M, 0);
        _ -> #{}
    end.

sanitize(_, D) when D > 6 -> <<"…"/utf8>>;
sanitize(M, D) when is_map(M) ->
    maps:from_list(lists:sublist([{key(K), case sensitive(key(K)) of
                                              true -> ?MASK;
                                              false -> sanitize(V, D + 1)
                                          end} || {K, V} <- maps:to_list(M)], 100));
sanitize(L, D) when is_list(L) ->
    case L =/= [] andalso io_lib:printable_unicode_list(L) of
        true -> unicode:characters_to_binary(L);
        false -> [sanitize(V, D + 1) || V <- lists:sublist(L, 100)]
    end;
sanitize(V, _) -> plain(V).

%% A value JSON can carry
plain(V) when is_binary(V) ->
    case unicode:characters_to_binary(V) of
        B when is_binary(B) -> B;
        _ -> <<"(", (integer_to_binary(byte_size(V)))/binary, " bytes)">>
    end;
plain(V) when is_number(V); is_boolean(V); V =:= null -> V;
plain(undefined) -> null;
plain(V) when is_atom(V) -> atom_to_binary(V, utf8);
plain(V) when is_map(V); is_list(V) -> sanitize(V, 1);
plain(V) -> iolist_to_binary(io_lib:format("~0tp", [V])).

key(K) when is_binary(K) -> K;
key(K) when is_atom(K) -> atom_to_binary(K, utf8);
key(K) when is_list(K) -> case safe(fun() -> unicode:characters_to_binary(K) end, error) of B when is_binary(B) -> B; _ -> <<"?">> end;
key(K) -> iolist_to_binary(io_lib:format("~0tp", [K])).

sensitive(Key) ->
    Lower = string:lowercase(Key),
    lists:any(fun(P) -> binary:match(Lower, P) =/= nomatch end, ?REDACT_KEYS).

%% `UserId` -> `user_id`
snake(Name) ->
    string:lowercase(re:replace(key(Name), <<"([a-z0-9])([A-Z])">>, <<"\\1_\\2">>, [global, {return, binary}])).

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
