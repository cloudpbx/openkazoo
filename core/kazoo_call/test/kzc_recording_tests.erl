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

add_hold_gap_test_() ->
    [?_assertEqual([{4000, 3000}], kzc_recording:add_hold_gap(5000, 8000, 1000, []))
    ,?_assertEqual([{4000, 3000}, {11000, 2000}]
                  ,kzc_recording:add_hold_gap(15000, 17000, 1000, [{4000, 3000}])
                  )
    ,?_assertEqual([{0, 2000}], kzc_recording:add_hold_gap(1000, 3000, 1000, []))
    ,?_assertEqual([], kzc_recording:add_hold_gap(5000, 5000, 1000, []))
    ,?_assertEqual([], kzc_recording:add_hold_gap(6000, 5000, 1000, []))
    ].

hold_gaps_json_test_() ->
    [?_assertEqual('undefined', kzc_recording:hold_gaps_json([]))
    ,?_assertEqual([kz_json:from_list([{<<"offset_ms">>, 4000}, {<<"duration_ms">>, 3000}])]
                  ,kzc_recording:hold_gaps_json([{4000, 3000}])
                  )
    ].
