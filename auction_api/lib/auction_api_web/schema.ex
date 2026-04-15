defmodule AuctionApiWeb.Schema do
  use Absinthe.Schema

  alias AuctionApiWeb.Schema.Resolvers.AuctionResolver

  import_types(AuctionApiWeb.Schema.Types.UserTypes)
  import_types(AuctionApiWeb.Schema.Types.AuctionTypes)
  import_types(AuctionApiWeb.Schema.Mutations.UserMutations)
  import_types(AuctionApiWeb.Schema.Mutations.AuctionMutations)
  import_types(AuctionApiWeb.Schema.Subscriptions.AuctionSubscriptions)

  query do
    field :health, :string do
      resolve(fn _, _ -> {:ok, "ok"} end)
    end

    field :current_auction, :auction_state do
      resolve(&AuctionResolver.current_auction/3)
    end
  end

  mutation do
    import_fields(:user_mutations)
    import_fields(:auction_mutations)
  end

  subscription do
    import_fields(:auction_subscriptions)
  end
end
