-module(lyn_live).
-behaviour(gen_server).

%% Real-time reactivity hub:
%%   - True Server-Sent Events (SSE) push streaming on `/_lyn/live`
%%   - JSON polling (`GET /_lyn/live?channels=a,b&grants=...&since=N`)
%%   - A channel is closed unless the visitor holds a grant for it: the server signs one when it renders `live(...)`,
%%     for those channels, that user and 12 hours. `allow_channel/2` opens channels for clients of your own.
%%   - Automatic SQLite read tracking (`track_reads/1`, `record_read/1`)
%%   - Optional cross-process Mercure & Redis PubSub broadcast

-include("lyn.hrl").

-export([
    start_link/0,
    publish/2,
    latest_cursor/0, page_starts/0, page_cursor/0,
    events_since/2,
    subscribe/2,
    unsubscribe/1,
    track_reads/1,
    record_read/1,
    handle_http/2,
    sign_grant/1,
    allow_channel/2,
    may_listen/4,
    overview/1, registered/1, pattern/1,
    init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2
]).

-define(MAX_EVENTS, 1000).
-define(MAX_CHANNELS, 64).
-define(GRANT_TTL, 12 * 3600).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

publish(Channel0, Payload) ->
    Channel = to_bin(Channel0),
    ensure_started(),
    Cursor = gen_server:call(?MODULE, {publish, Channel, Payload}),
    maybe_publish_mercure(Channel, Payload),
    Cursor.

latest_cursor() ->
    ensure_started(),
    gen_server:call(?MODULE, latest_cursor).

%% The number that all live values of a page start from is taken before any of its code runs. Taken after a value was read,
%% it would leave out a change in between, and nothing would ever tell the page of it.
page_starts() -> lyn_state:put_req(live_from, latest_cursor()), ok.

page_cursor() ->
    case lyn_state:get_req(live_from) of undefined -> latest_cursor(); Cursor -> Cursor end.

events_since(Channels, Since) ->
    ensure_started(),
    gen_server:call(?MODULE, {events_since, [to_bin(C) || C <- Channels], Since}).

subscribe(Pid, Channels) ->
    ensure_started(),
    gen_server:call(?MODULE, {subscribe, Pid, [to_bin(C) || C <- Channels]}).

unsubscribe(Pid) ->
    case whereis(?MODULE) of
        undefined -> ok;
        _ -> gen_server:cast(?MODULE, {unsubscribe, Pid})
    end.

track_reads(Fun) when is_function(Fun, 0) ->
    Prev = lyn_state:get_req(live_read_track, undefined),
    lyn_state:put_req(live_read_track, []),
    try
        Result = Fun(),
        Channels = lists:usort(lyn_state:get_req(live_read_track, [])),
        {Result, Channels}
    after
        case Prev of
            undefined -> lyn_state:delete_req(live_read_track);
            _ -> lyn_state:put_req(live_read_track, Prev)
        end
    end.

record_read(Channel0) ->
    case lyn_state:get_req(live_read_track, undefined) of
        undefined -> ok;
        List -> lyn_state:put_req(live_read_track, [to_bin(Channel0) | List])
    end.

%% The token that lets the visitor of this render listen to these channels
sign_grant(Channels) ->
    lyn_auth:sign_token(#{<<"ch">> => [to_bin(C) || C <- Channels], <<"u">> => user_key(lyn_auth:user())},
        lyn_config:key_for(lyn_auth:current_config(), <<"live">>), #{typ => <<"live">>, ttl => ?GRANT_TTL}).

%% For Lyn Studio: the channels there are and the newest events, at most `Limit` of them. Reading changes nothing.
%% #{transport, channels := [{Name, Pattern, Streams}], events := [Event]}: the app's own channels first, by name, then
%% those of the newest events and those that somebody listens to.
-spec overview(#{events := pos_integer(), channels := pos_integer()}) -> map().
overview(#{events := MaxEvents, channels := MaxChannels}) ->
    ensure_started(),
    {Events, Seen, Subs} = gen_server:call(?MODULE, {overview, MaxEvents}),
    Own = lists:sort([C || {C, _} <- lyn_state:list_global(live_channels)]),
    Listened = lists:usort(lists:append(Subs)),
    Others = uniq(Seen ++ Listened, maps:from_keys(Own, true)),
    #{
        transport => case mercure() of undefined -> <<"memory">>; _ -> <<"mercure">> end,
        channels => [{C, pattern(C), length([S || S <- Subs, lists:any(fun(L) -> matches(C, L) end, S)])}
                     || C <- lists:sublist(Own ++ Others, MaxChannels)],
        events => Events
    }.

%% Each once, in the order they come
uniq([], _) -> [];
uniq([C | Rest], Seen) when is_map_key(C, Seen) -> uniq(Rest, Seen);
uniq([C | Rest], Seen) -> [C | uniq(Rest, Seen#{C => true})].

%% Does the name stand for many channels (`orders:*`)?
-spec pattern(binary()) -> boolean().
pattern(Channel) -> Channel =/= <<>> andalso binary:last(Channel) =:= $*.

%% Did the app open this channel with allow_channel/2?
-spec registered(binary()) -> boolean().
registered(Channel) -> lists:any(fun({Pattern, _}) -> matches(Pattern, Channel) end, lyn_state:list_global(live_channels)).

%% `Fun(User, Channel)` must answer `true` for who may listen; `Channel` may end in `*` (`orders:*`)
allow_channel(Channel, Fun) when is_function(Fun, 2) ->
    lyn_state:put_global(live_channels, to_bin(Channel), Fun),
    ok.

user_key(U) when is_map(U) -> lyn:to_bin(maps:get(<<"id">>, U, maps:get(id, U, undefined)));
user_key(_) -> <<>>.

may_listen(Channel, Grants, User, Cfg) ->
    lists:member(Channel, granted(Grants, User, Cfg)) orelse allowed_by_app(Channel, User).

granted(Grants, User, Cfg) ->
    Key = lyn_config:key_for(Cfg, <<"live">>),
    Me = user_key(User),
    lists:flatmap(
        fun(G) ->
            case lyn_auth:verify_token(G, Key, #{typ => <<"live">>, leeway => 0}) of
                {ok, #{<<"ch">> := Chs, <<"u">> := Me}} -> Chs;
                _ -> []
            end
        end, Grants).

allowed_by_app(Channel, User) ->
    lists:any(
        fun({Pattern, Fun}) -> matches(Pattern, Channel) andalso (try Fun(User, Channel) catch _:_ -> false end) =:= true end,
        lyn_state:list_global(live_channels)).

matches(Same, Same) -> true;
matches(Pattern, Channel) ->
    Len = byte_size(Pattern) - 1,
    case Pattern of
        <<Prefix:Len/binary, "*">> when byte_size(Channel) >= Len -> binary:part(Channel, 0, Len) =:= Prefix;
        _ -> false
    end.

list_param(Key, Q) ->
    [C || C0 <- binary:split(maps:get(Key, Q, <<>>), <<",">>, [global, trim_all]), C <- [lyn_bytes:trim(C0)], C =/= <<>>].

handle_http(#lyn_req{query = Q, user = User} = Req, Cfg) ->
    Asked = lists:usort(list_param(<<"channels">>, Q)),
    Grants = list_param(<<"grants">>, Q),
    TooMany = length(Asked) > ?MAX_CHANNELS orelse length(Grants) > ?MAX_CHANNELS,
    %% Channels whose grant has run out, or was another user's, fall away; the others go on
    Channels = case TooMany of true -> []; false -> [C || C <- Asked, may_listen(C, Grants, User, Cfg)] end,
    Since = try binary_to_integer(maps:get(<<"since">>, Q, <<"0">>)) catch _:_ -> 0 end,
    Accept = lyn_bytes:lowercase(to_bin(lyn_request:header(Req, <<"accept">>, <<>>))),
    WantsSse = binary:match(Accept, <<"text/event-stream">>) =/= nomatch orelse maps:get(<<"stream">>, Q, <<>>) =:= <<"1">>,
    case lyn_origin:cross_site(Req) of
        true -> lyn_origin:refuse();
        false when Asked =:= []; TooMany ->
            lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Name 1 to 64 channels">>}, 400);
        false when Channels =:= [] ->
            lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Not allowed to listen here">>}, 403);
        false when WantsSse ->
            lyn_response:sse(fun(Sock) -> sse_loop(Sock, Channels, Since) end);
        false ->
            Cursor = latest_cursor(),
            lyn_response:json(#{
                <<"ok">> => true,
                <<"cursor">> => Cursor,
                <<"events">> => events_since(Channels, Since)
            })
    end.

sse_loop(Sock, Channels, Since) ->
    subscribe(self(), Channels),
    try
        %% Flush missed events since cursor immediately. (The number before them: what comes while they are read is sent
        %% after it, and a browser that has lost the connection by then asks for it again.)
        Latest = latest_cursor(),
        Missed = events_since(Channels, Since),
        lists:foreach(
            fun(Ev) ->
                _ = lyn_http_server:sse_send(Sock, <<"update">>, lyn_json:encode(Ev))
            end,
            Missed
        ),
        _ = lyn_http_server:sse_send(Sock, <<"connected">>, lyn_json:encode(#{<<"cursor">> => Latest})),
        sse_wait(Sock)
    after
        unsubscribe(self())
    end.

sse_wait(Sock) ->
    receive
        {lyn_live_event, Ev} ->
            case lyn_http_server:sse_send(Sock, <<"update">>, lyn_json:encode(Ev)) of
                ok -> sse_wait(Sock);
                {error, _} -> ok
            end
    after 15000 ->
        case gen_tcp:send(Sock, <<": keepalive\n\n">>) of
            ok -> sse_wait(Sock);
            {error, _} -> ok
        end
    end.

init([]) ->
    %% Numbers go on from the clock, so that after a restart they are still higher than what browsers have seen
    Start = erlang:system_time(millisecond),
    {ok, #{cursor => Start, dropped => Start, events => [], subs => #{}}}.

handle_call({publish, Channel, Payload}, _From, #{cursor := C0, events := Evs, subs := Subs} = State) ->
    C = C0 + 1,
    Ev = #{
        <<"id">> => C,
        <<"channel">> => Channel,
        <<"payload">> => Payload,
        <<"ts">> => erlang:system_time(millisecond)
    },
    {Evs1, Old} = lists:split(min(?MAX_EVENTS, length(Evs) + 1), [Ev | Evs]),
    maps:foreach(
        fun(Pid, Chans) ->
            case lists:member(Channel, Chans) of
                true -> Pid ! {lyn_live_event, Ev};
                false -> ok
            end
        end,
        Subs
    ),
    Dropped = case Old of [#{<<"id">> := Last} | _] -> Last; [] -> maps:get(dropped, State) end,
    {reply, C, State#{cursor => C, events => Evs1, dropped => Dropped}};
handle_call({overview, Max}, _From, #{events := Evs, subs := Subs} = State) ->
    {reply, {lists:sublist(Evs, Max), uniq([C || #{<<"channel">> := C} <- Evs], #{}), maps:values(Subs)}, State};
handle_call(latest_cursor, _From, #{cursor := C} = State) ->
    {reply, C, State};
handle_call({events_since, Channels, Since}, _From, #{events := Evs, dropped := Dropped} = State) ->
    %% A page that has seen less than what is kept here (it slept, or the server was started again) can't be told what it
    %% missed, only that there may be something: each of its channels changed, without a value.
    Unknown = [#{<<"id">> => Dropped, <<"channel">> => Ch, <<"payload">> => null, <<"ts">> => Dropped}
               || Since > 0, Since < Dropped, Ch <- Channels],
    Matched = Unknown ++ lists:reverse([
        E || #{<<"id">> := Cur, <<"channel">> := Ch} = E <- Evs,
             Cur > Since,
             lists:member(Ch, Channels)
    ]),
    {reply, Matched, State};
handle_call({subscribe, Pid, Channels}, _From, #{subs := Subs} = State) ->
    _ = monitor(process, Pid),
    {reply, ok, State#{subs => Subs#{Pid => Channels}}}.

handle_cast({unsubscribe, Pid}, #{subs := Subs} = State) ->
    {noreply, State#{subs => maps:remove(Pid, Subs)}}.

handle_info({'DOWN', _Ref, process, Pid, _Reason}, #{subs := Subs} = State) ->
    {noreply, State#{subs => maps:remove(Pid, Subs)}};
handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, _State) -> ok.

ensure_started() ->
    case whereis(?MODULE) of
        undefined -> _ = start_link(), ok;
        _ -> ok
    end.

mercure() ->
    case lyn_project:current() of
        #{config := #lyn_config{mercure_url = Url, mercure_jwt = Jwt}} when Url =/= undefined -> {Url, Jwt};
        _ -> undefined
    end.

maybe_publish_mercure(Channel, Payload) ->
    case mercure() of
        {Url, Jwt} ->
            spawn(fun() ->
                Body = uri_string:compose_query([{<<"topic">>, Channel}, {<<"data">>, lyn_json:encode(Payload)}]),
                Hdrs0 = #{<<"content-type">> => <<"application/x-www-form-urlencoded">>},
                Hdrs = case Jwt of
                    undefined -> Hdrs0;
                    T -> Hdrs0#{<<"authorization">> => <<"Bearer ", T/binary>>}
                end,
                _ = lyn_outbound:request(post, Url, Hdrs, Body, #{allow_private => true})
            end),
            ok;
        undefined ->
            ok
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
