-module(lyn_hmr).
-behaviour(gen_server).

%% Hot Module Reloading (HMR) watcher & SSE publisher:
%%   - Polls `.lyne` and `public/style.css` mtimes every 500ms in dev mode
%%   - Recompiles modified `.lyne` files and broadcasts state-preserving HMR patches
%%     over `/_lyn/hmr` SSE to connected browser tabs!

-include("lyn.hrl").

-export([
    start_link/0,
    watch_project/1,
    broadcast/1,
    handle_sse/1,
    init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2
]).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

watch_project(Project) ->
    ensure_started(),
    gen_server:cast(?MODULE, {watch, Project}).

broadcast(Event) ->
    ensure_started(),
    gen_server:cast(?MODULE, {broadcast, Event}).

handle_sse(_Req) ->
    ensure_started(),
    lyn_response:sse(fun(Sock) ->
        gen_server:call(?MODULE, {subscribe, self()}),
        try
            _ = lyn_http_server:sse_send(Sock, <<"connected">>, <<"{\"ok\":true}">>),
            sse_loop(Sock)
        after
            gen_server:cast(?MODULE, {unsubscribe, self()})
        end
    end).

sse_loop(Sock) ->
    receive
        {lyn_hmr_event, Event} ->
            case lyn_http_server:sse_send(Sock, <<"hmr">>, lyn_json:encode(Event)) of
                ok -> sse_loop(Sock);
                {error, _} -> ok
            end
    after 15000 ->
        case gen_tcp:send(Sock, <<": ping\n\n">>) of
            ok -> sse_loop(Sock);
            {error, _} -> ok
        end
    end.

init([]) ->
    erlang:send_after(600, self(), tick),
    {ok, #{project => undefined, mtimes => #{}, subs => #{}}}.

handle_call({subscribe, Pid}, _From, #{subs := Subs} = State) ->
    _ = monitor(process, Pid),
    {reply, ok, State#{subs => Subs#{Pid => true}}}.

handle_cast({watch, #{mtimes := Mtimes} = Project}, State) ->
    {noreply, State#{project => Project, mtimes => Mtimes}};
handle_cast({unsubscribe, Pid}, #{subs := Subs} = State) ->
    {noreply, State#{subs => maps:remove(Pid, Subs)}};
handle_cast({broadcast, Event}, #{subs := Subs} = State) ->
    notify_subs(Subs, Event),
    {noreply, State}.

handle_info({'DOWN', _Ref, process, Pid, _Reason}, #{subs := Subs} = State) ->
    {noreply, State#{subs => maps:remove(Pid, Subs)}};
handle_info(tick, #{project := undefined} = State) ->
    erlang:send_after(600, self(), tick),
    {noreply, State};
handle_info(tick, #{project := #{config := Cfg}, mtimes := OldMtimes, subs := Subs} = State) ->
    State1 = case maps:size(Subs) > 0 of
        false ->
            State;
        true ->
            Files = lyn_project:find_lyne_files(Cfg),
            Changed = [F || F <- Files, maps:get(F, OldMtimes, 0) =/= file_mtime(F)],
            case Changed of
                [] -> State;
                _ ->
                    NewMtimes = maps:from_list([{F, file_mtime(F)} || F <- Files]),
                    try
                        NewProj = lyn_project:load(Cfg),
                        notify_subs(Subs, #{
                            <<"type">> => <<"update">>,
                            <<"files">> => Changed,
                            <<"ts">> => erlang:system_time(millisecond)
                        }),
                        State#{project => NewProj, mtimes => NewMtimes}
                    catch
                        throw:{lyn_compile_error, Err} ->
                            notify_subs(Subs, #{<<"type">> => <<"error">>, <<"error">> => maps:map(fun(message, M) -> lyn_mask:message(M); (_, V) -> V end, maps:remove(others, Err))}),
                            State#{mtimes => NewMtimes};
                        _:_ ->
                            State#{mtimes => NewMtimes}
                    end
            end
    end,
    erlang:send_after(600, self(), tick),
    {noreply, State1};
handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_, _) -> ok.

notify_subs(Subs, Event) ->
    maps:foreach(fun(Pid, _) -> Pid ! {lyn_hmr_event, Event} end, Subs).

file_mtime(FileBin) ->
    case file:read_file_info(unicode:characters_to_list(FileBin), [{time, posix}]) of
        {ok, Info} -> element(6, Info);
        _ -> 0
    end.

ensure_started() ->
    case whereis(?MODULE) of
        undefined -> _ = start_link(), ok;
        _ -> ok
    end.
