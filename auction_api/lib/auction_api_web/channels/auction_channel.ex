defmodule AuctionApiWeb.AuctionChannel do
  use Phoenix.Channel

  alias AuctionApi.Auctions

  @impl true
  def join("auction:lobby", _params, socket) do
    # Subscribe to a separate topic for GenServer events (auction close).
    # Can't reuse "auction:lobby" — broadcast!/3 already uses it internally,
    # which would cause duplicate Phoenix.Socket.Broadcast messages.
    Phoenix.PubSub.subscribe(AuctionApi.PubSub, "auction:events")
    send(self(), :after_join)
    {:ok, socket}
  end

  @impl true
  def handle_info(:after_join, socket) do
    case Auctions.get_current_auction() do
      {:ok, %AuctionApi.Auction.Server{} = state} ->
        push(socket, "auction_state", serialize_state(state))

      {:ok, %AuctionApi.Auctions.Auction{} = auction} ->
        push(socket, "auction_state", serialize_db_auction(auction))

      {:error, :not_found} ->
        push(socket, "auction_state", %{status: "no_active_auction"})
    end

    {:noreply, socket}
  end

  @impl true
  def handle_info({:auction_closed, payload}, socket) do
    push(socket, "auction_closed", %{
      winner_id: payload.winner_id,
      winning_bid: payload.winning_bid,
      item_name: payload.item_name
    })

    {:noreply, socket}
  end

  @impl true
  def handle_in("create_auction", %{"item_name" => item_name}, socket) do
    case Auctions.start_auction(socket.assigns.user_id, item_name) do
      {:ok, state} ->
        broadcast!(socket, "auction_started", serialize_state(state))
        {:reply, {:ok, %{message: "Auction started", id: state.id}}, socket}

      {:error, :already_running} ->
        {:reply, {:error, %{reason: "An auction is already running"}}, socket}

      {:error, reason} ->
        {:reply, {:error, %{reason: to_string(reason)}}, socket}
    end
  end

  @impl true
  def handle_in("place_bid", _params, socket) do
    case Auctions.place_bid(socket.assigns.user_id) do
      {:ok, bid} ->
        broadcast!(socket, "new_bid", %{amount: bid.amount, bidder_id: bid.bidder_id})
        {:reply, {:ok, %{message: "Bid placed", amount: bid.amount}}, socket}

      {:error, reason} ->
        {:reply, {:error, %{reason: to_string(reason)}}, socket}
    end
  end

  # --- Serialization helpers ---

  defp serialize_state(%AuctionApi.Auction.Server{} = state) do
    %{
      id: state.id,
      item_name: state.item_name,
      auctioneer_id: state.auctioneer_id,
      current_bid: state.current_bid,
      current_bidder_id: state.current_bidder_id,
      closes_at: DateTime.to_iso8601(state.closes_at),
      status: to_string(state.status)
    }
  end

  defp serialize_db_auction(%AuctionApi.Auctions.Auction{} = auction) do
    %{
      id: auction.id,
      item_name: auction.item_name,
      auctioneer_id: auction.auctioneer_id,
      current_bid: highest_bid_amount(auction),
      current_bidder_id: highest_bidder_id(auction),
      closes_at: DateTime.to_iso8601(auction.closes_at),
      status: "closed"
    }
  end

  defp highest_bid_amount(%{bids: [bid | _]}), do: bid.amount
  defp highest_bid_amount(_), do: 0

  defp highest_bidder_id(%{bids: [bid | _]}), do: bid.user_id
  defp highest_bidder_id(_), do: nil
end
