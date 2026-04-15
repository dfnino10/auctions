defmodule AuctionApi.Auction.Stack do
  use GenServer, restart: :temporary

  defstruct stack: [],
            pending: []

  def start_link(attrs) do
    GenServer.start_link(__MODULE__, attrs, name: __MODULE__)
  end

  def push(item) do
    GenServer.cast(__MODULE__, {:push, item})
  end

  def pop do
    GenServer.call(__MODULE__, :pop)
  end

  # --- Server Callbacks ---
  @impl true
  def init(_) do
    {:ok, %__MODULE__{}}
  end

  @impl true
  def handle_cast({:push, item}, %__MODULE__{pending: [], stack: stack} = state) do
    {:noreply, %__MODULE__{state | stack: [item | stack]}}
  end

  def handle_cast({:push, item}, %__MODULE__{pending: pending} = state) do
    [from | other_pending] = pending
    GenServer.reply(from, {:ok, item})
    {:noreply, %__MODULE__{state | pending: other_pending}}
  end

  @impl true
  def handle_call(:pop, from, %__MODULE__{stack: [], pending: pending} = state) do
    new_pending = pending ++ [from]
    {:noreply, %__MODULE__{state | pending: new_pending}}
  end

  def handle_call(:pop, _from, %__MODULE__{stack: [head | tail]} = state) do
    {:reply, head, %__MODULE__{state | stack: tail}}
  end
end
