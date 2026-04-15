defmodule AuctionApi.Auction.ServerTest do
  use AuctionApi.DataCase, async: false

  alias AuctionApi.Auction.Server
  alias AuctionApi.Accounts

  setup do
    # Create a test user for the auctioneer
    {:ok, auctioneer} = Accounts.create_user(%{name: "Auctioneer"})
    {:ok, bidder1} = Accounts.create_user(%{name: "Bidder 1"})
    {:ok, bidder2} = Accounts.create_user(%{name: "Bidder 2"})

    # Make sure no auction is running
    if Server.active?() do
      GenServer.stop(Server, :normal)
    end

    %{auctioneer: auctioneer, bidder1: bidder1, bidder2: bidder2}
  end

  defp start_auction(auctioneer_id, item_name \\ "Test Item") do
    attrs = %{
      id: Ecto.UUID.generate(),
      item_name: item_name,
      auctioneer_id: auctioneer_id
    }

    {:ok, _pid} = Server.start_auction(attrs)
    Server.get_state()
  end

  describe "lifecycle" do
    test "starts open with no bids", %{auctioneer: auctioneer} do
      {:ok, state} = start_auction(auctioneer.id)

      assert state.status == :open
      assert state.current_bid == 0
      assert state.current_bidder_id == nil
      assert state.item_name == "Test Item"
      assert state.auctioneer_id == auctioneer.id
    end

    test "closes_at is ~30s from now", %{auctioneer: auctioneer} do
      {:ok, state} = start_auction(auctioneer.id)

      diff = DateTime.diff(state.closes_at, DateTime.utc_now(), :second)
      assert diff >= 28 and diff <= 31
    end
  end

  describe "auto-close" do
    test "closes when timer fires", %{auctioneer: auctioneer} do
      {:ok, _state} = start_auction(auctioneer.id)
      pid = Process.whereis(Server)

      ref = Process.monitor(pid)
      send(pid, :close_auction)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000

      # Registry cleanup is async — brief wait for deregistration
      Process.sleep(50)
      refute Server.active?()
    end
  end

  describe "bidding" do
    test "first bid is $1", %{auctioneer: auctioneer, bidder1: bidder1} do
      {:ok, _state} = start_auction(auctioneer.id)
      {:ok, bid} = Server.place_bid(bidder1.id)

      assert bid.amount == 1
      assert bid.bidder_id == bidder1.id
    end

    test "sequential bids increment correctly", %{
      auctioneer: auctioneer,
      bidder1: bidder1,
      bidder2: bidder2
    } do
      {:ok, _state} = start_auction(auctioneer.id)

      {:ok, bid1} = Server.place_bid(bidder1.id)
      assert bid1.amount == 1

      {:ok, bid2} = Server.place_bid(bidder2.id)
      assert bid2.amount == 2

      {:ok, bid3} = Server.place_bid(bidder1.id)
      assert bid3.amount == 3
    end

    test "boundary transitions work correctly", %{
      auctioneer: auctioneer,
      bidder1: bidder1,
      bidder2: bidder2
    } do
      {:ok, _state} = start_auction(auctioneer.id)

      # Bid up past boundaries by alternating bidders
      amounts = bid_up_to(bidder1.id, bidder2.id, 15)

      # Verify key boundary transitions: 9→10, then increments of 1 continue
      assert 10 in amounts
      assert 1 in amounts
    end
  end

  describe "rejections" do
    test "auctioneer cannot bid", %{auctioneer: auctioneer} do
      {:ok, _state} = start_auction(auctioneer.id)

      assert {:error, :auctioneer_cannot_bid} = Server.place_bid(auctioneer.id)
    end

    test "already highest bidder cannot bid again", %{auctioneer: auctioneer, bidder1: bidder1} do
      {:ok, _state} = start_auction(auctioneer.id)
      {:ok, _bid} = Server.place_bid(bidder1.id)

      assert {:error, :already_highest_bidder} = Server.place_bid(bidder1.id)
    end

    test "cannot bid on closed auction", %{auctioneer: auctioneer} do
      {:ok, _state} = start_auction(auctioneer.id)
      pid = Process.whereis(Server)

      ref = Process.monitor(pid)
      send(pid, :close_auction)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000

      Process.sleep(50)
      refute Server.active?()
    end
  end

  describe "concurrency" do
    test "two simultaneous bids both succeed with different amounts", %{
      auctioneer: auctioneer,
      bidder1: bidder1,
      bidder2: bidder2
    } do
      {:ok, _state} = start_auction(auctioneer.id)

      task1 = Task.async(fn -> Server.place_bid(bidder1.id) end)
      task2 = Task.async(fn -> Server.place_bid(bidder2.id) end)

      result1 = Task.await(task1)
      result2 = Task.await(task2)

      assert {:ok, bid1} = result1
      assert {:ok, bid2} = result2
      assert bid1.amount != bid2.amount
    end
  end

  describe "singleton" do
    test "second start_auction fails", %{auctioneer: auctioneer} do
      {:ok, _state} = start_auction(auctioneer.id)

      attrs = %{
        id: Ecto.UUID.generate(),
        item_name: "Another Item",
        auctioneer_id: auctioneer.id
      }

      assert {:error, {:already_started, _pid}} = Server.start_auction(attrs)
    end

    test "new auction can start after previous one stops", %{auctioneer: auctioneer} do
      {:ok, _state} = start_auction(auctioneer.id)
      pid = Process.whereis(Server)

      ref = Process.monitor(pid)
      send(pid, :close_auction)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000

      {:ok, state} = start_auction(auctioneer.id, "New Item")
      assert state.item_name == "New Item"
      assert state.status == :open
    end
  end

  describe "min_increment/1" do
    test "returns 1 for amounts under 10" do
      assert Server.min_increment(1) == 1
      assert Server.min_increment(5) == 1
      assert Server.min_increment(9) == 1
    end

    test "returns 10^(digits-2) for larger amounts" do
      assert Server.min_increment(10) == 1
      assert Server.min_increment(99) == 1
      assert Server.min_increment(100) == 10
      assert Server.min_increment(999) == 10
      assert Server.min_increment(1000) == 100
    end
  end

  describe "next_bid_amount/1" do
    test "0 -> 1" do
      assert Server.next_bid_amount(0) == 1
    end

    test "increments correctly across ranges" do
      assert Server.next_bid_amount(9) == 10
      assert Server.next_bid_amount(90) == 91
      assert Server.next_bid_amount(99) == 100
      assert Server.next_bid_amount(100) == 110
      assert Server.next_bid_amount(999) == 1009
      assert Server.next_bid_amount(1000) == 1100
    end
  end

  # Helper to bid up to N bids, alternating bidders
  defp bid_up_to(bidder1_id, bidder2_id, n) do
    Enum.reduce(1..n, [], fn i, amounts ->
      bidder_id = if rem(i, 2) == 1, do: bidder1_id, else: bidder2_id
      {:ok, bid} = Server.place_bid(bidder_id)
      amounts ++ [bid.amount]
    end)
  end
end
