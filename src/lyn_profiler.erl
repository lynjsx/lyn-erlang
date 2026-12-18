-module(lyn_profiler).

%% Request, SQL, and RPC profiler for Lyn Studio & diagnostics.

-include("lyn.hrl").

-export([
    start_request/1,
    record_sql/3,
    record_rpc/3,
    finish_request/2,
    recent/0,
    clear/0
]).

-define(MAX_RECENT, 50).

start_request(#lyn_req{method = M, path = P}) ->
    lyn_state:put_req(profiler, #{
        method => M,
        path => P,
        start_us => erlang:monotonic_time(microsecond),
        ts => erlang:system_time(second),
        sql => [],
        rpcs => []
    }),
    ok.

record_sql(Sql, Bindings, DurUs) ->
    case lyn_state:get_req(profiler) of
        undefined -> ok;
        #{sql := Sqls} = Prof ->
            Entry = #{
                <<"sql">> => Sql,
                <<"bindings">> => length(Bindings),
                <<"duration_ms">> => round(DurUs / 10) / 100
            },
            lyn_state:put_req(profiler, Prof#{sql => [Entry | Sqls]}),
            ok
    end.

record_rpc(Fqn, DurUs, Status) ->
    case lyn_state:get_req(profiler) of
        undefined -> ok;
        #{rpcs := Rpcs} = Prof ->
            Entry = #{
                <<"fn">> => Fqn,
                <<"status">> => atom_to_binary(Status, utf8),
                <<"duration_ms">> => round(DurUs / 10) / 100
            },
            lyn_state:put_req(profiler, Prof#{rpcs => [Entry | Rpcs]}),
            ok
    end.

finish_request(_Req, #lyn_res{status = Status}) ->
    case lyn_state:get_req(profiler) of
        undefined -> ok;
        #{method := M, path := P, start_us := S, ts := Ts, sql := Sqls, rpcs := Rpcs} ->
            case P of
                <<"/_lyn/studio", _/binary>> -> ok;
                <<"/_lyn/hmr", _/binary>> -> ok;
                _ ->
                    DurUs = erlang:monotonic_time(microsecond) - S,
                    Rec = #{
                        <<"method">> => M,
                        <<"path">> => P,
                        <<"status">> => Status,
                        <<"duration_ms">> => round(DurUs / 10) / 100,
                        <<"sql_count">> => length(Sqls),
                        <<"sql">> => lists:reverse(Sqls),
                        <<"rpcs">> => lists:reverse(Rpcs),
                        <<"ts">> => Ts
                    },
                    Prev = lyn_state:get_global(profiler, recent, []),
                    lyn_state:put_global(profiler, recent, lists:sublist([Rec | Prev], ?MAX_RECENT)),
                    ok
            end
    end.

recent() ->
    lyn_state:get_global(profiler, recent, []).

clear() ->
    lyn_state:put_global(profiler, recent, []),
    ok.
