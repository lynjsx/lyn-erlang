# Uploads and storage

```erlang
-module(avatars).

-route({post, "/avatar"}).
-auth(true).
save_avatar(_Params, Req) ->
    case lyn_request:upload(Req, <<"picture">>) of
        undefined -> lyn_response:json(#{<<"error">> => <<"Choose a file">>}, 422);
        Upload ->
            case lyn_uploaded_file:validate(Upload, #{
                max_bytes => 5 * 1024 * 1024,
                extensions => [<<"png">>, <<"jpg">>],
                mimes => [<<"image/png">>, <<"image/jpeg">>]
            }) of
                ok ->
                    {ok, Key} = lyn_storage:put_upload(<<"avatars">>, Upload),
                    #{<<"url">> => lyn_storage:signed_url(Key, 3600)};
                {error, Why} -> lyn_response:json(#{<<"error">> => Why}, 422)
            end
    end.
```

`lyn_request:upload/2` gives the file of a form field (`multipart/form-data`).

`mimes` are checked against what the browser says and against the first bytes of the file (PNG, JPEG, GIF, WebP, PDF, ZIP, GZIP). A type that Lyn doesn't know by its bytes passes on the browser's word: allow few.

A signed link works for as long as you say, for anybody who has it. Pictures are shown; anything else is a download, and no script in it runs.

Files are in `storage/` (`"storageDir"`). For S3, Cloudflare R2 or MinIO:

```json
{"storage": {"driver": "s3", "endpoint": "https://s3.eu-central-1.amazonaws.com", "bucket": "shop",
             "region": "eu-central-1", "access_key": "...", "secret_key": "..."}}
```
