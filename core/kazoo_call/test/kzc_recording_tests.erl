%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2010-2022, 2600Hz
%%% @doc
%%% @end
%%%-----------------------------------------------------------------------------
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
