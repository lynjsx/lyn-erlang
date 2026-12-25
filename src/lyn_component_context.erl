-module(lyn_component_context).

%% Per-component render context tracking reactive state, BDD-pruned server reads (H-24),
%% remembered server calls, `live()` channels, and H-27 hardened embedded `<script data-pe-state>`.

-include("lyn.hrl").

-export([
    new/2, new/3,
    get/1,
    cleanup/1,
    mark_interactive/1,
    state/3,
    context/4,
    live/6,
    live_auto/5,
    call_hook/3,
    capture/3,
    send_reads/4,
    holds/3,
    handler/2,
    reactive_text/3,
    reactive_block/3,
    mark/2,
    wrap_output/2,
    encode_safe_json/1
]).

new(Id, ComponentName) ->
    new(Id, ComponentName, #{}).

new(Id, ComponentName, Opts) ->
    Ref = make_ref(),
    Ctx = #{
        id => to_bin(Id),
        component_name => to_bin(ComponentName),
        %% In markup the browser draws again by itself: no marks of an island, only its first state (see wrap_output)
        plain => maps:get(plain, Opts, lyn_state:get_req(in_block, false)),
        interactive => false,
        state => #{},
        captured => #{},
        calls => #{},
        live => #{}
    },
    put({lyn_ctx, Ref}, Ctx),
    Ref.

get(Ref) ->
    erlang:get({lyn_ctx, Ref}).

update(Ref, Fun) ->
    Ctx = erlang:get({lyn_ctx, Ref}),
    Next = Fun(Ctx),
    put({lyn_ctx, Ref}, Next),
    Next.

cleanup(Ref) ->
    erase({lyn_ctx, Ref}),
    ok.

mark_interactive(Ref) ->
    update(Ref, fun(C) -> C#{interactive => true} end),
    ok.

state(Ref, VarName, Initial) ->
    assert_browser_safe(Initial, VarName, 0),
    Key = to_bin(VarName),
    update(Ref, fun(C) ->
        C#{interactive => true, state => maps:put(Key, Initial, maps:get(state, C))}
    end),
    Initial.

context(Ref, VarName, Key, Default) ->
    Ctx = ?MODULE:get(Ref),
    Val = lyn_context:use_context(to_bin(Key), Default, maps:get(component_name, Ctx)),
    assert_browser_safe(Val, VarName, 0),
    VKey = to_bin(VarName),
    update(Ref, fun(C) ->
        C#{interactive => true, state => maps:put(VKey, Val, maps:get(state, C))}
    end),
    Val.

live(Ref, VarName, Channel, Initial, RpcFqn, RpcArgs) ->
    assert_browser_safe(Initial, VarName, 0),
    Cursor = lyn_live:page_cursor(),
    Entry0 = #{<<"channel">> => to_bin(Channel), <<"cursor">> => Cursor, <<"grant">> => lyn_live:sign_grant([Channel])},
    Entry = case RpcFqn =/= undefined andalso lyn_server_registry:is_allowed_rpc(RpcFqn) of
        false -> Entry0;
        true -> Entry0#{<<"rpc">> => to_bin(RpcFqn), <<"args">> => RpcArgs}
    end,
    VKey = to_bin(VarName),
    update(Ref, fun(C) ->
        C#{
            interactive => true,
            state => maps:put(VKey, Initial, maps:get(state, C)),
            live => maps:put(VKey, Entry, maps:get(live, C))
        }
    end),
    Initial.

live_auto(Ref, VarName, LoaderFun, RpcFqn, RpcArgs) when is_function(LoaderFun, 0) ->
    Cursor = lyn_live:page_cursor(),
    {Initial, Channels} = lyn_live:track_reads(LoaderFun),
    assert_browser_safe(Initial, VarName, 0),
    Entry0 = #{<<"channels">> => Channels, <<"cursor">> => Cursor, <<"grant">> => lyn_live:sign_grant(Channels)},
    Entry = case RpcFqn =/= undefined andalso lyn_server_registry:is_allowed_rpc(RpcFqn) of
        false -> Entry0;
        true -> Entry0#{<<"rpc">> => to_bin(RpcFqn), <<"args">> => RpcArgs}
    end,
    VKey = to_bin(VarName),
    update(Ref, fun(C) ->
        C#{
            interactive => true,
            state => maps:put(VKey, Initial, maps:get(state, C)),
            live => maps:put(VKey, Entry, maps:get(live, C))
        }
    end),
    Initial.

call_hook(Ref, Slots, Initial) ->
    assert_browser_safe(Initial, <<"call">>, 0),
    update(Ref, fun(C) ->
        S0 = maps:get(state, C),
        S1 = maybe_put(S0, maps:get(<<"data">>, Slots, undefined), Initial),
        S2 = maybe_put(S1, maps:get(<<"status">>, Slots, undefined), <<"idle">>),
        S3 = maybe_put(S2, maps:get(<<"error">>, Slots, undefined), undefined),
        S4 = maybe_put(S3, maps:get(<<"loading">>, Slots, undefined), false),
        S5 = maybe_put(S4, maps:get(<<"progress">>, Slots, undefined), 0),
        C#{interactive => true, state => S5}
    end),
    #{
        data => Initial,
        loading => false,
        error => undefined,
        run => fun() -> ok end,
        status => <<"idle">>,
        progress => 0
    }.

maybe_put(M, undefined, _) -> M;
maybe_put(M, <<>>, _) -> M;
maybe_put(M, K, V) -> M#{to_bin(K) => V}.

capture(Ref, Key, Val) ->
    update(Ref, fun(C) ->
        C#{captured => maps:put(to_bin(Key), Val, maps:get(captured, C))}
    end),
    ok.

%% BDD-pruned server reads: only serialize fields whose guard evaluates true for this visitor!
send_reads(Ref, Nodes, Decisions, Reads) ->
    {Props, _Answers} = lists:foldl(
        fun(Read, {PAcc, AnsAcc}) ->
            Guard = element(tuple_size(Read), Read),
            {Wanted, Ans1} = holds(Guard, Nodes, Decisions, AnsAcc),
            case Wanted of
                false ->
                    {PAcc, Ans1};
                true ->
                    case Read of
                        {decision, DecId, _} ->
                            {AnsVal, Ans2} = eval_decision(DecId, Decisions, Ans1),
                            K = <<"?:", (integer_to_binary(DecId))/binary>>,
                            {PAcc#{K => {all, is_truthy(AnsVal)}}, Ans2};
                        {local, Key, Path, Val0, _} ->
                            Val = case Val0 of {lyn_lazy, Fun} -> Fun(); _ -> Val0 end,
                            Spec = path_spec(Path),
                            PAcc1 = case maps:find(Key, PAcc) of
                                {ok, {PrevSpec, _}} -> PAcc#{Key => {merge_spec(PrevSpec, Spec), Val}};
                                error -> PAcc#{Key => {Spec, Val}}
                            end,
                            {PAcc1, Ans1}
                    end
            end
        end,
        {#{}, #{}},
        Reads
    ),
    update(Ref, fun(C) ->
        Captured = maps:fold(
            fun(K, {Spec, V}, Acc) ->
                Acc#{to_bin(K) => browser_form(only_fields(V, Spec))}
            end,
            maps:get(captured, C),
            Props
        ),
        C#{captured => Captured}
    end),
    ok.

%% The same for one row of a list (see lyn_flow:leave_rows/4)
holds(Guard, Nodes, Decisions) ->
    element(1, holds(Guard, Nodes, Decisions, #{})).

holds(1, _Nodes, _Decs, Ans) -> {true, Ans};
holds(0, _Nodes, _Decs, Ans) -> {false, Ans};
holds(NodeId, Nodes, Decs, Ans) ->
    {DecId, Hi, Lo} = maps:get(NodeId, Nodes),
    {Val, Ans1} = eval_decision(DecId, Decs, Ans),
    Next = case is_truthy(Val) of true -> Hi; false -> Lo end,
    holds(Next, Nodes, Decs, Ans1).

eval_decision(DecId, Decs, Ans) ->
    case maps:find(DecId, Ans) of
        {ok, V} -> {V, Ans};
        error ->
            Fun = maps:get(DecId, Decs),
            V = try Fun() catch _:_ -> false end,
            {V, Ans#{DecId => V}}
    end.

is_truthy(false) -> false;
is_truthy(undefined) -> false;
is_truthy(nil) -> false;
is_truthy(null) -> false;
is_truthy(_) -> true.

path_spec([]) -> all;
path_spec([K | Rest]) -> #{to_bin(K) => path_spec(Rest)}.

merge_spec(all, _) -> all;
merge_spec(_, all) -> all;
merge_spec(A, B) when is_map(A), is_map(B) ->
    maps:fold(
        fun(K, V, Acc) ->
            case maps:find(K, Acc) of
                {ok, Prev} -> Acc#{K => merge_spec(Prev, V)};
                error -> Acc#{K => V}
            end
        end,
        A,
        B
    ).

only_fields(Val, all) -> Val;
only_fields(Map, Spec) when is_map(Map), is_map(Spec) ->
    maps:fold(
        fun(K, V, Acc) ->
            KB = to_bin(K),
            case maps:find(KB, Spec) of
                {ok, Sub} -> Acc#{KB => only_fields(V, Sub)};
                error -> Acc
            end
        end,
        #{},
        Map
    );
only_fields(Val, _) -> Val.

browser_form(M) when is_map(M) ->
    maps:fold(fun(K, V, Acc) -> Acc#{to_bin(K) => browser_form(V)} end, #{}, M);
browser_form(L) when is_list(L) ->
    [browser_form(E) || E <- L];
browser_form(T) when is_tuple(T) ->
    [browser_form(E) || E <- tuple_to_list(T)];
browser_form(V) -> V.

handler(Ref, HandlerId) ->
    Ctx = ?MODULE:get(Ref),
    lyn_html:new_handler(maps:get(id, Ctx), HandlerId).

reactive_text(Ref, BindingId, Value) ->
    Ctx = ?MODULE:get(Ref),
    Rendered = lyn_html:text(Value),
    case maps:get(plain, Ctx) of
        true ->
            lyn_raw_html:new(Rendered);
        false ->
            B = integer_to_binary(BindingId),
            lyn_raw_html:new(<<"<!--pe:t:", B/binary, "-->", Rendered/binary, "<!--/pe:t:", B/binary, "-->">>)
    end.

%% An attribute that ties an element to its island
mark(Ref, Value) ->
    case maps:get(plain, ?MODULE:get(Ref)) of
        true -> undefined;
        false -> Value
    end.

reactive_block(Ref, BindingId, RenderFun) ->
    Ctx = ?MODULE:get(Ref),
    Outer = lyn_state:get_req(in_block, false),
    lyn_state:put_req(in_block, true),
    Rendered = try lyn_html:render_children(RenderFun()) after lyn_state:put_req(in_block, Outer) end,
    case maps:get(plain, Ctx) of
        true ->
            lyn_raw_html:new(Rendered);
        false ->
            B = integer_to_binary(BindingId),
            lyn_raw_html:new(<<"<!--pe:b:", B/binary, "-->", Rendered/binary, "<!--/pe:b:", B/binary, "-->">>)
    end.

wrap_output(Ref, Rendered) ->
    Ctx = ?MODULE:get(Ref),
    Html = lyn_html:render_children(Rendered),
    case maps:get(interactive, Ctx) of
        false ->
            lyn_raw_html:new(Html);
        true when map_get(plain, Ctx) ->
            State = maps:get(state, Ctx),
            case maps:size(State) of
                0 -> lyn_raw_html:new(Html);
                _ ->
                    Attr = <<" data-pe-s=\"", (lyn_html:escape(lyn_json:encode(State)))/binary, "\"">>,
                    %% A root that is a component's of its own (a child with state) gets a wrapper too
                    case re:run(Html, <<"^\\s*<[A-Za-z][A-Za-z0-9-]*\\b[^>]*\\sdata-pe-s=\"">>) of
                        nomatch -> lyn_raw_html:new(inject_root_attributes(Html, Attr));
                        _ -> lyn_raw_html:new(<<"<div", Attr/binary, " style=\"display:contents\">", Html/binary, "</div>">>)
                    end
            end;
        true ->
            Payload0 = #{
                <<"component">> => maps:get(component_name, Ctx),
                <<"state">> => maps:get(state, Ctx),
                <<"props">> => maps:get(captured, Ctx)
            },
            Calls = maps:get(calls, Ctx),
            Live = maps:get(live, Ctx),
            Payload1 = case maps:size(Calls) > 0 of true -> Payload0#{<<"calls">> => Calls}; false -> Payload0 end,
            Payload2 = case maps:size(Live) > 0 of true -> Payload1#{<<"live">> => Live}; false -> Payload1 end,
            Json = encode_safe_json(Payload2),
            Id = maps:get(id, Ctx),
            CompName = maps:get(component_name, Ctx),
            RootAttrs = <<" data-pe-id=\"", (lyn_html:escape(Id))/binary, "\" data-pe-comp=\"", (lyn_html:escape(CompName))/binary, "\"">>,
            WrappedHtml = inject_root_attributes(Html, RootAttrs),
            Script = <<"<script type=\"application/json\" data-pe-state=\"", (lyn_html:escape(Id))/binary, "\">", Json/binary, "</script>">>,
            lyn_raw_html:new(<<WrappedHtml/binary, Script/binary>>)
    end.

encode_safe_json(Val) ->
    lyn_json:encode_safe_script(Val).

assert_browser_safe(_Val, Label, Depth) when Depth > 64 ->
    error({browser_state_too_deep, Label});
assert_browser_safe(#lyn_raw{}, Label, _) ->
    error({unsafe_browser_state, Label, lyn_raw});
assert_browser_safe({lyn_handler, _, _}, Label, _) ->
    error({unsafe_browser_state, Label, lyn_handler});
assert_browser_safe(F, Label, _) when is_function(F) ->
    error({unsafe_browser_state, Label, closure});
assert_browser_safe(L, Label, D) when is_list(L) ->
    lists:foreach(fun(E) -> assert_browser_safe(E, Label, D + 1) end, L);
assert_browser_safe(M, Label, D) when is_map(M) ->
    maps:foreach(fun(_, V) -> assert_browser_safe(V, Label, D + 1) end, M);
assert_browser_safe(_, _, _) ->
    ok.

inject_root_attributes(Html, Attrs) ->
    Trimmed = string:trim(Html),
    case re:run(Trimmed, <<"^<([A-Za-z][A-Za-z0-9\\-]*)\\b([^>]*)>">>, [{capture, all, index}]) of
        {match, [{0, OpenLen}, {TStart, TLen}, _]} ->
            Tag = binary:part(Trimmed, TStart, TLen),
            OpenTag = binary:part(Trimmed, 0, OpenLen),
            SelfClosing = binary:match(OpenTag, <<"/>">>) =/= nomatch,
            AlreadyMarked = binary:match(OpenTag, <<"data-pe-id=">>) =/= nomatch,
            case (not SelfClosing) andalso (not AlreadyMarked) andalso single_root_element(Trimmed, Tag, OpenLen) of
                true ->
                    InsertPos = OpenLen - 1,
                    Before = binary:part(Trimmed, 0, InsertPos),
                    After = binary:part(Trimmed, InsertPos, byte_size(Trimmed) - InsertPos),
                    <<Before/binary, Attrs/binary, After/binary>>;
                false ->
                    <<"<div", Attrs/binary, " style=\"display:contents\">", Html/binary, "</div>">>
            end;
        nomatch ->
            <<"<div", Attrs/binary, " style=\"display:contents\">", Html/binary, "</div>">>
    end.

single_root_element(Trimmed, Tag, OpenLen) ->
    CloseTag = <<"</", Tag/binary, ">">>,
    LowTrim = string:lowercase(Trimmed),
    LowClose = string:lowercase(CloseTag),
    Sz = byte_size(LowTrim),
    CSz = byte_size(LowClose),
    case Sz >= OpenLen + CSz andalso binary:part(LowTrim, Sz - CSz, CSz) =:= LowClose of
        false ->
            false;
        true ->
            Inner = binary:part(Trimmed, OpenLen, Sz - OpenLen - CSz),
            Pat = <<"<(/?)", Tag/binary, "\\b[^>]*>">>,
            case re:run(Inner, Pat, [global, caseless, {capture, all, binary}]) of
                nomatch ->
                    true;
                {match, Matches} ->
                    {Depth, HitZero} = lists:foldl(
                        fun([Full, <<>>], {D, Z}) ->
                                case binary:match(Full, <<"/>">>) =/= nomatch of
                                    true -> {D, Z};
                                    false -> {D + 1, Z}
                                end;
                           ([_Full, <<"/">>], {D, Z}) ->
                                ND = D - 1,
                                {ND, Z orelse ND =< 0}
                        end,
                        {1, false},
                        Matches
                    ),
                    Depth =:= 1 andalso (not HitZero)
            end
    end.

to_bin(undefined) -> <<>>;
to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(I) when is_integer(I) -> integer_to_binary(I);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
