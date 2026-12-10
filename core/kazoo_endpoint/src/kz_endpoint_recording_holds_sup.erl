%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2010-2020, 2600Hz
%%% @doc Supervises the hold trackers of endpoint recordings.
%%% @end
%%%-----------------------------------------------------------------------------
-module(kz_endpoint_recording_holds_sup).

-behaviour(supervisor).

-export([start_link/0
        ,start_tracking/2
        ]).

-export([init/1]).

-include("kazoo_endpoint.hrl").

-define(SERVER, ?MODULE).

-define(CHILDREN, [?WORKER_TYPE('kz_endpoint_recording_holds', 'temporary')]).

-spec start_link() -> kz_types:startlink_ret().
start_link() ->
    supervisor:start_link({'local', ?SERVER}, ?MODULE, []).

-spec start_tracking(kz_term:ne_binary(), kz_term:ne_binary()) -> kz_types:sup_startchild_ret().
start_tracking(CallId, MediaName) ->
    supervisor:start_child(?SERVER, [CallId, MediaName]).

-spec init(any()) -> kz_types:sup_init_ret().
init([]) ->
    {'ok', {{'simple_one_for_one', 0, 1}, ?CHILDREN}}.
