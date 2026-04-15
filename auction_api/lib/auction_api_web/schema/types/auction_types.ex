defmodule AuctionApiWeb.Schema.Types.AuctionTypes do
  use Absinthe.Schema.Notation

  object :auction_state do
    field :id, non_null(:id)
    field :item_name, non_null(:string)
    field :auctioneer_id, non_null(:id)
    field :current_bid, non_null(:integer)
    field :current_bidder_id, :id
    field :closes_at, non_null(:string)
    field :status, non_null(:string)
  end

  object :bid_event do
    field :amount, non_null(:integer)
    field :bidder_id, non_null(:id)
  end

  object :auction_result do
    field :winner_id, :id
    field :winning_bid, non_null(:integer)
    field :item_name, non_null(:string)
  end
end
