-module(konami_record_call_tests).

-include_lib("eunit/include/eunit.hrl").

media_name_test_() ->
    Encoded = fun(Root) -> <<"/tmp/", (kz_amqp_util:encode(Root))/binary, ".mp3">> end,
    [?_assertEqual(<<"/tmp/", Root/binary, ".mp3">>, konami_record_call:media_name(Encoded(Root)))
     || Root <- [<<"3de5a9eefa8ec9ff9583df59b669c373">>
                ,<<"call.recording">>
                ,<<"call recording+1">>
                ,<<"50%_off">>
                ]
    ].
