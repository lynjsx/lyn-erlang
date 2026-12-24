# Hot reloading

`lyne dev` watches the `.lyne` and `.lerl` files. After a change the browser gets the new components and keeps their state; a mistake shows in the page with its file, line and column, until it is mended.

It is for the browser on this computer. On a phone, or through a tunnel or proxy that passes on the visitor's address, load the page again yourself.

Off in production, and with `LYN_HOT=0`. After a change to `lyn.json`, `app/bootstrap.erl` or another module in `app/`, start the server again.
