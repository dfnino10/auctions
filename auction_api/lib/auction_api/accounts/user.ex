defmodule AuctionApi.Accounts.User do
  use Ecto.Schema
  import Ecto.Changeset

  alias AuctionApi.Auctions.{Auction, Bid}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "users" do
    field :name, :string

    has_many :auctions, Auction, foreign_key: :auctioneer_id
    has_many :bids, Bid

    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(user, attrs) do
    user
    |> cast(attrs, [:name])
    |> validate_required([:name])
  end
end
