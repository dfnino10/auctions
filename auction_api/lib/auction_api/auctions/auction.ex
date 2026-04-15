defmodule AuctionApi.Auctions.Auction do
  use Ecto.Schema
  import Ecto.Changeset

  alias AuctionApi.Accounts.User
  alias AuctionApi.Auctions.Bid

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "auctions" do
    field :item_name, :string
    field :closes_at, :utc_datetime
    field :status, Ecto.Enum, values: [:open, :closed], virtual: true, default: :closed

    belongs_to :auctioneer, User
    has_many :bids, Bid

    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(auction, attrs) do
    auction
    |> cast(attrs, [:id, :item_name, :auctioneer_id, :closes_at])
    |> validate_required([:item_name, :auctioneer_id, :closes_at])
    |> foreign_key_constraint(:auctioneer_id)
  end
end
