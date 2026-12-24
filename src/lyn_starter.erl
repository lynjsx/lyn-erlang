-module(lyn_starter).

%% What `lyne new` writes: the settings of a new app and the files of its preset (priv/starters).

-export([presets/0, create/4, has_sign_in/1, write_new/2, write_private/2, shell/1, command/0]).

%% The folders of priv/starters that make up a preset; of two files with the same name the later folder's counts
-define(PRESETS, [
    {<<"default">>, ["base", "account"]},
    {<<"minimal">>, ["base"]},
    {<<"api">>, ["base", "api"]},
    {<<"saas">>, ["base", "account", "saas"]}
]).

-spec presets() -> [binary()].
presets() -> [P || {P, _} <- ?PRESETS].

-spec has_sign_in(binary()) -> boolean().
has_sign_in(Preset) -> lists:member("account", proplists:get_value(Preset, ?PRESETS)).

%% The app in this folder, which is empty or holds .git only
-spec create(file:filename(), binary(), binary(), binary()) -> ok.
create(Dir, Preset, Name, Ext) ->
    Folders = proplists:get_value(Preset, ?PRESETS),
    [ok = filelib:ensure_path(filename:join([Dir | F])) || F <- [["ui", "pages"], ["ui", "components"], ["public"], ["database", "migrations"], ["app"]]],
    ok = write_new(filename:join(Dir, "lyn.json"), project_json(Name, Ext)),
    ok = write_private(filename:join(Dir, ".env"), iolist_to_binary([
        <<"APP_ENV=dev\n">>,
        <<"APP_KEY=">>, binary:encode_hex(crypto:strong_rand_bytes(32), lowercase), <<"\n">>,
        <<"APP_NAME=\"">>, re:replace(Name, <<"[\"\\\\$`\\x00-\\x1f]">>, <<>>, [global]), <<"\"\n">>,
        <<"# The SQLite database lyn.json names; LYN_DB_PATH points at another file\n">>,
        <<"# LYN_DB_PATH=database/app.sqlite\n">>
    ])),
    ok = write_new(filename:join(Dir, ".gitignore"),
                   <<".env\n/.lyn-cache/\n/dist/\n/build/\n/storage/\n/database/*.sqlite\n/database/*.sqlite-*\n*.beam\nerl_crash.dump\n">>),
    ok = write_new(filename:join([Dir, "database", "migrations", ".gitkeep"]), <<>>),
    maps:foreach(fun(Rel, Path) ->
        {ok, Text} = file:read_file(Path),
        Target = target(Dir, Rel, Ext),
        ok = filelib:ensure_dir(Target),
        ok = write_new(Target, filled(Text, Preset, Name))
    end, files(Folders)),
    ok.

files(Folders) ->
    {ok, Known} = lyn_package:file(["priv", "starters", "base", "app", "bootstrap.erl"]),
    Starters = lists:foldl(fun(_, Path) -> filename:dirname(Path) end, Known, [1, 2, 3]),
    maps:from_list([{F, Path} || Folder <- Folders, Root <- [filename:join(Starters, Folder)],
                                 F <- filelib:wildcard("**", Root), Path <- [filename:join(Root, F)], filelib:is_regular(Path)]).

%% (1_create_users.sql, 2_create_projects.sql: they get the time, in that order)
target(Dir, "database/migrations/" ++ Numbered, _) ->
    [_, Name] = string:split(Numbered, "_"),
    Folder = filename:join([Dir, "database", "migrations"]),
    filename:join(Folder, lyn_migrator:file_name(Folder, filename:rootname(Name)));
target(Dir, Rel, Ext) ->
    case filename:extension(Rel) of
        ".lyne" -> filename:join(Dir, filename:rootname(Rel) ++ "." ++ binary_to_list(Ext));
        _ -> filename:join(Dir, Rel)
    end.

filled(Text, Preset, Name) ->
    Links = case Preset of
        <<"saas">> -> <<"        <p><a href=\"/projects\">Projects</a> · <a href=\"/settings\">Settings</a></p>\n"/utf8>>;
        _ -> <<>>
    end,
    binary:replace(binary:replace(Text, <<"{{name}}">>, in_markup(Name)), <<"{{links}}">>, Links).

%% A folder's name can have anything in it: in the page's source it is a text, not code
in_markup(Name) ->
    case re:run(Name, <<"^[\\p{L}\\p{N} ]*\\z">>, [unicode, ucp, {capture, none}]) of
        match -> Name;
        nomatch -> <<"your new app">>
    end.

%% Every standard key, in the standard order
project_json(Name, Ext) ->
    iolist_to_binary([
        <<"{\n">>,
        <<"    \"name\": ">>, lyn_json:encode(Name), <<",\n">>,
        <<"    \"sources\": [\"ui\"],\n">>,
        <<"    \"pages\": \"ui/pages\",\n">>,
        <<"    \"components\": \"ui/components\",\n">>,
        <<"    \"extension\": \"">>, Ext, <<"\",\n">>,
        <<"    \"public\": \"public\",\n">>,
        <<"    \"cache\": \".lyn-cache\",\n">>,
        <<"    \"navigation\": \"spa\",\n">>,
        <<"    \"bootstrap\": \"app/bootstrap.erl\",\n">>,
        <<"    \"database\": \"database/app.sqlite\",\n">>,
        <<"    \"migrations\": \"database/migrations\",\n">>,
        <<"    \"port\": 8080\n">>,
        <<"}\n">>
    ]).

%% Never writes over a file that is there
-spec write_new(file:filename(), iodata()) -> ok | {error, file:posix() | badarg | terminated}.
write_new(Path, Content) -> file:write_file(Path, Content, [exclusive]).

%% A new file with a secret in it: only this user can read it before the first byte is there
-spec write_private(file:filename(), iodata()) -> ok | {error, file:posix() | badarg | terminated | system_limit}.
write_private(Path, Content) ->
    case file:open(Path, [write, exclusive, raw, binary]) of
        {ok, F} ->
            try
                case file:change_mode(Path, 8#600) of
                    ok -> file:write(F, Content);
                    Error -> Error
                end
            after file:close(F)
            end;
        Error -> Error
    end.

%% The program as a person types it: its name when that is this program, else its path (bin/lyne says which)
-spec command() -> unicode:chardata().
command() ->
    case os:getenv("LYN_COMMAND") of
        Set when is_list(Set), Set =/= "" -> shell(Set);
        _ -> "lyne"
    end.

%% One word for a shell
-spec shell(unicode:chardata()) -> binary().
shell(Text0) ->
    Text = unicode:characters_to_binary(Text0),
    case re:run(Text, <<"^[A-Za-z0-9_./:@%+,=-]+\\z">>, [{capture, none}]) of
        match -> Text;
        nomatch -> <<"'", (binary:replace(Text, <<"'">>, <<"'\\''">>, [global]))/binary, "'">>
    end.
