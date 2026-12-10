-module(kzc_recording_tests).

-include_lib("eunit/include/eunit.hrl").

leg_to_follow_test_() ->
    [?_assertEqual(<<"b">>, kzc_recording:leg_to_follow(<<"b">>, <<"c">>, [<<"a">>]))
    ,?_assertEqual(<<"c">>, kzc_recording:leg_to_follow('undefined', <<"c">>, [<<"a">>]))
    ,?_assertEqual(<<"c">>, kzc_recording:leg_to_follow(<<>>, <<"c">>, [<<"a">>]))
    ,?_assertEqual('undefined', kzc_recording:leg_to_follow('undefined', 'undefined', [<<"a">>]))
    ,?_assertEqual('undefined', kzc_recording:leg_to_follow(<<>>, <<>>, [<<"a">>]))
    ,?_assertEqual('undefined', kzc_recording:leg_to_follow(<<"a">>, <<"c">>, [<<"a">>]))
    ,?_assertEqual('undefined', kzc_recording:leg_to_follow('undefined', <<"a">>, [<<"b">>, <<"a">>]))
    ].

file_gaps_test_() ->
    [?_assertEqual([{4000, 3000}], kzc_recording:file_gaps([{5000, 8000}], 20000, 1000, 16000))
    ,?_assertEqual([{4000, 3000}, {11000, 2000}]
                  ,kzc_recording:file_gaps([{15000, 17000}, {5000, 8000}], 20000, 1000, 14000)
                  )
    ,?_assertEqual([{16000, 3000}], kzc_recording:file_gaps([{17000, 20000}], 20000, 1000, 16000))
    ,?_assertEqual([{0, 2000}], kzc_recording:file_gaps([{1000, 3000}], 20000, 1000, 17000))
    ,?_assertEqual([{4000, 3000}], kzc_recording:file_gaps([{5000, 8000}], 20000, -5000, 16000))
    ,?_assertEqual([], kzc_recording:file_gaps([{5000, 8000}], 20000, 1000, 19000))
    ,?_assertEqual([{3500, 3000}], kzc_recording:file_gaps([{5000, 8000}], 20000, 1000, 15500))
    ,?_assertEqual([], kzc_recording:file_gaps([], 20000, 1000, 16000))
    ,?_assertEqual([], kzc_recording:file_gaps([{5000, 8000}], 20000, 1000, 'undefined'))
    ,?_assertEqual([], kzc_recording:file_gaps([{5000, 8000}], 20000, 'undefined', 16000))
    ].

hold_gaps_json_test_() ->
    [?_assertEqual('undefined', kzc_recording:hold_gaps_json([]))
    ,?_assertEqual([kz_json:from_list([{<<"offset_ms">>, 4000}, {<<"duration_ms">>, 3000}])]
                  ,kzc_recording:hold_gaps_json([{4000, 3000}])
                  )
    ].
