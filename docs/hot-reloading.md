# Hot reloading

`lyne dev` watches the `.lyne` files. After a change the browser gets the new components and keeps their state; a mistake shows in the page with its file, line and column, until it is mended.

Off in production, and with `LYN_HOT=0`. After a change to `lyn.json`, `app/bootstrap.erl` or another module in `app/`, start the server again.
