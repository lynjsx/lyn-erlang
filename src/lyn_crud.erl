-module(lyn_crud).

%% The CRUD page generator (`lyne make:crud <table>` and Studio's "CRUD Generator"): one .lyne page under
%% ui/pages with a list of a table's rows (a paginated table, or a virtual list for long tables), a form to add and
%% edit them, and delete buttons. Its server functions check a permission (`<table>.manage`) themselves, because a
%% browser can call them without the page; `auth` adds `-auth(true)` as well, and `public` leaves both out: then everybody
%% may read and change the rows.
%%
%% Fields come from `fields` ("title:string,price:float,done:bool,notes:text:nullable") or from the table's
%% columns. A table that isn't there yet gets a migration in the migrations folder.

-include("lyn.hrl").

-export([generate/3, parse_fields/1]).

-define(TYPES, [<<"string">>, <<"text">>, <<"int">>, <<"integer">>, <<"float">>, <<"number">>, <<"bool">>, <<"boolean">>, <<"email">>]).

%% Opts: fields (binary spec or undefined), virtual, auth, public, force. In the answer: `access` is the permission that the
%% page asks for, or `public`; `migration` is the file that was written; `migrate` says whether the table waits for one.
generate(Model0, #lyn_config{} = Cfg, Opts) ->
    Model = string:trim(to_bin(Model0)),
    Table = table_name(Model),
    Exists = lists:member(Table, safe_tables()),
    Fields = case maps:get(fields, Opts, undefined) of
        Spec when is_binary(Spec), Spec =/= <<>> -> parse_fields(Spec);
        _ when Exists -> table_fields(Table);
        _ -> []
    end,
    %% (columns that the developer names are taken as named)
    KeptOff = case maps:get(fields, Opts, undefined) of
        Given when is_binary(Given), Given =/= <<>> -> [];
        _ when Exists -> kept_off(Table);
        _ -> []
    end,
    Fields =:= [] andalso KeptOff =/= [] andalso error({crud, iolist_to_binary([<<"The columns of ">>, Table, <<" hold secrets or rights by their names (">>,
        lists:join(<<", ">>, [N || {N, _} <- KeptOff]), <<"): name the ones the page shows with --fields">>])}),
    Fields =:= [] andalso error({crud, case Exists of
        true -> <<"The table ", Table/binary, " has no column besides id and timestamps">>;
        false -> <<"There is no table ", Table/binary, ": give its fields (title:string,price:float,done:bool)">>
    end}),
    Virtual = maps:get(virtual, Opts, false) =:= true,
    Auth = maps:get(auth, Opts, false) =:= true,
    Force = maps:get(force, Opts, false) =:= true,
    Access = case maps:get(public, Opts, false) =:= true of true -> public; false -> <<Table/binary, ".manage">> end,
    PagesDir = unicode:characters_to_list(lyn_config:resolve_path(Cfg, Cfg#lyn_config.pages)),
    Path = lyn_source_file:target(PagesDir, Table, Cfg#lyn_config.extension),
    write(Path, source(Table, Fields, KeptOff, Virtual, Auth, Access), Force, Cfg),
    Migration = case Exists orelse waiting(Table, Cfg) of
        true -> undefined;
        false -> write_migration(Table, Fields, Cfg)
    end,
    #{path => unicode:characters_to_binary(Path), table => Table, component => <<Table/binary, "_page">>,
      route => route(Table), access => Access, migrate => not Exists, mode => case Virtual of true -> <<"VirtualList">>; false -> <<"Paginated DataTable">> end,
      migration => Migration, fields => Fields}.

%% /log-entries for log_entries, as in every port
route(Table) -> <<"/", (binary:replace(Table, <<"_">>, <<"-">>, [global]))/binary>>.

%% A migration that makes this table is there already and hasn't run
waiting(Table, Cfg) ->
    Dir = lyn_config:resolve_path(Cfg, Cfg#lyn_config.migrations_dir),
    lists:any(fun(Name) -> re:run(Name, <<"^[0-9_]*create_", Table/binary, "(?:_table)?\\.">>, [{capture, none}]) =:= match end, lyn_migrator:names(Dir)).

%% Without force the page is made only if it isn't there, so of two runs at once one is told it is
write(Path, Source, Force, Cfg) ->
    Written = case filelib:ensure_dir(Path) of
        ok when Force -> file:write_file(Path, Source);
        ok ->
            case file:open(Path, [write, exclusive, binary, raw]) of
                {ok, Fd} -> try file:write(Fd, Source) after file:close(Fd) end;
                {error, eexist} -> error({crud, <<(rel(Cfg, Path))/binary, " is there already (tick Overwrite in Studio, or pass --force, to replace it)">>});
                Error -> Error
            end;
        Error -> Error
    end,
    Written =:= ok orelse error({crud, iolist_to_binary(["Could not write ", rel(Cfg, Path), ": ", file:format_error(element(2, Written))])}).

parse_fields(Spec) ->
    lists:filtermap(fun(Part0) ->
        Part = string:trim(Part0),
        Bits = binary:split(Part, <<":">>, [global]),
        Name = re:replace(string:trim(hd(Bits)), <<"[^A-Za-z0-9_]">>, <<>>, [global, {return, binary}]),
        case Name =:= <<>> orelse Name =:= <<"id">> orelse re:run(Name, <<"^[A-Za-z_]">>) =:= nomatch of
            true -> false;
            false ->
                Raw = string:lowercase(string:trim(nth(2, Bits, <<"string">>))),
                Type = case {Raw, lists:member(Raw, ?TYPES)} of
                    {<<>>, _} -> <<"string">>;
                    {_, true} -> norm_type(Raw);
                    _ -> error({crud, iolist_to_binary([<<"There is no type ">>, Raw, <<" (the field ">>, Name, <<"). There are: ">>, lists:join(<<", ">>, ?TYPES)])})
                end,
                Last = string:lowercase(string:trim(nth(3, Bits, <<"required">>))),
                (length(Bits) =< 3 andalso lists:member(Last, [<<"required">>, <<"nullable">>]))
                    orelse error({crud, <<"The field ", Name/binary, ": after its type comes nullable, required or nothing">>}),
                Required = Last =/= <<"nullable">>,
                {true, #{name => string:lowercase(Name), type => Type, label => label(Name), required => Required}}
        end
    end, binary:split(Spec, <<",">>, [global])).

norm_type(<<"integer">>) -> <<"int">>;
norm_type(<<"number">>) -> <<"float">>;
norm_type(<<"boolean">>) -> <<"bool">>;
norm_type(T) -> T.

nth(N, L, _Default) when length(L) >= N -> lists:nth(N, L);
nth(_, _, Default) -> Default.

table_fields(Table) ->
    [#{name => N, type => col_type(maps:get(<<"type">>, C, <<>>)), label => label(N), required => maps:get(<<"notnull">>, C, 0) =:= 1}
     || #{<<"name">> := N} = C <- lyn_db:columns(Table),
        not lists:member(N, [<<"id">>, <<"created_at">>, <<"updated_at">>]), not is_kept_off(N),
        re:run(N, <<"^[a-z_][a-z0-9_]*$">>) =/= nomatch].

%% The columns that a page made from the table leaves out, and whether a new row needs a value for them
kept_off(Table) ->
    [{re:replace(N, <<"[^A-Za-z0-9_ ]">>, <<"_">>, [global, {return, binary}]),
      maps:get(<<"notnull">>, C, 0) =:= 1 andalso not is_binary(maps:get(<<"dflt_value">>, C, undefined))}
     || #{<<"name">> := N} = C <- lyn_db:columns(Table), is_kept_off(N)].

%% By its name the column holds a secret (a password's hash, a token: the names Studio masks), or it decides who may do
%% what (role, is_admin), which a form for everybody mustn't change
is_kept_off(Name) ->
    lyn_redact:sensitive(Name) orelse
        re:run(Name, <<"(?:^|_)(?:salt|otp)(?:_|\\z)|^roles?\\z|^is_?(?:admin|staff|superuser)\\z|^admin\\z|permissions?\\z">>, [caseless, {capture, none}]) =:= match.

col_type(T0) ->
    T = string:uppercase(T0),
    case {binary:match(T, <<"INT">>), binary:match(T, [<<"REAL">>, <<"FLOA">>, <<"DOUB">>, <<"NUM">>, <<"DEC">>]), binary:match(T, <<"BOOL">>)} of
        {_, _, {_, _}} -> <<"bool">>;
        {{_, _}, _, _} -> <<"int">>;
        {_, {_, _}, _} -> <<"float">>;
        _ -> <<"string">>
    end.

safe_tables() ->
    try lyn_db:tables() catch _:_ -> [] end.

%% `Post` and `post` are the table `posts`; `posts` stays `posts`
table_name(Model) ->
    Snake = string:lowercase(re:replace(Model, <<"([a-z0-9])([A-Z])">>, <<"\\1_\\2">>, [global, {return, binary}])),
    Clean = string:trim(re:replace(Snake, <<"[^a-z0-9_]+">>, <<"_">>, [global, {return, binary}]), both, "_"),
    re:run(Clean, <<"^[a-z][a-z0-9_]{0,62}$">>) =/= nomatch
        orelse error({crud, <<"Invalid model or table name: '", Model/binary, "' (letters, digits and _)">>}),
    case lists:member(Clean, safe_tables()) of
        true -> Clean;
        false -> plural(Clean)
    end.

plural(Name) ->
    case lists:any(fun(S) -> suffix(Name, S) end, [<<"s">>, <<"x">>, <<"z">>, <<"ch">>, <<"sh">>]) of
        true -> case suffix(Name, <<"s">>) of true -> Name; false -> <<Name/binary, "es">> end;
        false ->
            case re:run(Name, <<"[^aeiou]y$">>) of
                {match, _} -> <<(binary:part(Name, 0, byte_size(Name) - 1))/binary, "ies">>;
                nomatch -> <<Name/binary, "s">>
            end
    end.

label(Name) ->
    Words = [W || W <- binary:split(Name, <<"_">>, [global]), W =/= <<>>],
    iolist_to_binary(lists:join(<<" ">>, [<<(string:uppercase(binary:part(W, 0, 1)))/binary, (binary:part(W, 1, byte_size(W) - 1))/binary>> || W <- Words])).

write_migration(Table, Fields, Cfg) ->
    Dir = unicode:characters_to_list(lyn_config:resolve_path(Cfg, Cfg#lyn_config.migrations_dir)),
    Name = lyn_migrator:file_name(Dir, ["create_", Table]),
    Path = filename:join(Dir, Name),
    Cols = [[<<"    ">>, lyn_query:quoted(N), <<" ">>, sql_type(T), case R of true -> <<" NOT NULL">>; false -> <<>> end, <<",\n">>]
            || #{name := N, type := T, required := R} <- Fields],
    Sql = iolist_to_binary([<<"CREATE TABLE IF NOT EXISTS ">>, lyn_query:quoted(Table), <<" (\n    id INTEGER PRIMARY KEY AUTOINCREMENT,\n">>, Cols,
                            <<"    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP\n);\n\n-- down\nDROP TABLE IF EXISTS ">>, lyn_query:quoted(Table), <<";\n">>]),
    ok = filelib:ensure_dir(Path),
    ok = file:write_file(Path, Sql, [exclusive]),
    rel(Cfg, Path).

sql_type(<<"int">>) -> <<"INTEGER">>;
sql_type(<<"bool">>) -> <<"INTEGER">>;
sql_type(<<"float">>) -> <<"REAL">>;
sql_type(_) -> <<"TEXT">>.

%% ---------------------------------------------------------------------------------------------
%% The page

source(Table, Fields, KeptOff, Virtual, Auth, Access) ->
    Guard = iolist_to_binary([case Access of public -> <<>>; _ -> [<<"-permission(<<\"">>, Access, <<"\">>).\n">>] end,
                              case Auth of true -> <<"-auth(true).\n">>; false -> <<>> end]),
    Names = [N || #{name := N} <- Fields],
    NameList = iolist_to_binary(lists:join(<<", ">>, [[<<"<<\"">>, N, <<"\">>">>] || N <- Names])),
    Required = iolist_to_binary(lists:join(<<", ">>, [[<<"<<\"">>, N, <<"\">>">>] || #{name := N, required := true} <- Fields])),
    Convert = iolist_to_binary(lists:join(<<",\n">>, [[<<"        <<\"">>, N, <<"\">> => ">>, convert(T, N)] || #{name := N, type := T} <- Fields])),
    Inputs = iolist_to_binary([input(F) || F <- Fields]),
    Heads = iolist_to_binary([[<<"                    <th style=\"text-align:left;padding:8px\">">>, L, <<"</th>\n">>] || #{label := L} <- Fields]),
    Cells = iolist_to_binary([[<<"                        <td style=\"padding:8px\">{Text(maps:get(<<\"">>, N, <<"\">>, R, <<\"\">>))}</td>\n">>] || #{name := N} <- Fields]),
    Title = label(Table),
    iolist_to_binary([
        <<"%% CRUD page for the table ">>, Table, <<", made by `lyne make:crud` / Lyn Studio.\n">>,
        case Access of
            public -> <<"%% Everybody may open it and change the rows (--public): put -auth(true). or -permission(...). above each -rpc\n"
                        "%% function and the page to change that.\n\n">>;
            _ -> [<<"%% Every server function checks the permission itself: a browser can call them without the page.\n">>,
                  <<"%% Give it to a role: lyn_permissions:define_role(<<\"editor\">>, [<<\"">>, Access, <<"\">>]).\n\n">>]
        end,
        <<"fields() -> [">>, NameList, <<"].\n\n">>,
        <<"-rpc.\n">>, Guard,
        <<"list_rows(Page) when is_integer(Page) ->\n">>,
        <<"    %% (only what the page shows goes to the browser; lyn_json:exact: whole numbers that a browser would round are\n"
          "    %% texts there, an id too, and come back as they were)\n">>,
        <<"    Q = lyn_query:order_by(lyn_query:select(lyn_query:from(<<\"">>, Table, <<"\">>), [<<\"id\">> | fields()]), <<\"id\">>, <<\"DESC\">>),\n">>,
        case Virtual of
            true -> <<"    #{<<\"items\">> => lyn_json:exact(lyn_query:get(lyn_query:limit(Q, 10000))), <<\"page\">> => 1, <<\"lastPage\">> => 1}.\n\n">>;
            false ->
                <<"    Total = lyn_query:count(Q),\n"
                  "    Last = max(1, (Total + 25 - 1) div 25),\n"
                  "    P = max(1, min(Last, Page)),\n"
                  "    #{<<\"items\">> => lyn_json:exact(lyn_query:get(lyn_query:offset(lyn_query:limit(Q, 25), (P - 1) * 25))),\n"
                  "      <<\"page\">> => P, <<\"lastPage\">> => Last, <<\"total\">> => Total}.\n\n">>
        end,
        <<"-rpc.\n">>, Guard,
        <<"save_row(Id, Values, Page) when is_map(Values) ->\n">>,
        <<"    Row = clean(Values),\n">>,
        <<"    Missing = [K || K <- [">>, Required, <<"], maps:get(K, Row, null) =:= null orelse maps:get(K, Row) =:= <<\"\">>],\n">>,
        <<"    Missing =:= [] orelse lyn_rpc_error:validation(maps:from_list([{K, [<<\"Required\">>]} || K <- Missing])),\n">>,
        <<"    case Id of\n">>,
        <<"        null ->\n">>,
        <<"            #{changes := N} = lyn_query:insert(lyn_query:from(<<\"">>, Table, <<"\">>), Row),\n">>,
        <<"            N =:= 0 andalso lyn_rpc_error:raise(<<\"The database didn't take this row\">>, 422);\n">>,
        <<"        _ ->\n">>,
        <<"            Q = lyn_query:where(lyn_query:from(<<\"">>, Table, <<"\">>), <<\"id\">>, Id),\n">>,
        <<"            #{changes := N} = lyn_query:update(Q, Row),\n">>,
        <<"            N =:= 0 andalso lyn_query:count(Q) =:= 0 andalso lyn_rpc_error:raise(<<\"This row is gone\">>, 404),\n">>,
        <<"            N =:= 0 andalso lyn_rpc_error:raise(<<\"The database didn't take this change\">>, 422)\n">>,
        <<"    end,\n">>,
        <<"    list_rows(Page).\n\n">>,
        <<"-rpc.\n">>, Guard,
        <<"delete_row(Id, Page) ->\n">>,
        <<"    #{changes := N} = lyn_query:delete(lyn_query:where(lyn_query:from(<<\"">>, Table, <<"\">>), <<\"id\">>, Id)),\n">>,
        <<"    N =:= 0 andalso lyn_rpc_error:raise(<<\"This row is gone, or the database keeps it\">>, 404),\n">>,
        <<"    list_rows(Page).\n\n">>,
        case KeptOff of
            [] -> <<>>;
            _ -> [<<"%% Left out, as they hold secrets or rights: ">>,
                  lists:join(<<", ">>, [[N, case Needed of true -> <<" (can't be empty)">>; false -> <<>> end] || {N, Needed} <- KeptOff]), <<".\n">>,
                  case lists:keymember(true, 2, KeptOff) of
                      true -> <<"%% A new row needs a value for what can't be empty: set it in the map below, as in <<\"name\">> => Value.\n">>;
                      false -> <<>>
                  end]
        end,
        <<"clean(Values) ->\n">>,
        <<"    V = maps:with(fields(), Values),\n">>,
        <<"    Str = fun(K) -> case maps:get(K, V, <<\"\">>) of B when is_binary(B) -> string:trim(B); null -> <<\"\">>; X -> X end end,\n">>,
        <<"    _ = Str,\n">>,
        <<"    #{\n">>, Convert, <<"\n    }.\n\n">>,
        <<"-page(\"">>, route(Table), <<"\").\n">>, Guard,
        Table, <<"_page() ->\n">>,
        <<"    Data = state(list_rows(1)),\n">>,
        <<"    Editing = state(undefined),\n">>,
        <<"    Draft = state(#{}),\n">>,
        <<"    Error = state(<<\"\">>),\n">>,
        <<"    Rows = maps:get(<<\"items\">>, Data, []),\n">>,
        <<"    Page = maps:get(<<\"page\">>, Data, 1),\n">>,
        <<"    Last = maps:get(<<\"lastPage\">>, Data, 1),\n">>,
        <<"    Text = fun(V) when is_binary(V) -> V; (V) when is_integer(V) -> integer_to_binary(V); (V) when is_float(V) -> float_to_binary(V, [short]); (true) -> <<\"yes\">>; (false) -> <<\"no\">>; (_) -> <<\"\">> end,\n">>,
        <<"    Btn = \"padding:5px 10px;border:1px solid #cbd5e1;border-radius:6px;background:#fff;cursor:pointer;font:inherit\",\n">>,
        <<"    <main style=\"max-width:960px;margin:24px auto;padding:0 16px;font:14px/1.5 ui-sans-serif,system-ui,sans-serif\">\n">>,
        <<"        <header style=\"display:flex;justify-content:space-between;align-items:center\">\n">>,
        <<"            <h1>">>, Title, <<"</h1>\n">>,
        <<"            <button type=\"button\" style={Btn} onClick={fun() -> Editing := new, Draft := #{}, Error := <<\"\">> end}>New</button>\n">>,
        <<"        </header>\n">>,
        <<"        {case Editing of\n">>,
        <<"            undefined -> undefined;\n">>,
        <<"            _ ->\n">>,
        <<"                <form style=\"display:grid;gap:10px;padding:14px;border:1px solid #e2e8f0;border-radius:10px;margin-bottom:16px\"\n">>,
        <<"                      onSubmit={fun(E) ->\n">>,
        <<"                          E.preventDefault(),\n">>,
        <<"                          Id = case Editing of new -> null; X -> X end,\n">>,
        <<"                          try\n">>,
        <<"                              Data := save_row(Id, Draft, Page),\n">>,
        <<"                              Error := <<\"\">>,\n">>,
        <<"                              Editing := undefined\n">>,
        <<"                          catch _:Why -> Error := Why\n">>,
        <<"                          end\n">>,
        <<"                      end}>\n">>,
        Inputs,
        <<"                    {case Error of <<\"\">> -> undefined; _ -> <p style=\"color:#b91c1c\">{Error}</p> end}\n">>,
        <<"                    <div style=\"display:flex;gap:8px\">\n">>,
        <<"                        <button type=\"submit\" style={Btn}>Save</button>\n">>,
        <<"                        <button type=\"button\" style={Btn} onClick={fun() -> Editing := undefined, Error := <<\"\">> end}>Cancel</button>\n">>,
        <<"                    </div>\n">>,
        <<"                </form>\n">>,
        <<"        end}\n">>,
        <<"        {case Editing =:= undefined andalso Error =/= <<\"\">> of true -> <p role=\"alert\" style=\"color:#b91c1c\">{Error}</p>; false -> undefined end}\n">>,
        case Virtual of
            true -> <<"        <div style=\"max-height:520px;overflow-y:auto;border:1px solid #e2e8f0;border-radius:10px\">\n">>;
            false -> <<"        <div style=\"overflow-x:auto\">\n">>
        end,
        <<"            <table style=\"width:100%;border-collapse:collapse\">\n">>,
        <<"                <thead><tr>\n">>, Heads, <<"                    <th></th>\n                </tr></thead>\n">>,
        <<"                <tbody>\n">>,
        <<"                    {[<tr key={maps:get(<<\"id\">>, R)} style=\"border-top:1px solid #e2e8f0\">\n">>,
        Cells,
        <<"                        <td style=\"padding:8px;text-align:right;white-space:nowrap\">\n">>,
        <<"                            <button type=\"button\" style={Btn} onClick={fun() -> Editing := maps:get(<<\"id\">>, R), Draft := R, Error := <<\"\">> end}>Edit</button>\n">>,
        <<"                            <button type=\"button\" style={Btn} onClick={fun() -> Error := <<\"\">>, try Data := delete_row(maps:get(<<\"id\">>, R), Page) catch _:Why -> Error := Why end end}>Delete</button>\n">>,
        <<"                        </td>\n">>,
        <<"                    </tr> || R <- Rows]}\n">>,
        <<"                </tbody>\n">>,
        <<"            </table>\n">>,
        <<"        </div>\n">>,
        case Virtual of
            true -> <<>>;
            false ->
                <<"        <nav style=\"display:flex;gap:8px;align-items:center;margin-top:12px\">\n"
                  "            <button type=\"button\" style={Btn} disabled={Page =< 1} onClick={fun() -> Data := list_rows(Page - 1) end}>Prev</button>\n"
                  "            <span>Page {Page} of {Last}</span>\n"
                  "            <button type=\"button\" style={Btn} disabled={Page >= Last} onClick={fun() -> Data := list_rows(Page + 1) end}>Next</button>\n"
                  "        </nav>\n">>
        end,
        <<"    </main>.\n">>
    ]).

input(#{name := N, label := L, type := <<"bool">>}) ->
    [<<"                    <label style=\"display:flex;gap:6px;align-items:center\">\n">>,
     <<"                        <input type=\"checkbox\" checked={maps:get(<<\"">>, N, <<"\">>, Draft, false) =:= true orelse maps:get(<<\"">>, N, <<"\">>, Draft, 0) =:= 1}\n">>,
     <<"                               onChange={fun(E) -> Draft := maps:put(<<\"">>, N, <<"\">>, E.target.checked, Draft) end} /> ">>, L, <<"\n">>,
     <<"                    </label>\n">>];
input(#{name := N, label := L, type := T}) ->
    Type = case T of <<"int">> -> <<"number">>; <<"float">> -> <<"number">>; <<"email">> -> <<"email">>; _ -> <<"text">> end,
    Tag = case T of <<"text">> -> <<"textarea">>; _ -> <<"input">> end,
    TypeAttr = case Tag of <<"textarea">> -> <<>>; _ -> <<" type=\"", Type/binary, "\"">> end,
    [<<"                    <label style=\"display:grid;gap:4px\">">>, L, <<"\n">>,
     <<"                        <">>, Tag, TypeAttr, <<" value={Text(maps:get(<<\"">>, N, <<"\">>, Draft, <<\"\">>))}\n">>,
     <<"                               onInput={fun(E) -> Draft := maps:put(<<\"">>, N, <<"\">>, E.target.value, Draft) end} />\n">>,
     <<"                    </label>\n">>].

convert(<<"int">>, N) ->
    [<<"case Str(<<\"">>, N, <<"\">>) of <<\"\">> -> null; I when is_integer(I) -> I; B when is_binary(B) -> try binary_to_integer(B) catch _:_ -> lyn_rpc_error:validation(#{<<\"">>, N, <<"\">> => [<<\"Must be a whole number\">>]}) end; _ -> null end">>];
convert(<<"float">>, N) ->
    [<<"case Str(<<\"">>, N, <<"\">>) of <<\"\">> -> null; F when is_number(F) -> F; B when is_binary(B) -> try binary_to_float(B) catch _:_ -> try binary_to_integer(B) catch _:_ -> lyn_rpc_error:validation(#{<<\"">>, N, <<"\">> => [<<\"Must be a number\">>]}) end end; _ -> null end">>];
convert(<<"bool">>, N) ->
    [<<"case maps:get(<<\"">>, N, <<"\">>, V, false) of true -> 1; 1 -> 1; <<\"1\">> -> 1; <<\"true\">> -> 1; _ -> 0 end">>];
convert(_, N) ->
    [<<"Str(<<\"">>, N, <<"\">>)">>].

rel(#lyn_config{root = Root}, Path) ->
    P = unicode:characters_to_binary(Path),
    case string:prefix(P, <<Root/binary, "/">>) of nomatch -> P; R -> R end.

suffix(Bin, S) ->
    byte_size(Bin) >= byte_size(S) andalso binary:part(Bin, byte_size(Bin) - byte_size(S), byte_size(S)) =:= S.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).
