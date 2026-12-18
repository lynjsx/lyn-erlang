# JSON endpoints

```erlang
-module(tasks_api).

-route({get, "/api/tasks"}).
list_tasks() ->
    lyn_query:get(lyn_query:order_by(lyn_query:from(<<"tasks">>), <<"id">>, <<"DESC">>)).

-route({get, "/api/tasks/:id::int"}).
one_task(#{<<"id">> := Id}) ->
    case lyn_query:find(lyn_query:from(<<"tasks">>), Id) of
        undefined -> lyn_rpc_error:not_found(<<"No such task">>);
        Task -> Task
    end.

-route({post, "/api/tasks"}).
-auth(true).
-rate_limit({30, 60}).
create_task(Input) ->
    Clean = lyn_validation:validate_or_throw(Input, #{
        <<"title">> => <<"required|string|min:2|max:140">>
    }),
    Id = lyn_query:insert_get_id(lyn_query:from(<<"tasks">>), #{<<"title">> => maps:get(<<"title">>, Clean)}),
    #{<<"ok">> => true, <<"id">> => Id}.
```

`-route("/api/x").` is a GET. The function gets:

| Arguments | What |
|-----------|------|
| 0 | nothing |
| 1 | a map of query, form, JSON body and path parameters together (the request itself if all are empty) |
| 2 | the path parameters and the request (`#lyn_req{}` from `include/lyn.hrl`) |

A map or list is the JSON answer; `lyn_response:json/2`, `text/2` and `redirect/1` give you the status. `lyn_rpc_error:not_found/1`, `forbidden/1` and `unauthorized/1` end the function with 404, 403 and 401, failed validation with 422.

## Posts from a browser

POST, PUT, PATCH and DELETE need the visitor's CSRF token, or must come from this very site as the browser's own headers (`Sec-Fetch-Site`, `Origin`) say. Put the token in forms:

```erlang
-module(contact_page).

-page("/contact").
contact() ->
    <form method="post" action="/contact/send">
        {lyn_ui:csrf_input()}
        <input name="text" />
        <button type="submit">Send</button>
    </form>.

-route({post, "/contact/send"}).
send(#{<<"text">> := Text}) ->
    lyn_query:insert(lyn_query:from(<<"messages">>), #{<<"text">> => Text}),
    lyn_response:redirect(<<"/contact">>, 303).
```

A client with a Bearer token and no cookie needs no CSRF token.

## Validation rules

`required`, `nullable`, `string`, `integer`, `float`, `boolean`, `email`, `url`, `array`, `min:N`, `max:N`, `in:a,b`, `not_in:a,b`, `confirmed`, `unique:table,col`, `exists:table,col`, and as a list of terms `{between, A, B}` and `{regex, Pattern}`.

- `min`, `max` and `between` count the characters of a text and compare the value of a number. A form sends text: write `integer|max:99` for a number.
- The result holds only the fields that have rules. A rule that isn't there, such as `requird`, is an error.
