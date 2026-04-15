defmodule AuctionApi.Auctions.Bid do
  use Ecto.Schema
  import Ecto.Changeset

  alias AuctionApi.Accounts.User
  alias AuctionApi.Auctions.Auction

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "bids" do
    field :amount, :integer

    belongs_to :auction, Auction
    belongs_to :user, User

    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(bid, attrs) do
    bid
    |> cast(attrs, [:amount, :auction_id, :user_id])
    |> validate_required([:amount, :auction_id, :user_id])
    |> validate_number(:amount, greater_than: 0)
    |> foreign_key_constraint(:auction_id)
    |> foreign_key_constraint(:user_id)
  end
end
