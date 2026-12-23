# Database

SQLite through a small C program of Lyn's own (`priv/lyn_sqlite_port`), with WAL, foreign keys, nested transactions and real bound values.

## SQL

```erlang
{ok, _} = lyn_db:connect(<<"database/app.sqlite">>),
Rows = lyn_db:query(<<"SELECT * FROM users WHERE active = ?">>, [1]),
One = lyn_db:query_one(<<"SELECT * FROM users WHERE id = ?">>, [7]),  %% undefined if there is none
lyn_db:transaction(fun() ->
    Id = lyn_db:insert_get_id(<<"INSERT INTO orders (total) VALUES (?)">>, [2500]),
    lyn_db:after_commit(fun() -> lyn_live:publish(<<"orders">>, #{<<"id">> => Id}) end)
end),
{Rows, One}.
```

- One statement at a time: a second one in the same text is an error. `lyn_db:exec_raw/1` runs a script of several, for text of your own.
- As many values as `?` in the statement: one more or less is an error.
- An error in a transaction takes back all of it and is what the caller gets. One transaction in another is a part of it: only that part is taken back. A lost connection to the database ends the transaction too: nothing of it is kept. After a `BEGIN` in SQL every statement is then an error until your `ROLLBACK`.
- `lyn_db:after_commit/1` runs its function when the innermost open transaction is done, `after_commit/2` that of the connection it names, and at once without one. What was taken back runs none.
- Use `lyn_db:transaction/1`, not `BEGIN` in SQL. A transaction that a request, job, task or statement of Studio's SQL Runner begins in SQL and never ends is taken back at its end, and that is an error of the job, task or statement (for a request: in the log). Until then nobody else can use the database.
- Another file in the database's place, such as a backup that you moved there, is opened by the next statement; the server needn't be started again. Move `app.sqlite-wal` and `app.sqlite-shm` away with the old file.

## Several databases

```erlang
{ok, _} = lyn_db:connect(reports, <<"database/reports.sqlite">>),
Totals = lyn_db:query(reports, <<"SELECT * FROM totals WHERE year = ?">>, [2026]),
Totals.
```

A name that was never connected, or that is closed, is an error (`No connection is called "reports": connect it first`), not the default database. Every process of the app may use a connection, also after the one that opened it is gone. [Studio](studio.md) shows them all.

## Query builder

```erlang
Q = lyn_query:from(<<"tasks">>),
Q1 = lyn_query:order_by(lyn_query:where(Q, <<"status">>, <<"open">>), <<"priority">>, <<"DESC">>),
#{<<"data">> := _, <<"total">> := _} = lyn_query:paginate(Q1, 1, 20),
Totals = lyn_query:get(lyn_query:group_by(
    lyn_query:select(Q, [<<"status">>, lyn_query:raw(<<"COUNT(*) AS n">>)]), <<"status">>)),
Totals.
```

Column and table names are plain names (`price`, `items.price`, `*`), so they may come from a request; anything else is an error. SQL of your own goes through `lyn_query:raw/1`: never put text from a request in it.

Also: `distinct`, `or_where`, `where_in`, `where_null`, `where_not_null`, `where_group`, `join`, `left_join`, `having`, `limit`, `offset`, `first`, `find`, `count`, `sum`, `avg`, `min`, `max`, `pluck`, `exists`, `insert`, `insert_get_id`, `upsert`, `update`, `delete`.

`update` and `delete` change every row that the `where` conditions match. After `limit`, `offset`, `join`, `group_by` or `having` they are an error and change nothing: pick the ids first (`Ids = lyn_query:pluck(Q, <<"id">>)`), then `where_in` with `<<"id">>` and `Ids`.

## Migrations

`lyne make:migration create_posts` writes an SQL file with an `-- up` and a `-- down` part. `lyne migrate`, `migrate:rollback` and `migrate:status` work with them. Tables can also be described in Erlang:

```erlang
lyn_schema:create_table(<<"posts">>, fun(T0) ->
    T1 = lyn_schema:id(T0),
    T2 = lyn_schema:string(T1, <<"title">>),
    T3 = lyn_schema:integer(T2, <<"user_id">>),
    T4 = lyn_schema:foreign_key(T3, <<"user_id">>, <<"users">>, <<"id">>),
    lyn_schema:timestamps(lyn_schema:soft_deletes(T4))
end).
```

## Models

```erlang
Post = lyn_model:define(#{
    table => <<"posts">>,
    fillable => [<<"title">>, <<"user_id">>],
    soft_deletes => true,
    timestamps => true
}),
User = lyn_model:define(#{
    table => <<"users">>,
    fillable => [<<"name">>],
    hidden => [<<"password_hash">>],
    relations => #{<<"posts">> => {has_many, Post, <<"user_id">>}}
}),
_ = lyn_model:create(Post, #{<<"title">> => <<"Hello">>, <<"user_id">> => 1}),
lyn_model:all(User, #{with => [<<"posts">>]}).
```

`fillable` lists the columns that `create/2`, `update/3` and `save/2` write; a model without it can't write. Leave out what a form must not set. `fillable => all` is for models that never take a visitor's data. `to_public/2` leaves out the `hidden` columns.
