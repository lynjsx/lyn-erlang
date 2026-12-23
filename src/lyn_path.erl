-module(lyn_path).

%% Where a path really leads once every symlink in it is followed, and whether that is inside a folder.

-export([inside/2, real/1]).

-include_lib("kernel/include/file.hrl").

-define(MAX_LINKS, 40).

%% The real path of the regular file `Rel` in the folder `Root`, if it lies inside that folder
-spec inside(string(), string()) -> {ok, string()} | error.
inside(Root, Rel) ->
    %% One look for a file that isn't there, as for every page: links are only followed for one that is
    case file:read_file_info(filename:join(Root, Rel), [raw]) of
        {ok, #file_info{type = regular}} -> inside_for_real(Root, Rel);
        _ -> error
    end.

inside_for_real(Root, Rel) ->
    case {real(Root), real(filename:join(Root, Rel))} of
        {{ok, RealRoot}, {ok, RealFile}} ->
            case lists:prefix(RealRoot ++ "/", RealFile) andalso filelib:is_regular(RealFile) of
                true -> {ok, RealFile};
                false -> error
            end;
        _ -> error
    end.

%% Follows the links in every part of the path; `error` for something that isn't there or goes round in circles
-spec real(string()) -> {ok, string()} | error.
real(Path) ->
    [Top | Rest] = filename:split(filename:absname(Path)),
    real(Rest, Top, ?MAX_LINKS).

real(_, _, 0) -> error;
real([], At, _) -> {ok, At};
real(["." | Rest], At, N) -> real(Rest, At, N);
real([".." | Rest], At, N) -> real(Rest, filename:dirname(At), N);
real([Part | Rest], At, N) ->
    Next = filename:join(At, Part),
    case file:read_link_all(Next) of
        {ok, Target} when is_list(Target) ->
            case filename:split(Target) of
                ["/" | Abs] -> real(Abs ++ Rest, "/", N - 1);
                Rel -> real(Rel ++ Rest, At, N - 1)
            end;
        {ok, _} -> error;
        {error, einval} -> real(Rest, Next, N);
        {error, _} -> error
    end.
