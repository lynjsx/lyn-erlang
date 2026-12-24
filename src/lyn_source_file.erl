-module(lyn_source_file).

%% The names of Lyn's source files. card.lyne and card.lerl are the same kind of file: a project may use either extension,
%% or both side by side. "extension" in lyn.json says which one the generators write.

-export([extensions/0, is/1, name/1, path/1, find/1, target/3]).

%% The default first
-spec extensions() -> [binary()].
extensions() -> [<<"lyne">>, <<"lerl">>].

-spec is(file:filename_all()) -> boolean().
is(Path) -> split(Path) =/= none.

%% The file's name without its folder and extension: ui/pages/index.lerl is index
-spec name(file:filename_all()) -> binary().
name(Path) ->
    case split(Path) of
        none -> base(Path);
        Name -> Name
    end.

%% The path without the extension: ui/pages/index
-spec path(binary()) -> binary().
path(Path) ->
    case split(Path) of
        none -> Path;
        Name -> binary:part(Path, 0, byte_size(Path) - byte_size(base(Path)) + byte_size(Name))
    end.

%% The source files in a folder and those below it
-spec find(file:filename()) -> [file:filename()].
find(Dir) ->
    [F || F <- filelib:wildcard(filename:join([Dir, "**", "*.{" ++ lists:flatten(lists:join(",", [binary_to_list(E) || E <- extensions()])) ++ "}"])), is(F)].

%% Where a generator writes: the file that is there with either extension (so a component never gets a second file beside
%% its first), else a new one with the project's.
-spec target(file:filename(), unicode:chardata(), binary()) -> file:filename().
target(Dir, Name, Extension) ->
    Path = fun(E) -> filename:join(Dir, unicode:characters_to_list([Name, $., E])) end,
    case [P || E <- extensions(), P <- [Path(E)], element(1, file:read_link_info(P)) =:= ok] of
        [There | _] -> There;
        [] -> Path(Extension)
    end.

split(Path) ->
    Base = base(Path),
    case [binary:part(Base, 0, byte_size(Base) - byte_size(E) - 1)
          || E <- extensions(), byte_size(Base) > byte_size(E) + 1,
             binary:part(Base, byte_size(Base), -byte_size(E) - 1) =:= <<$., E/binary>>] of
        [Name | _] -> Name;
        [] -> none
    end.

base(Path) -> filename:basename(case is_binary(Path) of true -> Path; false -> unicode:characters_to_binary(Path) end).
