# Hot reloading

`lyne dev` watches the `.lyne` files. After a change the browser gets the new components and keeps their state; a mistake shows in the page with its file, line and column, until it is mended.

Off in production, and with `LYN_HOT=0`. It is for this computer only: on a phone, or through a tunnel, load the page again yourself ([who can open it](studio.md#who-can-open-it)). After a change to `lyn.json`, `bootstrap.erl` or a module in `lib/`, start the server again.
