defmodule AuctionApi.Auction.Server do
  use GenServer, restart: :temporary

  alias AuctionApi.Auctions

  @auction_duration_ms 60_000

  defstruct [
    :id,
    :item_name,
    :auctioneer_id,
    :closes_at,
    :timer_ref,
    current_bid: 90,
    current_bidder_id: nil,
    status: :open
  ]

  # --- Client API ---

  def start_auction(attrs) do
    DynamicSupervisor.start_child(
      AuctionApi.Auction.Supervisor,
      {__MODULE__, attrs}
    )
  end

  def start_link(attrs) do
    GenServer.start_link(__MODULE__, attrs, name: __MODULE__)
  end

  def place_bid(user_id) do
    GenServer.call(__MODULE__, {:place_bid, user_id})
  end

  def get_state do
    GenServer.call(__MODULE__, :get_state)
  end

  def active? do
    Process.whereis(__MODULE__) != nil
  end

  # --- Bid increment algorithm ---

  def next_bid_amount(0), do: 1

  def next_bid_amount(current_bid) when current_bid > 0 do
    current_bid + min_increment(current_bid)
  end

  def min_increment(current_bid) when current_bid < 10, do: 1

  def min_increment(current_bid) do
    digits = current_bid |> Integer.digits() |> length()
    trunc(:math.pow(10, digits - 2))
  end

  # --- Server Callbacks ---

  @impl true
  def init(attrs) do
    closes_at = DateTime.add(DateTime.utc_now(), div(@auction_duration_ms, 1000), :second)
    timer_ref = Process.send_after(self(), :close_auction, @auction_duration_ms)

    # Persist auction to DB
    Auctions.create_auction(%{
      id: attrs.id,
      item_name: attrs.item_name,
      auctioneer_id: attrs.auctioneer_id,
      closes_at: closes_at
    })

    state = %__MODULE__{
      id: attrs.id,
      item_name: attrs.item_name,
      auctioneer_id: attrs.auctioneer_id,
      closes_at: closes_at,
      timer_ref: timer_ref
    }

    {:ok, state}
  end

  # --- place_bid: auction closed ---
  @impl true
  def handle_call({:place_bid, _user_id}, _from, %{status: :closed} = state) do
    {:reply, {:error, :auction_closed}, state}
  end

  # --- place_bid: auctioneer cannot bid ---
  def handle_call({:place_bid, user_id}, _from, %{auctioneer_id: user_id} = state) do
    {:reply, {:error, :auctioneer_cannot_bid}, state}
  end

  # --- place_bid: already highest bidder ---
  def handle_call({:place_bid, user_id}, _from, %{current_bidder_id: user_id} = state) do
    {:reply, {:error, :already_highest_bidder}, state}
  end

  # --- place_bid: success ---
  def handle_call({:place_bid, user_id}, _from, %{status: :open} = state) do
    amount = next_bid_amount(state.current_bid)

    # Persist bid to DB
    Auctions.create_bid(%{
      amount: amount,
      auction_id: state.id,
      user_id: user_id
    })

    new_state = %{state | current_bid: amount, current_bidder_id: user_id}
    {:reply, {:ok, %{amount: amount, bidder_id: user_id}}, new_state}
  end

  @impl true
  def handle_call(:get_state, _from, state) do
    {:reply, {:ok, state}, state}
  end

  @impl true
  def handle_info(:close_auction, state) do
    payload = %{
      winner_id: state.current_bidder_id,
      winning_bid: state.current_bid,
      item_name: state.item_name
    }

    Absinthe.Subscription.publish(
      AuctionApiWeb.Endpoint,
      payload,
      auction_closed: "auction_events"
    )

    {:stop, :normal, %{state | status: :closed}}
  end
end
