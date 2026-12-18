-module(lyn_package).

%% Where Lyn's own files are (`runtime/dist/`, `priv/`): next to its code, whatever folder the app is started from.

-export([file/1]).

%% `lyn_package:file(["runtime", "dist", "lyn.js"])`
-spec file([file:name_all()]) -> {ok, file:filename()} | error.
file(Segments) ->
    Found = [F || Root <- roots(), F <- [filename:join([Root | Segments])], filelib:is_regular(F)],
    case Found of
        [File | _] -> {ok, File};
        [] -> error
    end.

roots() ->
    FromEnv = case os:getenv("LYN_PACKAGE_ROOT") of
        Dir when is_list(Dir), Dir =/= "" -> [Dir];
        _ -> []
    end,
    %% A dependency's `ebin` stands in the package; the repository's own in `_build/<profile>/lib/lyn`
    FromBeam = case code:which(?MODULE) of
        Beam when is_list(Beam), Beam =/= "" ->
            Ebin = filename:dirname(filename:absname(Beam)),
            [filename:dirname(Ebin), up(Ebin, 5)];
        _ -> []
    end,
    %% A checkout in `_checkouts/` has only its `ebin`, `priv` and `src` in `_build`
    FromSource = case proplists:get_value(source, ?MODULE:module_info(compile)) of
        Source when is_list(Source) -> [up(filename:absname(Source), 2)];
        _ -> []
    end,
    FromEnv ++ FromBeam ++ FromSource.

up(Path, 0) -> Path;
up(Path, N) -> up(filename:dirname(Path), N - 1).
