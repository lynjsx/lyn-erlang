# Microservices

```erlang
-module(billing).

-service(<<"billing">>).
-auth(true).
charge_invoice(InvoiceId) ->
    #{<<"paid">> => true, <<"invoice_id">> => InvoiceId}.
```

Without more settings the function runs where it is called. With an address for `billing`, calls through `/_lyn/rpc`, routes and `lyn_service:call/4` go there:

```erlang
lyn_service:register(<<"billing">>, <<"http://10.0.0.7:9001">>),
case lyn_service:call(<<"billing">>, <<"billing:charge_invoice">>, [42], lyn_auth:user()) of
    {ok, #{<<"paid">> := Paid}} -> Paid;
    {error, _Status, Message, _Errors} -> error(Message)
end.
```

`lyne services:start` starts every service of `"services"` in `lyn.json` on this computer: `{"services": {"billing": {"port": 9001}}}`. The `port` is for that command only. For an app that runs beside it (`lyne serve`) to send its calls there, name the address too: `{"services": {"billing": {"port": 9001, "url": "http://127.0.0.1:9001"}}}`. Without it the function runs in the app itself. A service whose `url` is on another computer isn't started here.

## Who may call

Give all services the same `LYN_SERVICE_SECRET` of 32 characters or more. Without one, production neither sends nor accepts calls between services.

- The signature covers the time, a number used once, the service it is for, the path, the user and the body. It holds for 60 seconds, once, at that service.
- It opens functions marked `-service` with that name, nothing else. The guards on them run with the user that came along.
- The number used once is kept in the memory of the process that gets the call: behind a load balancer, the same request could be accepted once per server within the 60 seconds.
