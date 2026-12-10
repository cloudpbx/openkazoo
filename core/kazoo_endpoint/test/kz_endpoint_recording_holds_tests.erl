-module(kz_endpoint_recording_holds_tests).

-include_lib("eunit/include/eunit.hrl").

-define(STATE, #{media => <<"m.mp3">>, started_at => 1000, hold_since => 'undefined', holds => []}).

holds(Events) ->
    lists:foldl(fun(Event, State) ->
                        {'noreply', State1} = kz_endpoint_recording_holds:handle_cast(Event, State),
                        State1
                end
               ,?STATE
               ,Events
               ).

holds_test_() ->
    [?_assertMatch(#{holds := [{5000, 8000}], hold_since := 'undefined'}
                  ,holds([{'hold', 5000}, {'unhold', 8000}])
                  )
    ,?_assertMatch(#{holds := [{15000, 17000}, {5000, 8000}]}
                  ,holds([{'hold', 5000}, {'unhold', 8000}, {'hold', 15000}, {'unhold', 17000}])
                  )
    ,?_assertMatch(#{holds := [{5000, 8000}]}
                  ,holds([{'hold', 5000}, {'hold', 6000}, {'unhold', 8000}])
                  )
    ,?_assertMatch(#{holds := [], hold_since := 'undefined'}
                  ,holds([{'unhold', 8000}])
                  )
    ,?_assertMatch(#{holds := [], hold_since := 12000}
                  ,holds([{'hold', 12000}])
                  )
    ].
