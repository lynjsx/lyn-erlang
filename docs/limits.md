# Limits

- **Databases**: SQLite. Others only through modules of your own.
- **Erlang in the browser** is the language without processes, ports, ETS and binary patterns beyond whole text; `check` names what it can't do. What needs the server goes into an `-rpc` function.
- **Atoms** other than `true`, `false` and `undefined` are text in the browser, tuples are lists: send binaries and maps between server and browser.
- **Characters**: use `<<"text">>`. In `.lyne` files it is UTF-8, so `<<"7 °C">>` needs no `/utf8`; in `.erl` files it does, as always. A list of numbers that all are printable characters (`"abc"`, or `lists:map(...)` that gives `[65, 66]`) is text between tags, as elsewhere in Erlang. Numbers written between tags, `{[65, 66]}` and comprehensions stay numbers.
- **Maps** between tags print differently on the server and in the browser; take their values out.
- **Numbers**: integers past 9007199254740991 lose digits in the browser. Send them as text: `lyn_json:exact(Rows)` does it for rows, and SQLite finds a row by such a text.
- **Connections**: one request per connection. A proxy in front keeps them open for browsers.
- **Memory**: the cache in memory, rate limits and live events belong to one server.
