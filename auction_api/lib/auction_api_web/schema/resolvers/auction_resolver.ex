defmodule AuctionApiWeb.Schema.Resolvers.AuctionResolver do
  alias AuctionApi.Auctions

  def current_auction(_parent, _args, _resolution) do
    case Auctions.get_current_auction() do
      {:ok, %AuctionApi.Auction.Server{} = state} ->
        {:ok, serialize_state(state)}

      {:ok, %AuctionApi.Auctions.Auction{} = auction} ->
        {:ok, serialize_db_auction(auction)}

      {:error, :not_found} ->
        {:ok, nil}
    end
  end

  def create_auction(_parent, %{item_name: item_name}, %{context: %{user_id: user_id}}) do
    case Auctions.start_auction(user_id, item_name) do
      {:ok, %AuctionApi.Auction.Server{} = state} ->
        {:ok, serialize_state(state)}

      {:error, :already_running} ->
        {:error, "An auction is already running"}

      {:error, reason} ->
        {:error, to_string(reason)}
    end
  end

  def create_auction(_parent, _args, _resolution) do
    {:error, "Authentication required"}
  end

  def place_bid(_parent, _args, %{context: %{user_id: user_id}}) do
    case Auctions.place_bid(user_id) do
      {:ok, bid} ->
        {:ok, %{amount: bid.amount, bidder_id: bid.bidder_id}}

      {:error, reason} ->
        {:error, to_string(reason)}
    end
  end

  def place_bid(_parent, _args, _resolution) do
    {:error, "Authentication required"}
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
