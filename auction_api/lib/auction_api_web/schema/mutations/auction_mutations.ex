defmodule AuctionApiWeb.Schema.Mutations.AuctionMutations do
  use Absinthe.Schema.Notation

  alias AuctionApiWeb.Schema.Resolvers.AuctionResolver

  object :auction_mutations do
    field :create_auction, :auction_state do
      arg(:item_name, non_null(:string))
      resolve(&AuctionResolver.create_auction/3)
    end

    field :place_bid, :bid_event do
      resolve(&AuctionResolver.place_bid/3)
    end
  end
end
