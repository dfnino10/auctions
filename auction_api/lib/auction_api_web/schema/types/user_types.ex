defmodule AuctionApiWeb.Schema.Types.UserTypes do
  use Absinthe.Schema.Notation

  object :user do
    field :id, non_null(:id)
    field :name, non_null(:string)
  end
end
