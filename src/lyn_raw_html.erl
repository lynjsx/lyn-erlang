-module(lyn_raw_html).

-include("lyn.hrl").

-export([new/1, to_binary/1, is_raw/1]).

new(#lyn_raw{} = R) -> R;
new(Bin) when is_binary(Bin) -> #lyn_raw{html = Bin};
new(IoList) when is_list(IoList) -> #lyn_raw{html = iolist_to_binary(IoList)};
new(undefined) -> #lyn_raw{html = <<>>};
new(Other) -> #lyn_raw{html = iolist_to_binary(io_lib:format("~p", [Other]))}.

to_binary(#lyn_raw{html = H}) -> H;
to_binary(Bin) when is_binary(Bin) -> Bin.

is_raw(#lyn_raw{}) -> true;
is_raw(_) -> false.
