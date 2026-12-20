-module(lyn_component_registry).

%% Registers compiled `.lyne` components, tracks which interactive components
%% rendered during the current HTTP request, and generates the minimal JS bundle
%% (0 bytes for pages with no interactive components!).

-export([
    register_module/1,
    get/1,
    all/0,
    clear/0,
    reset_page_usage/0,
    next_id/0,
    mark_used/1,
    used_components/0,
    render/2,
    page_js/1,
    page_scripts/1,
    to_pascal/1
]).

-define(NS, components).

register_module(Mod) when is_atom(Mod) ->
    case erlang:function_exported(Mod, '__lyn_meta__', 0) of
        false -> ok;
        true ->
            Meta = Mod:'__lyn_meta__'(),
            Js = maps:get(js_code, Meta, <<>>),
            DebugJs = maps:get(debug_js, Meta, []),
            Uses = maps:get(uses, Meta, []),
            lists:foreach(
                fun(#{fqn := Fqn, name := Name, fun_atom := FnAtom} = CompMeta) ->
                    Entry = CompMeta#{
                        module => Mod,
                        render_fun => binary_to_atom(<<"__lyn_render_", Name/binary>>, utf8),
                        js => Js,
                        debug_js => DebugJs,
                        uses => Uses
                    },
                    lyn_state:put_global(?NS, Fqn, Entry),
                    lyn_state:put_global(?NS, {short, Name}, Entry),
                    lyn_state:put_global(?NS, {short, to_pascal(Name)}, Entry),
                    _ = FnAtom,
                    ok
                end,
                maps:get(components, Meta, [])
            )
    end.

get(NameOrFqn) ->
    Key = to_bin(NameOrFqn),
    case lyn_state:get_global(?NS, Key) of
        undefined -> lyn_state:get_global(?NS, {short, Key});
        Entry -> Entry
    end.

all() ->
    [V || {K, V} <- lyn_state:list_global(?NS), is_binary(K)].

clear() ->
    lyn_state:clear_global(?NS).

reset_page_usage() ->
    lyn_state:put_req(comp_id_seq, 0),
    lyn_state:put_req(used_comps, []),
    ok.

next_id() ->
    N = lyn_state:get_req(comp_id_seq, 0),
    lyn_state:put_req(comp_id_seq, N + 1),
    <<"c", (integer_to_binary(N))/binary>>.

mark_used(Fqn) ->
    Key = to_bin(Fqn),
    Cur = lyn_state:get_req(used_comps, []),
    case lists:member(Key, Cur) of
        true -> ok;
        false -> lyn_state:put_req(used_comps, [Key | Cur])
    end.

used_components() ->
    lists:reverse(lyn_state:get_req(used_comps, [])).

render(NameOrFqn, Props) when is_map(Props) ->
    case ?MODULE:get(NameOrFqn) of
        undefined ->
            lyn_raw_html:new(<<"<!-- unknown component: ", (lyn_html:escape(to_bin(NameOrFqn)))/binary, " -->">>);
        #{module := Mod, render_fun := RFun} ->
            Mod:RFun(Props)
    end.

%% Assemble JS for all interactive components rendered on the current page.
%% Returns `<<>>` when no interactive component rendered (0 bytes JS guarantee!).
page_js(Opts) ->
    Used = on_this_page(),
    case lists:usort([Js || #{js := Js} <- Used, Js =/= <<>>]) of
        [] -> <<>>;
        Chunks ->
            RawJs = iolist_to_binary(lists:join(<<"\n">>, drawn_by_browser(used_by(Used)) ++ Chunks)),
            lyn_browser_runtime:with_components(RawJs, Opts)
    end.

%% The same for the development server, which hot reloading and debuggers use: a script for the runtime's parts, then
%% one for each component, with its source map.
page_scripts(Opts) ->
    Used = on_this_page(),
    case lists:usort(lists:append([Js || #{debug_js := Js} <- Used])) of
        [] -> [];
        Chunks ->
            Drawn = drawn(lists:usort(used_by(Used)), []),
            %% Markup names a component as its tag does, and its script is there once, under its full name
            Names = iolist_to_binary([[<<"window.__lynC[">>, lyn_json:encode(N), <<"] = window.__lynC[">>, lyn_json:encode(Fqn), <<"]; ">>]
                || {N, #{fqn := Fqn}} <- Drawn, N =/= Fqn]),
            Scripts = lists:usort([maps:get(debug_js, C) || {_, C} <- Drawn]) ++ [Names || Names =/= <<>>] ++ Chunks,
            [Js || Js <- [lyn_browser_runtime:before_components(iolist_to_binary(Scripts), Opts) | Scripts], Js =/= <<>>]
    end.

on_this_page() ->
    [E || Fqn <- used_components(), #{interactive := true} = E <- [?MODULE:get(Fqn)]].

used_by(Components) ->
    lists:append([maps:get(uses, E, []) || E <- Components]).

%% The components that browser code draws, and those in their markup, also when the server didn't render them here
drawn_by_browser([]) -> [];
drawn_by_browser(Names) ->
    Js = [[<<"window.__lynC[">>, lyn_json:encode(N), <<"] = ">>, maps:get(js, C), <<";">>] || {N, C} <- drawn(lists:usort(Names), [])],
    [iolist_to_binary([<<"window.__lynC = window.__lynC || {}; ">>, Js])].

drawn([], Seen) -> lists:sort(Seen);
drawn([Name | Rest], Seen) ->
    case lists:keymember(Name, 1, Seen) of
        true -> drawn(Rest, Seen);
        false ->
            case ?MODULE:get(Name) of
                #{browser := {ok, #{uses := Uses} = C}} -> drawn(Uses ++ Rest, [{Name, C} | Seen]);
                %% (the check of the project reports these before a page is served)
                _ -> error({not_drawn_by_browsers, Name})
            end
    end.

to_pascal(Bin) ->
    Parts = binary:split(Bin, <<"_">>, [global, trim_all]),
    iolist_to_binary([cap(P) || P <- Parts]).

cap(<<C, Rest/binary>>) when C >= $a, C =< $z -> <<(C - 32), Rest/binary>>;
cap(B) -> B.

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
