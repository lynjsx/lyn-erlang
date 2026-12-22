# Inside Cowboy or Elli

`lyn_cowboy` puts a Lyn app into an existing server. Add Cowboy or Elli to your own project; Lyn doesn't bring them.

```erlang
Project = lyn_project:load(<<"/path/to/app">>),
Dispatch = cowboy_router:compile([{'_', [
    {"/existing-api", my_api_handler, []},
    {"/[...]", lyn_cowboy, #{project => Project}}
]}]),
{ok, _} = cowboy:start_clear(http, [{port, 8080}], #{env => #{dispatch => Dispatch}}).
```

In an Elli handler: `handle(Req, Project) -> lyn_cowboy:handle_elli(Req, Project).`

Then the host server's limits hold for connections and headers instead of [Lyn's](security.md), and bodies end at 16 MB. There is no event stream at `/_lyn/live`; pages don't need it. An adapter of your own gives `lyn_request:new/1` the address that connected as `remote_ip`, never one from a header: without it, or from another computer, [Studio](studio.md#who-can-open-it) stays shut. It passes on every header, also one that was sent twice.

The adapter is tested with stand-ins for both servers, not with the real ones.
