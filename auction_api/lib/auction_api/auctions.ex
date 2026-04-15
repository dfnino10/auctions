defmodule AuctionApi.Auctions do
  import Ecto.Query

  alias AuctionApi.Repo
  alias AuctionApi.Auctions.{Auction, Bid}
  alias AuctionApi.Auction.Server

  def create_auction(attrs) do
    %Auction{}
    |> Auction.changeset(attrs)
    |> Repo.insert()
  end

  def create_bid(attrs) do
    %Bid{}
    |> Bid.changeset(attrs)
    |> Repo.insert()
  end

  def get_auction(id) do
    case Repo.get(Auction, id)
         |> Repo.preload(bids: from(b in Bid, order_by: [desc: b.amount])) do
      nil -> {:error, :not_found}
      auction -> {:ok, auction}
    end
  end

  # --- GenServer-integrated API ---

  def start_auction(auctioneer_id, item_name) do
    id = Ecto.UUID.generate()

    attrs = %{
      id: id,
      item_name: item_name,
      auctioneer_id: auctioneer_id
    }

    case Server.start_auction(attrs) do
      {:ok, _pid} -> Server.get_state()
      {:error, {:already_started, _pid}} -> {:error, :already_running}
      error -> error
    end
  end

  def get_current_auction do
    case Server.active?() do
      true ->
        Server.get_state()

      false ->
        bids_query = from(b in Bid, order_by: [desc: b.amount])

        case Repo.one(
               from(a in Auction,
                 limit: 1,
                 order_by: [desc: a.inserted_at],
                 preload: [bids: ^bids_query]
               )
             ) do
          nil ->
            {:error, :not_found}

          auction ->
            {:ok, auction |> Repo.preload(bids: from(b in Bid, order_by: [desc: b.amount]))}
        end
    end
  end

  def place_bid(user_id) do
    if Server.active?() do
      Server.place_bid(user_id)
    else
      {:error, :no_active_auction}
    end
  end
end
