defmodule AuctionApiWeb.AuctionChannelTest do
  use AuctionApiWeb.ChannelCase, async: false

  alias AuctionApi.Accounts
  alias AuctionApi.Auction.Server

  setup do
    {:ok, auctioneer} = Accounts.create_user(%{name: "Auctioneer"})
    {:ok, bidder} = Accounts.create_user(%{name: "Bidder"})

    # Clean up any running auction
    if Server.active?() do
      pid = Process.whereis(Server)
      ref = Process.monitor(pid)
      GenServer.stop(pid, :normal)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      after
        1000 -> :ok
      end

      Process.sleep(50)
    end

    %{auctioneer: auctioneer, bidder: bidder}
  end

  defp join_channel(user_id) do
    {:ok, socket} = connect(AuctionApiWeb.UserSocket, %{"user_id" => user_id})
    {:ok, _reply, socket} = subscribe_and_join(socket, "auction:lobby", %{})
    socket
  end

  test "join with no active auction pushes no_active_auction", %{bidder: bidder} do
    _socket = join_channel(bidder.id)

    assert_push "auction_state", %{status: "no_active_auction"}
  end

  test "create_auction replies ok and broadcasts auction_started", %{auctioneer: auctioneer} do
    socket = join_channel(auctioneer.id)
    # Drain the initial auction_state push
    assert_push "auction_state", _

    ref = push(socket, "create_auction", %{"item_name" => "Test Item"})
    assert_reply ref, :ok, %{message: "Auction started", id: _id}
    assert_broadcast "auction_started", %{item_name: "Test Item", status: "open"}
  end

  test "double create_auction returns error", %{auctioneer: auctioneer} do
    socket = join_channel(auctioneer.id)
    assert_push "auction_state", _

    ref1 = push(socket, "create_auction", %{"item_name" => "Item 1"})
    assert_reply ref1, :ok, _

    ref2 = push(socket, "create_auction", %{"item_name" => "Item 2"})
    assert_reply ref2, :error, %{reason: "An auction is already running"}
  end

  test "place_bid by non-auctioneer succeeds", %{auctioneer: auctioneer, bidder: bidder} do
    auctioneer_socket = join_channel(auctioneer.id)
    assert_push "auction_state", _

    ref = push(auctioneer_socket, "create_auction", %{"item_name" => "Test Item"})
    assert_reply ref, :ok, _
    assert_broadcast "auction_started", _

    bidder_socket = join_channel(bidder.id)
    assert_push "auction_state", _

    ref = push(bidder_socket, "place_bid", %{})
    assert_reply ref, :ok, %{amount: 1}
    assert_broadcast "new_bid", %{amount: 1, bidder_id: bidder_id}
    assert bidder_id == bidder.id
  end

  test "place_bid by auctioneer returns error", %{auctioneer: auctioneer} do
    socket = join_channel(auctioneer.id)
    assert_push "auction_state", _

    ref = push(socket, "create_auction", %{"item_name" => "Test Item"})
    assert_reply ref, :ok, _
    assert_broadcast "auction_started", _

    ref = push(socket, "place_bid", %{})
    assert_reply ref, :error, %{reason: "auctioneer_cannot_bid"}
  end

  test "place_bid with no active auction returns error", %{bidder: bidder} do
    socket = join_channel(bidder.id)
    assert_push "auction_state", _

    ref = push(socket, "place_bid", %{})
    assert_reply ref, :error, %{reason: "no_active_auction"}
  end

  @tag :skip
  test "auction_closed is pushed when timer fires", %{auctioneer: auctioneer, bidder: bidder} do
    auctioneer_socket = join_channel(auctioneer.id)
    assert_push "auction_state", _

    ref = push(auctioneer_socket, "create_auction", %{"item_name" => "Test Item"})
    assert_reply ref, :ok, _
    assert_broadcast "auction_started", _

    bidder_socket = join_channel(bidder.id)
    assert_push "auction_state", _

    ref = push(bidder_socket, "place_bid", %{})
    assert_reply ref, :ok, _
    assert_broadcast "new_bid", _

    # Trigger close manually
    pid = Process.whereis(Server)
    send(pid, :close_auction)

    # Both channels should receive auction_closed
    assert_push "auction_closed", %{
      winner_id: winner_id,
      winning_bid: 1,
      item_name: "Test Item"
    }

    assert winner_id == bidder.id
  end
end
