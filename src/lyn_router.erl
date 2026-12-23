-module(lyn_router).

%% File-based and explicit annotation routing for `.lyne` pages, layouts, 404s,
%% and custom JSON/multipart endpoints. Supports typed params (`:id::int`, `[id].lyne`, `[...slug].lyne`).

-export([
    build/2, twice/2,
    match_page/2,
    match_endpoint/3,
    layouts_for/2,
    not_found/1,
    all_pages/1,
    all_endpoints/1,
    file_to_route_pattern/2,
    coerce_param/2
]).

build(CompiledFiles, PagesDir) ->
    PagesDirBin = normalize_dir(PagesDir),
    {Pages0, Layouts0, NotFounds0, Endpoints0} = lists:foldl(
        fun(#{file := File, module := Mod, meta := Meta}, {PAcc, LAcc, NFAcc, EAcc}) ->
            FileBin = to_bin(File),
            IsInPages = is_under(FileBin, PagesDirBin),
            FilePattern = case IsInPages of
                true -> file_to_route_pattern(FileBin, PagesDirBin);
                false -> undefined
            end,
            BaseName = lyn_source_file:name(FileBin),
            DirKey = filename:dirname(FileBin),

            %% Pages
            CompList = maps:get(components, Meta, []),
            ExplicitPages = [C || #{page := P} = C <- CompList, P =/= undefined],
            ExplicitLayouts = [C || #{layout := true} = C <- CompList],
            Explicit404 = [C || #{not_found := true} = C <- CompList],

            NewLayouts = case ExplicitLayouts of
                [LC | _] -> [{DirKey, LC#{module => Mod, file => FileBin}} | LAcc];
                [] when IsInPages andalso BaseName =:= <<"layout">> andalso CompList =/= [] ->
                    [{DirKey, (hd(CompList))#{module => Mod, file => FileBin, layout => true}} | LAcc];
                _ -> LAcc
            end,
            New404 = case Explicit404 of
                [NF | _] -> [NF#{module => Mod, file => FileBin} | NFAcc];
                [] when IsInPages andalso BaseName =:= <<"not_found">> andalso CompList =/= [] ->
                    [(hd(CompList))#{module => Mod, file => FileBin, not_found => true} | NFAcc];
                _ -> NFAcc
            end,
            NewPages = case ExplicitPages of
                [_ | _] ->
                    [
                        begin
                            PPath = maps:get(path, PSpec),
                            compile_route(PPath, C#{module => Mod, file => FileBin, dir => DirKey, page_opts => PSpec})
                        end
                        || #{page := PSpec} = C <- ExplicitPages
                    ] ++ PAcc;
                [] when IsInPages andalso BaseName =/= <<"layout">> andalso BaseName =/= <<"not_found">> andalso CompList =/= [] ->
                    %% Use the last (or main/page) component in a file-based page file
                    MainComp = pick_page_component(CompList),
                    [compile_route(FilePattern, MainComp#{module => Mod, file => FileBin, dir => DirKey, page_opts => #{}}) | PAcc];
                _ ->
                    PAcc
            end,
            NewEndpoints = [
                begin
                    #{method := Method, path := EPath} = RSpec,
                    R = compile_route(EPath, E#{module => Mod, file => FileBin, method => Method}),
                    R#{method => Method}
                end
                || #{route := RSpec} = E <- maps:get(endpoints, Meta, []), RSpec =/= undefined
            ] ++ EAcc,
            {NewPages, NewLayouts, New404, NewEndpoints}
        end,
        {[], [], [], []},
        CompiledFiles
    ),
    SortedPages = sort_routes(Pages0),
    SortedEndpoints = sort_routes(Endpoints0),
    LayoutMap = maps:from_list(Layouts0),
    NotFound = case NotFounds0 of [H | _] -> H; [] -> undefined end,
    #{
        pages => SortedPages,
        layouts => LayoutMap,
        not_found => NotFound,
        endpoints => SortedEndpoints,
        pages_dir => PagesDirBin
    }.

%% Two layouts or two 404 pages in one folder (layout.lyne and layout.lerl): only one of them would be used
-spec twice([map()], file:filename_all()) -> [map()].
twice(Compiled, PagesDir) ->
    Pages = normalize_dir(PagesDir),
    Found = lists:sort([{Kind, filename:dirname(File), File, L} || #{file := F, meta := #{components := [First | _] = Components}} <- Compiled, File <- [to_bin(F)],
                                                                   {Kind, Name} <- [{layout, <<"layout">>}, {not_found, <<"not_found">>}],
                                                                   #{line := L} <- lists:sublist([C || #{Kind := true} = C <- Components]
                                                                                                 ++ [First || is_under(File, Pages), lyn_source_file:name(File) =:= Name], 1)]),
    [lyn_compile_error:new(<<"This folder has a second ", (case Kind of layout -> <<"layout">>; not_found -> <<"404 page">> end)/binary, ", in ", One/binary, ": keep one of them">>, Two, L, 1)
     || {{Kind, Dir, One, _}, {Kind, Dir, Two, L}} <- pairs(Found)].

pairs([A, B | Rest]) -> [{A, B} | pairs([B | Rest])];
pairs(_) -> [].

pick_page_component(CompList) ->
    case [C || #{name := N} = C <- CompList, N =:= <<"page">> orelse N =:= <<"index">> orelse N =:= <<"render">>] of
        [H | _] -> H;
        [] -> lists:last(CompList)
    end.

match_page(Path0, #{pages := Pages}) ->
    Path = normalize_req_path(Path0),
    match_route_list(Path, Pages).

match_endpoint(Method0, Path0, #{endpoints := Endpoints}) ->
    Method = string:uppercase(to_bin(Method0)),
    Path = normalize_req_path(Path0),
    Candidates = [E || #{method := M} = E <- Endpoints, M =:= Method orelse M =:= <<"ANY">>],
    match_route_list(Path, Candidates).

layouts_for(#{dir := Dir, page_opts := Opts}, #{layouts := LayoutMap, pages_dir := PagesDir}) ->
    case maps:get(layout, Opts, true) of
        false -> [];
        _ -> collect_layouts(Dir, PagesDir, LayoutMap, [])
    end;
layouts_for(_, _) ->
    [].

collect_layouts(Dir, PagesDir, LayoutMap, Acc) ->
    Acc1 = case maps:find(Dir, LayoutMap) of
        {ok, L} -> [L | Acc];
        error -> Acc
    end,
    case Dir =:= PagesDir orelse Dir =:= <<"/">> orelse Dir =:= <<".">> of
        true -> Acc1;
        false ->
            Parent = filename:dirname(Dir),
            case Parent =:= Dir of
                true -> Acc1;
                false -> collect_layouts(Parent, PagesDir, LayoutMap, Acc1)
            end
    end.

not_found(#{not_found := NF}) -> NF.
all_pages(#{pages := Ps}) -> Ps.
all_endpoints(#{endpoints := Es}) -> Es.

file_to_route_pattern(FileBin, PagesDirBin) ->
    Rel0 = case string:prefix(FileBin, PagesDirBin) of
        nomatch -> FileBin;
        R -> string:trim(R, leading, "/")
    end,
    NoExt = lyn_source_file:path(Rel0),
    Segs = binary:split(NoExt, <<"/">>, [global, trim_all]),
    Segs1 = case lists:reverse(Segs) of
        [<<"index">> | RestRev] -> lists:reverse(RestRev);
        _ -> Segs
    end,
    Mapped = lists:map(
        fun(Seg) ->
            case Seg of
                <<"[...", Rest/binary>> ->
                    Name = binary:replace(Rest, <<"]">>, <<>>),
                    <<"*", Name/binary>>;
                <<"[", Rest/binary>> ->
                    Name = binary:replace(Rest, <<"]">>, <<>>),
                    <<":", Name/binary>>;
                _ -> Seg
            end
        end,
        Segs1
    ),
    case Mapped of
        [] -> <<"/">>;
        _ -> <<"/", (iolist_to_binary(lists:join(<<"/">>, Mapped)))/binary>>
    end.

compile_route(Pattern0, Entry) ->
    Pattern = normalize_req_path(Pattern0),
    Segs = binary:split(Pattern, <<"/">>, [global, trim_all]),
    {ParsedSegs, Score} = lists:foldl(
        fun(Seg, {Acc, Sc}) ->
            case Seg of
                <<"*", Name/binary>> ->
                    {Acc ++ [{splat, Name}], Sc + 1};
                <<":", Rest/binary>> ->
                    {Name, Type} = case binary:split(Rest, <<"::">>) of
                        [N, T] -> {N, T};
                        [N] -> {N, <<"str">>}
                    end,
                    {Acc ++ [{param, Name, Type}], Sc + 10};
                _ ->
                    {Acc ++ [{lit, Seg}], Sc + 100}
            end
        end,
        {[], 0},
        Segs
    ),
    Entry#{pattern => Pattern, segments => ParsedSegs, score => Score}.

sort_routes(Routes) ->
    lists:sort(
        fun(#{score := S1, pattern := P1}, #{score := S2, pattern := P2}) ->
            if
                S1 =/= S2 -> S1 > S2;
                true -> byte_size(P1) >= byte_size(P2)
            end
        end,
        Routes
    ).

match_route_list(_Path, []) ->
    none;
match_route_list(Path, [Route | Rest]) ->
    ReqSegs = binary:split(Path, <<"/">>, [global, trim_all]),
    case match_segments(maps:get(segments, Route), ReqSegs, #{}) of
        {ok, Params} -> {ok, Route, Params};
        nomatch -> match_route_list(Path, Rest)
    end.

match_segments([], [], Params) ->
    {ok, Params};
match_segments([{splat, Name}], ReqSegs, Params) ->
    {ok, Params#{Name => iolist_to_binary(lists:join(<<"/">>, ReqSegs))}};
match_segments([{lit, S} | R1], [S | R2], Params) ->
    match_segments(R1, R2, Params);
match_segments([{param, Name, Type} | R1], [Val | R2], Params) ->
    case coerce_param(Val, Type) of
        {ok, Typed} -> match_segments(R1, R2, Params#{Name => Typed});
        error -> nomatch
    end;
match_segments(_, _, _) ->
    nomatch.

coerce_param(Val, <<"int">>) ->
    try {ok, binary_to_integer(Val)} catch _:_ -> error end;
coerce_param(Val, <<"integer">>) ->
    coerce_param(Val, <<"int">>);
coerce_param(Val, <<"float">>) ->
    try {ok, binary_to_float(Val)} catch _:_ ->
        try {ok, float(binary_to_integer(Val))} catch _:_ -> error end
    end;
coerce_param(<<"true">>, <<"bool">>) -> {ok, true};
coerce_param(<<"1">>, <<"bool">>) -> {ok, true};
coerce_param(<<"false">>, <<"bool">>) -> {ok, false};
coerce_param(<<"0">>, <<"bool">>) -> {ok, false};
coerce_param(_, <<"bool">>) -> error;
coerce_param(Val, _) ->
    {ok, Val}.

normalize_req_path(<<>>) -> <<"/">>;
normalize_req_path(<<"/">>) -> <<"/">>;
normalize_req_path(P) ->
    P1 = case P of <<"/", _/binary>> -> P; _ -> <<"/", P/binary>> end,
    string:trim(P1, trailing, "/").

normalize_dir(Dir) ->
    string:trim(to_bin(filename:absname(to_bin(Dir))), trailing, "/").

is_under(File, Dir) ->
    case string:prefix(File, <<Dir/binary, "/">>) of
        nomatch -> false;
        _ -> true
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
