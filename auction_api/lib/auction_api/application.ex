defmodule AuctionApi.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      AuctionApiWeb.Telemetry,
      AuctionApi.Repo,
      {DNSCluster, query: Application.get_env(:auction_api, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: AuctionApi.PubSub},
      # Start the Finch HTTP client for sending emails
      {Finch, name: AuctionApi.Finch},
      # Auction process infrastructure
      {DynamicSupervisor, name: AuctionApi.Auction.Supervisor, strategy: :one_for_one},
      # Start to serve requests, typically the last entry
      AuctionApiWeb.Endpoint,
      # Absinthe subscription infrastructure (must be after Endpoint)
      {Absinthe.Subscription, AuctionApiWeb.Endpoint}
    ]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: AuctionApi.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    AuctionApiWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
