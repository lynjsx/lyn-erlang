-module(lyn_model).

%% Active-record style Model layer with:
%%   - Table schema, fillable, hidden, casts, timestamps, soft deletes, dirty tracking
%%   - CRUD: all/1, find/2, where/3, create/2, update/3, delete/2, restore/2
%%   - Relations + Eager Loading (`with/3`): `has_many`, `belongs_to`, `has_one`, `belongs_to_many`

-export([
    define/1,
    all/1, all/2,
    find/2, find/3,
    where/3,
    create/2,
    save/2,
    update/3,
    delete/2,
    force_delete/2,
    restore/2,
    with/3,
    to_public/2,
    is_dirty/2,
    changed_fields/2
]).

define(Spec) when is_map(Spec) ->
    #{
        table => to_bin(maps:get(table, Spec)),
        primary_key => to_bin(maps:get(primary_key, Spec, <<"id">>)),
        %% The columns that create/2, update/3 and save/2 write. `all` for a model that never takes a form's data.
        fillable => case maps:get(fillable, Spec, undefined) of
            L when is_list(L) -> [to_bin(F) || F <- L];
            Other -> Other
        end,
        hidden => [to_bin(H) || H <- maps:get(hidden, Spec, [])],
        casts => maps:get(casts, Spec, #{}),
        timestamps => maps:get(timestamps, Spec, false),
        soft_deletes => maps:get(soft_deletes, Spec, false),
        relations => maps:get(relations, Spec, #{})
    }.

all(Model) -> all(Model, #{}).
all(#{table := Table, soft_deletes := Soft} = Model, Opts) ->
    Q0 = lyn_query:from(Table),
    Q1 = case Soft andalso (not maps:get(with_trashed, Opts, false)) of
        true -> lyn_query:where_null(Q0, <<"deleted_at">>);
        false -> Q0
    end,
    Q2 = case maps:get(order_by, Opts, undefined) of
        {Col, Dir} -> lyn_query:order_by(Q1, Col, Dir);
        undefined -> Q1
    end,
    Rows = [hydrate(Model, R) || R <- lyn_query:get(Q2)],
    case maps:get(with, Opts, []) of
        [] -> Rows;
        Rels -> with(Model, Rows, Rels)
    end.

find(Model, Id) -> find(Model, Id, #{}).
find(#{table := Table, primary_key := Pk, soft_deletes := Soft} = Model, Id, Opts) ->
    Q0 = lyn_query:where(lyn_query:from(Table), Pk, Id),
    Q1 = case Soft andalso (not maps:get(with_trashed, Opts, false)) of
        true -> lyn_query:where_null(Q0, <<"deleted_at">>);
        false -> Q0
    end,
    case lyn_query:first(Q1) of
        undefined -> undefined;
        Row ->
            H = hydrate(Model, Row),
            case maps:get(with, Opts, []) of
                [] -> H;
                Rels -> hd(with(Model, [H], Rels))
            end
    end.

where(#{table := Table, soft_deletes := Soft} = Model, Col, Val) ->
    Q0 = lyn_query:where(lyn_query:from(Table), Col, Val),
    Q1 = case Soft of true -> lyn_query:where_null(Q0, <<"deleted_at">>); false -> Q0 end,
    [hydrate(Model, R) || R <- lyn_query:get(Q1)].

create(#{table := Table, timestamps := Ts} = Model, Data0) ->
    Data1 = filter_fillable(Model, Data0),
    Now = iso_now(),
    Data2 = case Ts of
        true -> Data1#{<<"created_at">> => maps:get(<<"created_at">>, Data1, Now), <<"updated_at">> => Now};
        false -> Data1
    end,
    Id = lyn_query:insert_get_id(lyn_query:from(Table), Data2),
    find(Model, Id).

save(#{primary_key := Pk} = Model, Record) when is_map(Record) ->
    case maps:find(Pk, Record) of
        {ok, Id} when Id =/= undefined ->
            Dirty = changed_fields(Model, Record),
            case maps:size(Dirty) of
                0 -> Record;
                _ -> update(Model, Id, Dirty)
            end;
        _ ->
            create(Model, Record)
    end.

update(#{table := Table, primary_key := Pk, timestamps := Ts} = Model, Id, Data0) ->
    Data1 = filter_fillable(Model, Data0),
    Data2 = case Ts of
        true -> Data1#{<<"updated_at">> => iso_now()};
        false -> Data1
    end,
    _ = lyn_query:update(lyn_query:where(lyn_query:from(Table), Pk, Id), Data2),
    find(Model, Id).

delete(#{table := Table, primary_key := Pk, soft_deletes := true}, Id) ->
    lyn_query:update(lyn_query:where(lyn_query:from(Table), Pk, Id), #{<<"deleted_at">> => iso_now()});
delete(#{table := Table, primary_key := Pk}, Id) ->
    lyn_query:delete(lyn_query:where(lyn_query:from(Table), Pk, Id)).

force_delete(#{table := Table, primary_key := Pk}, Id) ->
    lyn_query:delete(lyn_query:where(lyn_query:from(Table), Pk, Id)).

restore(#{table := Table, primary_key := Pk} = Model, Id) ->
    _ = lyn_query:update(lyn_query:where(lyn_query:from(Table), Pk, Id), #{<<"deleted_at">> => undefined}),
    find(Model, Id).

%% Eager-loading relations (prevents N+1 queries!)
with(_Model, [], _Rels) -> [];
with(Model, Rows, Rels) when is_list(Rels) ->
    lists:foldl(fun(Rel, Acc) -> load_relation(Model, Acc, to_bin(Rel)) end, Rows, Rels);
with(Model, Rows, Rel) ->
    with(Model, Rows, [Rel]).

load_relation(#{relations := Rels, primary_key := Pk}, Rows, RelName) ->
    RelKey = try binary_to_existing_atom(RelName, utf8) catch _:_ -> RelName end,
    Spec = maps:get(RelName, Rels, maps:get(RelKey, Rels, undefined)),
    case Spec of
        undefined ->
            Rows;
        {has_many, TargetModel, ForeignKey} ->
            Fk = to_bin(ForeignKey),
            Ids = lists:usort([maps:get(Pk, R) || R <- Rows, maps:get(Pk, R, undefined) =/= undefined]),
            Children = lyn_query:get(lyn_query:where_in(kept(TargetModel), Fk, Ids)),
            Grouped = group_by_key([hydrate(TargetModel, C) || C <- Children], Fk),
            [R#{RelName => maps:get(maps:get(Pk, R), Grouped, [])} || R <- Rows];
        {has_one, TargetModel, ForeignKey} ->
            Fk = to_bin(ForeignKey),
            Ids = lists:usort([maps:get(Pk, R) || R <- Rows, maps:get(Pk, R, undefined) =/= undefined]),
            Children = lyn_query:get(lyn_query:where_in(kept(TargetModel), Fk, Ids)),
            Grouped = group_by_key([hydrate(TargetModel, C) || C <- Children], Fk),
            [R#{RelName => case maps:get(maps:get(Pk, R), Grouped, []) of [H | _] -> H; [] -> undefined end} || R <- Rows];
        {belongs_to, TargetModel, ForeignKey} ->
            Fk = to_bin(ForeignKey),
            TPk = maps:get(primary_key, TargetModel, <<"id">>),
            Ids = lists:usort([maps:get(Fk, R) || R <- Rows, maps:get(Fk, R, undefined) =/= undefined]),
            Parents = lyn_query:get(lyn_query:where_in(kept(TargetModel), TPk, Ids)),
            ById = maps:from_list([{maps:get(TPk, P), hydrate(TargetModel, P)} || P <- Parents]),
            [R#{RelName => maps:get(maps:get(Fk, R, undefined), ById, undefined)} || R <- Rows];
        {belongs_to_many, TargetModel, PivotTable, LocalFk, TargetFk} ->
            LFk = to_bin(LocalFk),
            TFk = to_bin(TargetFk),
            TPk = maps:get(primary_key, TargetModel, <<"id">>),
            Ids = lists:usort([maps:get(Pk, R) || R <- Rows, maps:get(Pk, R, undefined) =/= undefined]),
            Pivots = lyn_query:get(lyn_query:where_in(lyn_query:from(PivotTable), LFk, Ids)),
            TIds = lists:usort([maps:get(TFk, P) || P <- Pivots]),
            Targets = lyn_query:get(lyn_query:where_in(kept(TargetModel), TPk, TIds)),
            TById = maps:from_list([{maps:get(TPk, T), hydrate(TargetModel, T)} || T <- Targets]),
            ByParent = lists:foldl(
                fun(P, Acc) ->
                    LId = maps:get(LFk, P),
                    TId = maps:get(TFk, P),
                    case maps:find(TId, TById) of
                        {ok, TRec} -> Acc#{LId => maps:get(LId, Acc, []) ++ [TRec]};
                        error -> Acc
                    end
                end,
                #{},
                Pivots
            ),
            [R#{RelName => maps:get(maps:get(Pk, R), ByParent, [])} || R <- Rows]
    end.

%% A related model's rows without those in its trash, as all/1 and where/3 read them
kept(#{table := Table, soft_deletes := true}) -> lyn_query:where_null(lyn_query:from(Table), <<"deleted_at">>);
kept(#{table := Table}) -> lyn_query:from(Table).

to_public(#{hidden := Hidden}, Record) when is_map(Record) ->
    M0 = maps:remove(<<"__original">>, Record),
    lists:foldl(fun(H, M) -> maps:remove(H, M) end, M0, Hidden).

is_dirty(Model, Record) ->
    maps:size(changed_fields(Model, Record)) > 0.

changed_fields(_Model, Record) when is_map(Record) ->
    Orig = maps:get(<<"__original">>, Record, #{}),
    maps:fold(
        fun(<<"__original">>, _, Acc) -> Acc;
           (K, V, Acc) ->
                case maps:find(K, Orig) of
                    {ok, V} -> Acc;
                    _ -> Acc#{K => V}
                end
        end,
        #{},
        Record
    ).

hydrate(#{casts := Casts}, Row) ->
    CastRow = maps:fold(
        fun(K0, Type, Acc) ->
            K = to_bin(K0),
            case maps:find(K, Acc) of
                {ok, V} -> Acc#{K => cast_val(V, Type)};
                error -> Acc
            end
        end,
        Row,
        Casts
    ),
    CastRow#{<<"__original">> => CastRow}.

cast_val(undefined, _) -> undefined;
cast_val(V, boolean) -> V =:= 1 orelse V =:= true orelse V =:= <<"1">> orelse V =:= <<"true">>;
cast_val(V, integer) when is_integer(V) -> V;
cast_val(V, integer) when is_binary(V) -> try binary_to_integer(V) catch _:_ -> 0 end;
cast_val(V, json) when is_binary(V) -> case lyn_json:decode_safe(V) of {ok, D} -> D; _ -> undefined end;
cast_val(V, _) -> V.

filter_fillable(#{fillable := undefined, table := Table}, _Data) ->
    error({model_needs_fillable, Table});
filter_fillable(#{fillable := all}, Data) ->
    maps:fold(fun(K, V, Acc) -> Acc#{to_bin(K) => V} end, #{}, maps:remove(<<"__original">>, Data));
filter_fillable(#{fillable := Fillable}, Data) ->
    maps:fold(
        fun(K0, V, Acc) ->
            K = to_bin(K0),
            case lists:member(K, Fillable) of
                true -> Acc#{K => V};
                false -> Acc
            end
        end,
        #{},
        Data
    ).

group_by_key(List, Key) ->
    lists:foldl(
        fun(Item, Acc) ->
            K = maps:get(Key, Item, undefined),
            Acc#{K => maps:get(K, Acc, []) ++ [Item]}
        end,
        #{},
        List
    ).

iso_now() ->
    {{Y, Mo, D}, {H, Mi, S}} = calendar:universal_time(),
    iolist_to_binary(io_lib:format("~4..0B-~2..0B-~2..0BT~2..0B:~2..0B:~2..0BZ", [Y, Mo, D, H, Mi, S])).

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
