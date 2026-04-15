defmodule AuctionApiWeb.Schema.Mutations.UserMutations do
  use Absinthe.Schema.Notation

  alias AuctionApiWeb.Schema.Resolvers.UserResolver

  object :user_mutations do
    field :create_user, :user do
      arg(:name, non_null(:string))
      resolve(&UserResolver.create_user/3)
    end
  end
end
