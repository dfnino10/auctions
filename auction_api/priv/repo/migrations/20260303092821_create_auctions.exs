defmodule AuctionApi.Repo.Migrations.CreateAuctions do
  use Ecto.Migration

  def change do
    create table(:auctions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :item_name, :string
      add :closes_at, :utc_datetime
      add :auctioneer_id, references(:users, on_delete: :nothing, type: :binary_id)

      timestamps(type: :utc_datetime)
    end

    create index(:auctions, [:auctioneer_id])
  end
end
