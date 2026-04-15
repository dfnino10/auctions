defmodule AuctionApiWeb.ChannelCase do
  use ExUnit.CaseTemplate

  using do
    quote do
      import Phoenix.ChannelTest
      import AuctionApiWeb.ChannelCase

      @endpoint AuctionApiWeb.Endpoint
    end
  end

  setup tags do
    AuctionApi.DataCase.setup_sandbox(tags)
    :ok
  end
end
