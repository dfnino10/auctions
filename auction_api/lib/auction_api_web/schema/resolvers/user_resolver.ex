defmodule AuctionApiWeb.Schema.Resolvers.UserResolver do
  alias AuctionApi.Accounts

  def create_user(_parent, %{name: name}, _resolution) do
    case Accounts.create_user(%{name: name}) do
      {:ok, user} ->
        {:ok, user}

      {:error, _changeset} ->
        {:error, "Error creating user"}
    end
  end
end
