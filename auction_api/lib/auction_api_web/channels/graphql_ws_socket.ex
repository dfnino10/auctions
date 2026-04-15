defmodule AuctionApiWeb.GraphqlWsSocket do
  use Absinthe.GraphqlWS.Socket, schema: AuctionApiWeb.Schema

  @impl true
  def handle_init(%{"user_id" => user_id}, socket) do
    socket = Absinthe.GraphqlWS.Util.assign_context(socket, user_id: user_id)
    {:ok, %{}, socket}
  end

  def handle_init(_payload, socket) do
    {:error, %{message: "user_id required"}, socket}
  end
end
