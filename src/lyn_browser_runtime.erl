-module(lyn_browser_runtime).

%% Loads prebuilt minified browser runtime files (`runtime/dist/*.js`) and tree-shakes
%% `runtime/dist/erlang.json` per page so pages ship ONLY the optional modules and
%% Erlang builtin helpers they actually call. Apps using Lyn Erlang need zero Node.js!

-export([
    is_part/1,
    script/1,
    version/0,
    needed_modules/1,
    functions_for_js/1,
    with_components/2,
    before_components/2,
    find_dist_file/1
]).

-define(NS, browser_runtime).
-define(SERVED_PARTS, #{<<"lyn">> => true, <<"nav">> => true, <<"hmr">> => true}).

-define(OPTIONAL_MODULES, [
    {<<"blocks">>, <<"__pe\\.(?:h|frag|l|t|c)\\(|\\bblocks:\\s*\\{">>},
    {<<"components">>, <<"__pe\\.c\\(">>},
    {<<"context">>, <<"\\bcontext:\\s*\\{">>},
    {<<"live">>, <<"\\blive:\\s*true\\b">>},
    {<<"call">>, <<"\\bcalls:\\s*\\[">>},
    {<<"server">>, <<"__lyn\\.(?:callServer|serverValue)\\(|\\blive:\\s*true\\b">>}
]).

is_part(Name) ->
    maps:is_key(to_bin(Name), ?SERVED_PARTS).

script(Part0) ->
    Name = case to_bin(Part0) of <<>> -> <<"lyn">>; N -> N end,
    case lyn_state:get_global(?NS, {script, Name}) of
        undefined ->
            Path = find_dist_file(<<Name/binary, ".js">>),
            {ok, Code} = file:read_file(Path),
            lyn_state:put_global(?NS, {script, Name}, Code),
            Code;
        Code ->
            Code
    end.

version() ->
    case lyn_state:get_global(?NS, version) of
        undefined ->
            Names = [<<"lyn.js">>, <<"nav.js">>, <<"hmr.js">>, <<"erlang.json">>] ++
                    [<<N/binary, ".js">> || {N, _} <- ?OPTIONAL_MODULES],
            Data = lists:map(
                fun(F) ->
                    {ok, Bin} = file:read_file(find_dist_file(F)),
                    [F, 0, Bin, 0]
                end,
                Names
            ),
            Hash = crypto:hash(sha256, Data),
            Hex = binary:part(hex(Hash), 0, 12),
            lyn_state:put_global(?NS, version, Hex),
            Hex;
        V ->
            V
    end.

needed_modules(ComponentJs) when is_binary(ComponentJs) ->
    [
        Name || {Name, Pattern} <- ?OPTIONAL_MODULES,
                re:run(ComponentJs, Pattern) =/= nomatch
    ].

manifest() ->
    case lyn_state:get_global(?NS, erlang_json) of
        undefined ->
            {ok, Bin} = file:read_file(find_dist_file(<<"erlang.json">>)),
            Data = lyn_json:decode(Bin),
            lyn_state:put_global(?NS, erlang_json, Data),
            Data;
        Data ->
            Data
    end.

functions_for_js(ComponentJs) when is_binary(ComponentJs) ->
    M = manifest(),
    FnsMap = maps:get(<<"functions">>, M, #{}),
    HelpersMap = maps:get(<<"helpers">>, M, #{}),
    NeedsMap = maps:get(<<"needs">>, M, #{}),
    Roots = case re:run(ComponentJs, <<"__pe\\.php\\.([A-Za-z_]\\w*)">>, [global, {capture, [1], binary}]) of
        {match, Matches} ->
            lists:usort([N || [N] <- Matches, maps:is_key(N, FnsMap)]);
        nomatch ->
            []
    end,
    case Roots of
        [] ->
            <<>>;
        _ ->
            AllNeeded = collect_closure(Roots, NeedsMap, #{}),
            UsedHelpers = iolist_to_binary([
                maps:get(K, HelpersMap)
                || K <- lists:sort(maps:keys(HelpersMap)), maps:is_key(K, AllNeeded)
            ]),
            UsedFns = iolist_to_binary(lists:join(<<",">>, [
                maps:get(K, FnsMap)
                || K <- lists:sort(maps:keys(FnsMap)), maps:is_key(K, AllNeeded)
            ])),
            Params = maps:get(<<"params">>, M, <<"{}">>),
            <<"__pe.php.extend((", Params/binary, ")=>{", UsedHelpers/binary, "return{", UsedFns/binary, "}});">>
    end.

collect_closure([], _Needs, Seen) ->
    Seen;
collect_closure([Name | Rest], Needs, Seen) ->
    case maps:is_key(Name, Seen) of
        true ->
            collect_closure(Rest, Needs, Seen);
        false ->
            Deps = maps:get(Name, Needs, []),
            collect_closure(Deps ++ Rest, Needs, Seen#{Name => true})
    end.

with_components(ComponentJs, Opts) when is_binary(ComponentJs) ->
    iolist_to_binary(lists:join(<<"\n">>, [P || P <- [before_components(ComponentJs, Opts), ComponentJs], P =/= <<>>])).

%% What the code of components needs before it: addresses, parts of the runtime, functions of Erlang
before_components(ComponentJs, Opts) ->
    RpcUrl = maps:get(rpc_url, Opts, undefined),
    HmrUrl = maps:get(hmr_url, Opts, undefined),
    Prelude = lists:filter(
        fun(B) -> B =/= <<>> end,
        [
            case RpcUrl of
                undefined -> <<>>;
                U -> <<"window.__lyn&&(window.__lyn.rpcUrl=", (lyn_json:encode(U))/binary, ");">>
            end,
            case HmrUrl of
                undefined -> <<>>;
                H -> <<"window.__lyn&&window.__lyn.hot&&window.__lyn.hot(", (lyn_json:encode(H))/binary, ");">>
            end
        ]
    ),
    ModulesJs = [script(M) || M <- needed_modules(ComponentJs)],
    BuiltinsJs = case functions_for_js(ComponentJs) of
        <<>> -> [];
        B -> [B]
    end,
    Parts = Prelude ++ ModulesJs ++ BuiltinsJs,
    iolist_to_binary(lists:join(<<"\n">>, [P || P <- Parts, P =/= <<>>])).

find_dist_file(Filename) ->
    case lyn_package:file(["runtime", "dist", binary_to_list(to_bin(Filename))]) of
        {ok, Path} -> Path;
        error -> error({missing_runtime_dist, Filename})
    end.

hex(Bin) ->
    <<<<(hc(X bsr 4)), (hc(X band 15))>> || <<X>> <= Bin>>.
hc(N) when N < 10 -> $0 + N;
hc(N) -> $a + (N - 10).

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> list_to_binary(L).
