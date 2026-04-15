defmodule AuctionApiWeb.Schema.Subscriptions.AuctionSubscriptions do
  use Absinthe.Schema.Notation

  object :auction_subscriptions do
    field :auction_started, :auction_state do
      config(fn _, _ -> {:ok, topic: "auction_events", context_id: "global"} end)
      trigger(:create_auction, topic: fn _ -> "auction_events" end)
    end

    field :bid_placed, :bid_event do
      config(fn _, _ -> {:ok, topic: "auction_events", context_id: "global"} end)
      trigger(:place_bid, topic: fn _ -> "auction_events" end)
    end

    field :auction_closed, :auction_result do
      config(fn _, _ -> {:ok, topic: "auction_events", context_id: "global"} end)
    end
  end
end
