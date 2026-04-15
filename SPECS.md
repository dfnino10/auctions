# Auction System — Specs

## Core Concepts to Demonstrate

1. **Server-side state & concurrency** — GenServer as single source of truth for live auctions, serialized message processing eliminates race conditions
2. **Real-time communication** — Phoenix PubSub + Channels pushing bid updates and auction close events to all clients via WebSocket
3. **Domain modeling** — Ecto schemas, bid validation, minimum increment algorithm, auction lifecycle
4. **GraphQL API design** — Absinthe for `createUser` only; everything else goes through Channels
5. **Process lifecycle** — DynamicSupervisor for on-demand process start, timer-based auction close, `:temporary` restart strategy (crash = fail loudly, DB has the data)
6. **Dual read path** — GenServer for live auctions, DB for terminated auctions, `whereis` routing in context module
7. **Frontend state & UX** — Phoenix JS client for channel events, `useAuction` hook as state machine, countdown timer synced to server `closes_at`, Apollo only for `createUser`

---

## 1. GenServer Implementation (Deep Dive)

### State

```elixir
defmodule AuctionApi.Auction.Server do
  use GenServer

  @auction_duration_ms 30_000

  defstruct [
    :id,
    :item_name,
    :auctioneer_id,
    :closes_at,
    :timer_ref,
    current_bid: 0,
    current_bidder_id: nil,
    status: :open
  ]
end
```

**Key decisions:**
- `current_bid: 0` — no one has bid yet. First valid bid is $1. This is distinct from "starting bid is $1."
- `closes_at` — a `DateTime`. Sent to clients so they render a countdown from a server-authoritative timestamp (no client drift).
- `timer_ref` — stored so we could cancel if needed (not required by spec, but good practice).
- `status` — `:open | :closed`. Pattern matched in `handle_call` heads for clean dispatch.

### Client API

```elixir
  # --- Client API ---

  @registry AuctionApi.Auction.Registry
  @active_key :active_auction

  @doc "Start a new auction under the DynamicSupervisor."
  def start_auction(attrs) do
    DynamicSupervisor.start_child(
      AuctionApi.Auction.Supervisor,
      {__MODULE__, attrs}
    )
  end

  def start_link(attrs) do
    GenServer.start_link(__MODULE__, attrs, name: via_tuple())
  end

  @doc """
  Child spec with :temporary restart.
  If the GenServer crashes, do NOT auto-restart — the timer and in-memory state
  are gone, and a silent restart with empty state is worse than a visible failure.
  The auction row and bids are already persisted in the DB.
  """
  def child_spec(attrs) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [attrs]},
      restart: :temporary
    }
  end

  @doc "Place a bid. Server calculates the amount. Returns {:ok, bid} or {:error, reason}."
  def place_bid(user_id) do
    GenServer.call(via_tuple(), {:place_bid, user_id})
  end

  @doc "Get current auction state from the live GenServer."
  def get_state do
    GenServer.call(via_tuple(), :get_state)
  end

  @doc "Check if an auction is currently running."
  def active? do
    Registry.lookup(@registry, @active_key) != []
  end

  defp via_tuple do
    {:via, Registry, {@registry, @active_key}}
  end
```

**Supervision tree** (added to `application.ex` children):

```elixir
# Application.ex — supervision tree
children = [
  AuctionApiWeb.Telemetry,
  AuctionApi.Repo,
  {DNSCluster, ...},
  {Phoenix.PubSub, name: AuctionApi.PubSub},
  # Auction process infrastructure
  {Registry, keys: :unique, name: AuctionApi.Auction.Registry},
  {DynamicSupervisor, name: AuctionApi.Auction.Supervisor, strategy: :one_for_one},
  # ...
  AuctionApiWeb.Endpoint
]
```

**Why DynamicSupervisor:** A regular Supervisor expects a static child list at boot. Auctions start on demand when a user clicks "Start Auction." DynamicSupervisor lets us add children at runtime via `start_child/2`.

**Why `:temporary` restart:** If the GenServer crashes mid-auction, the 30-second timer and all in-memory state are gone. Auto-restarting would produce a process with empty state — no bids, no timer, no context. That's worse than failing visibly. With `:temporary`, the process dies, the context module's dual read path falls through to the DB, and clients see whatever was persisted. Clean failure.

**Call path:** Context module calls `Server.start_auction(attrs)` → DynamicSupervisor calls `Server.start_link(attrs)` → GenServer registers under `:active_auction` via Registry. If already registered, returns `{:error, {:already_started, pid}}`.

**Why `call` not `cast`:** The prompt requires bid confirmation. `call` blocks until the GenServer processes the message and returns `{:ok, bid}` or `{:error, reason}`. `cast` is fire-and-forget — no confirmation possible.

**Why server calculates bid amount:** The client sends no amount — just "I want to bid." The server knows the authoritative `current_bid` and computes `current_bid + min_increment(current_bid)`. This eliminates stale-state bugs where a client computes an amount based on outdated data.

**Why fixed-key Registry:** Only one auction runs at a time. Registering under a fixed key (`:active_auction`) means `start_link` returns `{:error, {:already_started, pid}}` if any auction is already running — the singleton constraint is structural, enforced by Registry's `:unique` guarantee. No check-then-act race possible.

**Dual read path:** The context module routes queries — if the GenServer is alive, ask it; if not, query the DB:

```elixir
# In AuctionApi.Auctions context

@doc "Get current/latest auction. GenServer if alive, otherwise latest from DB."
def get_current_auction do
  case Server.active?() do
    true ->
      Server.get_state()

    false ->
      case Repo.one(from a in Auction, order_by: [desc: a.inserted_at], limit: 1, preload: :bids) do
        nil -> {:error, :not_found}
        # auction will have a virtual field status with a defalut :closed
        auction -> {:ok, auction}
      end
  end
end

@doc "Get a specific auction by ID (always from DB)."
def get_auction(id) do
  case Repo.get(Auction, id) |> Repo.preload(:bids) do
    nil -> {:error, :not_found}
    auction -> {:ok, auction}
  end
end

@doc "Place a bid on the active auction. Guards against dead GenServer."
def place_bid(user_id) do
  if Server.active?() do
    Server.place_bid(user_id)
  else
    {:error, :no_active_auction}
  end
end
```

### Server Callbacks

```elixir
  # --- Server Callbacks ---

  @impl true
  def init(attrs) do
    closes_at = DateTime.add(DateTime.utc_now(), div(@auction_duration_ms, 1000), :second)
    timer_ref = Process.send_after(self(), :close_auction, @auction_duration_ms)

    # Persist auction to DB at start (async details in DB layer section)
    # AuctionApi.Auctions.create_auction(%{id: attrs.id, ...})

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
    next_amount = next_bid_amount(state.current_bid)

    # Persist bid to DB (sync — ~1-5ms, fine for 30s auction scale)
    # {:ok, bid} = AuctionApi.Auctions.create_bid(%{...})

    new_state = %{state | current_bid: next_amount, current_bidder_id: user_id}

    # No PubSub broadcast here — the Channel's handle_in does broadcast!/3
    # after receiving the {:ok, bid_data} reply. Avoids double-broadcasting.

    {:reply, {:ok, %{amount: next_amount, user_id: user_id}}, new_state}
  end

  # --- get_state ---
  @impl true
  def handle_call(:get_state, _from, state) do
    {:reply, {:ok, state}, state}
  end

  # --- Timer fires: close auction ---
  @impl true
  def handle_info(:close_auction, state) do
    new_state = %{state | status: :closed}

    # Broadcast auction closed to all channel processes via a separate PubSub topic.
    # Uses "auction:events" (not "auction:lobby") because broadcast!/3 in the channel
    # already uses "auction:lobby" internally — subscribing to the same topic would
    # cause duplicate Phoenix.Socket.Broadcast messages and crash on missing handle_out/3.
    Phoenix.PubSub.broadcast(AuctionApi.PubSub, "auction:events", {:auction_closed, new_state})

    {:stop, :normal, %{state | status: :closed}}
  end
```

**Pattern match ordering matters.** The `handle_call` clauses for `:place_bid` are checked top to bottom:
1. Auction closed? Reject.
2. Auctioneer trying to bid? Reject.
3. Already highest bidder? Reject.
4. All checks pass? Place the bid.

This is clean, explicit, and each clause handles exactly one concern.

**Why sync DB writes in `handle_call`:** For a 30-second auction with whole-dollar increments, max ~30 bids. 1-5ms per write is imperceptible. Sync keeps DB and GenServer always consistent. Async would add complexity for zero real benefit at this scale.

### Minimum Increment Algorithm

```elixir
  @doc """
  Calculate the next valid bid amount.

  The minimum increment is the "previous power of ten":
    $1-$9    -> increment $1   -> e.g. $9  becomes $10
    $10-$99  -> increment $1   -> e.g. $90 becomes $91
    $100-$999 -> increment $10 -> e.g. $100 becomes $110
    $1000+   -> increment $100 -> e.g. $1000 becomes $1100

  Uses integer digit counting to avoid floating point issues with :math.log10.
  """
  def next_bid_amount(0), do: 1

  def next_bid_amount(current_bid) when current_bid > 0 do
    current_bid + min_increment(current_bid)
  end

  def min_increment(current_bid) when current_bid < 10, do: 1

  def min_increment(current_bid) do
    digits = current_bid |> Integer.digits() |> length()
    trunc(:math.pow(10, digits - 2))
  end
```

**Why `Integer.digits` instead of `:math.log10`:** Floating point. `:math.log10(1000)` can return `2.9999999...`, which `floor/1` turns into `2` instead of `3`. Integer digit counting is exact and avoids the entire class of bugs.

**Verification table:**

| current_bid | digits | digits - 2 | increment | next_bid |
|-------------|--------|------------|-----------|----------|
| 0           | —      | —          | —         | 1        |
| 1           | 1      | guard      | 1         | 2        |
| 9           | 1      | guard      | 1         | 10       |
| 10          | 2      | 0          | 1         | 11       |
| 90          | 2      | 0          | 1         | 91       |
| 99          | 2      | 0          | 1         | 100      |
| 100         | 3      | 1          | 10        | 110      |
| 999         | 3      | 1          | 10        | 1009     |
| 1000        | 4      | 2          | 100       | 1100     |

### Edge Cases

**Bid arrives as auction closes:**
The GenServer mailbox is FIFO. If `:close_auction` and `{:place_bid, user}` are both queued, whichever is first gets processed against current state. Second message sees the updated state. Both orderings produce correct results — the serialization guarantee handles this.

**Two users bid simultaneously:**
Same mechanism. First bid updates `current_bid`, second bid calculates its amount from the new `current_bid`. Both succeed with different amounts. No locks needed.

**No bids when auction closes:**
`current_bidder_id` is `nil`. The close handler and any client rendering must handle "no winner."

**Starting a second auction while one is running:**
`GenServer.start_link` registers under the fixed key `:active_auction`. A second `start_link` returns `{:error, {:already_started, pid}}` — enforced structurally by the Registry, no context-level guard needed.

**GenServer crash mid-auction:**
Auction row and all bids-so-far exist in DB (written synchronously). A supervisor could restart the process and reconstruct state from DB. For v1, we accept the loss — a 30-second auction is low blast radius.

### Tests

```elixir
defmodule AuctionApi.Auction.ServerTest do
  use ExUnit.Case, async: false

  alias AuctionApi.Auction.Server

  @valid_attrs %{
    id: "auction-1",
    item_name: "Rare Painting",
    auctioneer_id: "auctioneer-1"
  }

  setup do
    start_supervised!({Registry, keys: :unique, name: AuctionApi.Auction.Registry})
    start_supervised!({DynamicSupervisor, name: AuctionApi.Auction.Supervisor, strategy: :one_for_one})
    :ok
  end

  # --- Auction Lifecycle ---

  describe "init/1" do
    test "starts with status :open, no bids" do
      {:ok, _pid} = Server.start_auction(@valid_attrs)
      {:ok, state} = Server.get_state()

      assert state.status == :open
      assert state.current_bid == 0
      assert state.current_bidder_id == nil
      assert state.item_name == "Rare Painting"
    end

    test "closes_at is approximately 30 seconds from now" do
      {:ok, _pid} = Server.start_auction(@valid_attrs)
      {:ok, state} = Server.get_state()

      diff = DateTime.diff(state.closes_at, DateTime.utc_now(), :second)
      assert diff >= 28 and diff <= 30
    end
  end

  describe "auto-close after timeout" do
    test "auction closes after timer fires" do
      {:ok, pid} = Server.start_auction(@valid_attrs)

      # Simulate timer firing
      send(pid, :close_auction)
      # Allow GenServer to process the message
      :sys.get_state(pid)

      {:ok, state} = Server.get_state()
      assert state.status == :closed
    end
  end

  # --- Bidding ---

  describe "place_bid/1" do
    test "first bid is $1" do
      {:ok, _pid} = Server.start_auction(@valid_attrs)

      assert {:ok, %{amount: 1}} = Server.place_bid("user-1")
    end

    test "sequential bids increment correctly" do
      {:ok, _pid} = Server.start_auction(@valid_attrs)

      {:ok, %{amount: 1}} = Server.place_bid("user-1")
      {:ok, %{amount: 2}} = Server.place_bid("user-2")
      {:ok, %{amount: 3}} = Server.place_bid("user-1")
    end

    test "increment changes at power-of-ten boundaries" do
      {:ok, pid} = Server.start_auction(@valid_attrs)

      # Force state to $99 to test boundary
      :sys.replace_state(pid, fn state -> %{state | current_bid: 99, current_bidder_id: "user-1"} end)

      # $99 -> $100 (increment $1, since 99 has 2 digits)
      {:ok, %{amount: 100}} = Server.place_bid("user-2")

      # $100 -> $110 (increment $10, since 100 has 3 digits)
      {:ok, %{amount: 110}} = Server.place_bid("user-1")
    end

    test "increment at $999 -> $1009 -> $1109 boundary" do
      {:ok, pid} = Server.start_auction(@valid_attrs)

      :sys.replace_state(pid, fn state -> %{state | current_bid: 999, current_bidder_id: "user-1"} end)

      {:ok, %{amount: 1009}} = Server.place_bid("user-2")

      # $1009 has 4 digits -> increment $100
      {:ok, %{amount: 1109}} = Server.place_bid("user-1")
    end
  end

  # --- Bid Rejections ---

  describe "place_bid/1 rejections" do
    test "rejects bid on closed auction" do
      {:ok, pid} = Server.start_auction(@valid_attrs)
      send(pid, :close_auction)
      :sys.get_state(pid)

      assert {:error, :auction_closed} = Server.place_bid("user-1")
    end

    test "rejects bid from auctioneer" do
      {:ok, _pid} = Server.start_auction(@valid_attrs)

      assert {:error, :auctioneer_cannot_bid} =
               Server.place_bid(@valid_attrs.auctioneer_id)
    end

    test "rejects bid from current highest bidder" do
      {:ok, _pid} = Server.start_auction(@valid_attrs)

      {:ok, _} = Server.place_bid("user-1")
      assert {:error, :already_highest_bidder} = Server.place_bid("user-1")
    end
  end

  # --- Concurrency ---

  describe "concurrent bidding" do
    test "simultaneous bids are serialized — both succeed with different amounts" do
      {:ok, _pid} = Server.start_auction(@valid_attrs)
      {:ok, _} = Server.place_bid("user-1") # $1

      # Spawn two bidders that call place_bid at roughly the same time
      task_a = Task.async(fn -> Server.place_bid("user-2") end)
      task_b = Task.async(fn -> Server.place_bid("user-3") end)

      result_a = Task.await(task_a)
      result_b = Task.await(task_b)

      # Both succeed
      assert {:ok, %{amount: amount_a}} = result_a
      assert {:ok, %{amount: amount_b}} = result_b

      # They got different amounts (serialized, not duplicated)
      assert amount_a != amount_b

      # Final state reflects the last processed bid
      {:ok, state} = Server.get_state()
      assert state.current_bid == max(amount_a, amount_b)
    end

    test "bid and close race — bid either succeeds or gets :auction_closed" do
      {:ok, pid} = Server.start_auction(@valid_attrs)
      {:ok, _} = Server.place_bid("user-1") # $1

      # Race: send close and bid nearly simultaneously
      task_bid = Task.async(fn -> Server.place_bid("user-2") end)
      send(pid, :close_auction)

      result = Task.await(task_bid)

      # Either the bid succeeded or it was rejected — both are valid
      assert match?({:ok, _}, result) or result == {:error, :auction_closed}
    end
  end

  # --- Minimum Increment (unit tests) ---

  describe "min_increment/1" do
    test "returns $1 for bids under $10" do
      assert Server.min_increment(1) == 1
      assert Server.min_increment(5) == 1
      assert Server.min_increment(9) == 1
    end

    test "returns $1 for bids $10-$99" do
      assert Server.min_increment(10) == 1
      assert Server.min_increment(50) == 1
      assert Server.min_increment(99) == 1
    end

    test "returns $10 for bids $100-$999" do
      assert Server.min_increment(100) == 10
      assert Server.min_increment(500) == 10
      assert Server.min_increment(999) == 10
    end

    test "returns $100 for bids $1000-$9999" do
      assert Server.min_increment(1000) == 100
      assert Server.min_increment(5000) == 100
      assert Server.min_increment(9999) == 100
    end
  end

  describe "next_bid_amount/1" do
    test "first bid (from 0) is $1" do
      assert Server.next_bid_amount(0) == 1
    end

    test "transitions across boundaries" do
      assert Server.next_bid_amount(9) == 10
      assert Server.next_bid_amount(99) == 100
      assert Server.next_bid_amount(999) == 1009
    end
  end

  # --- Singleton Constraint ---

  describe "only one auction at a time" do
    test "starting a second auction while one is running fails" do
      {:ok, _pid} = Server.start_auction(@valid_attrs)

      other_attrs = %{id: "auction-2", item_name: "Other Item", auctioneer_id: "auctioneer-2"}
      assert {:error, {:already_started, _}} = Server.start_auction(other_attrs)
    end

    test "can start a new auction after previous one is stopped" do
      {:ok, pid} = Server.start_auction(@valid_attrs)
      GenServer.stop(pid)

      other_attrs = %{id: "auction-2", item_name: "Other Item", auctioneer_id: "auctioneer-2"}
      assert {:ok, _pid} = Server.start_auction(other_attrs)
    end
  end
end
```

---

## 2. Domain Model & Database Layer

### Schema Diagram

```
users                    auctions                    bids
─────────────────        ─────────────────           ─────────────────
id       (uuid, PK)      id           (uuid, PK)     id         (uuid, PK)
name     (string, req)   item_name    (string, req)   amount     (integer, req)
timestamps               auctioneer_id (FK → users)   auction_id (FK → auctions)
                         closes_at    (utc_datetime)   user_id    (FK → users)
                         timestamps                    timestamps
```

**Derived on read (not stored):**
- `auction.status` → if `closes_at` is in the past, it's `:closed`; otherwise `:open`. No status column needed.

### Step 1: Generate schemas and migrations

```bash
cd auction_api

mix phx.gen.schema Accounts.User users \
  name:string

mix phx.gen.schema Auctions.Auction auctions \
  item_name:string \
  closes_at:utc_datetime \
  auctioneer_id:references:users:type:binary_id

mix phx.gen.schema Auctions.Bid bids \
  amount:integer \
  auction_id:references:auctions:type:binary_id \
  user_id:references:users:type:binary_id
```

Each command generates two files: a schema module in `lib/` and a migration in `priv/repo/migrations/`. No context module — that's manual.

### Step 2: Add relationships to schemas

The generator  does **not** create `belongs_to`/`has_many` relationships in the schema. Update all three schemas:

```elixir
# lib/auction_api/accounts/user.ex
defmodule AuctionApi.Accounts.User do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "users" do
    field :name, :string

    has_many :auctions, AuctionApi.Auctions.Auction, foreign_key: :auctioneer_id
    has_many :bids, AuctionApi.Auctions.Bid

    timestamps(type: :utc_datetime)
  end

  def changeset(user, attrs) do
    user
    |> cast(attrs, [:name])
    |> validate_required([:name])
  end
end
```

```elixir
# lib/auction_api/auctions/auction.ex
defmodule AuctionApi.Auctions.Auction do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "auctions" do
    field :item_name, :string
    field :closes_at, :utc_datetime
    field :status, Ecto.Enum, values: [:open, :closed], virtual: true, default: :closed

    belongs_to :auctioneer, AuctionApi.Accounts.User
    has_many :bids, AuctionApi.Auctions.Bid

    timestamps(type: :utc_datetime)
  end

  def changeset(auction, attrs) do
    auction
    |> cast(attrs, [:item_name, :auctioneer_id, :closes_at])
    |> validate_required([:item_name, :auctioneer_id, :closes_at])
    |> foreign_key_constraint(:auctioneer_id)
  end
end
```

```elixir
# lib/auction_api/auctions/bid.ex
defmodule AuctionApi.Auctions.Bid do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "bids" do
    field :amount, :integer

    belongs_to :auction, AuctionApi.Auctions.Auction
    belongs_to :user, AuctionApi.Accounts.User

    timestamps(type: :utc_datetime)
  end

  def changeset(bid, attrs) do
    bid
    |> cast(attrs, [:amount, :auction_id, :user_id])
    |> validate_required([:amount, :auction_id, :user_id])
    |> validate_number(:amount, greater_than: 0)
    |> foreign_key_constraint(:auction_id)
    |> foreign_key_constraint(:user_id)
  end
end
```

**Changeset notes:**
- `foreign_key_constraint/2` — turns a DB FK violation into a changeset error instead of an Ecto exception. Defensive but cheap.
- `validate_number(:amount, greater_than: 0)` — bids must be positive whole dollars. The GenServer already enforces minimum increment, but the schema validates the basic invariant too.
- No `unique_constraint` on bids — multiple bids per user per auction is allowed.

### Step 3: Create DB and run migrations

```bash
mix ecto.create
mix ecto.migrate
```

### Context Module (`AuctionApi.Auctions`)

```elixir
defmodule AuctionApi.Auctions do
  import Ecto.Query
  alias AuctionApi.Repo
  alias AuctionApi.Auctions.{Auction, Bid}
  alias AuctionApi.Auction.Server

  def create_auction(attrs), do: %Auction{} |> Auction.changeset(attrs) |> Repo.insert()

  def create_bid(attrs), do: %Bid{} |> Bid.changeset(attrs) |> Repo.insert()

  @doc "Fetch a terminated auction from DB with bids ordered by amount desc."
  def get_auction(id) do
    bid_query = from b in Bid, order_by: [desc: b.amount]

    case Repo.get(Auction, id) |> Repo.preload(bids: bid_query) do
      nil -> {:error, :not_found}
      auction -> {:ok, auction}
    end
  end

  @doc """
  Start a new auction. Generates a UUID, starts the GenServer, and returns the live state.
  Called from the channel's handle_in("create_auction").
  """
  def start_auction(auctioneer_id, item_name) do
    auction_id = Ecto.UUID.generate()

    case Server.start_auction(%{
      id: auction_id,
      item_name: item_name,
      auctioneer_id: auctioneer_id
    }) do
      {:ok, _pid} -> Server.get_state()
      {:error, {:already_started, _pid}} -> {:error, :already_started}
    end
  end

  @doc "Dual read path: GenServer if alive, DB if not."
  def get_current_auction do
    case Registry.lookup(AuctionApi.Auction.Registry, :active_auction) do
      [{pid, _}] -> GenServer.call(pid, :get_state)
      [] -> get_latest_from_db()
    end
  end

  @doc "Guard against dead GenServer before placing a bid."
  def place_bid(user_id) do
    if Server.active?() do
      Server.place_bid(user_id)
    else
      {:error, :no_active_auction}
    end
  end

  defp get_latest_from_db do
    bid_query = from b in Bid, order_by: [desc: b.amount]
    query = from a in Auction, order_by: [desc: a.inserted_at], limit: 1

    case Repo.one(query) |> Repo.preload(bids: bid_query) do
      nil -> {:error, :not_found}
      auction -> {:ok, auction}
    end
  end
end
```

**Design rule:** The channel never calls `Server` directly — always goes through this context module. The context guards every GenServer call behind `active?()`, so a dead process never crashes the channel.

---

## 3. GraphQL API (Absinthe — `createUser` Only)

### What's Already Scaffolded

- `absinthe ~> 1.7` and `absinthe_plug ~> 1.5` in `mix.exs`
- Router wired: `POST /api/` → `Absinthe.Plug`, `GET /api/graphiql` → GraphiQL playground
- Skeleton schema at `lib/auction_api_web/schema.ex` with a `:hello` field
- `cors_plug` enabled in endpoint

### Why Only `createUser` Lives in GraphQL

GraphQL handles exactly one operation: creating a user. Everything else goes through Phoenix Channels.

**Why `createUser` can't be a channel event:** The client needs a user ID to open the WebSocket connection (`new Socket(url, { params: { user_id: userId } })`). The user doesn't exist yet at that point — there's no socket to push through. HTTP is the only option.

**Why `createAuction` moved to channels:** The auctioneer is already on the channel when they start an auction. Moving it to `handle_in("create_auction")` means all clients (including the auctioneer) receive the new auction state via `broadcast!/3` — same pattern as bids. In the previous design, the auctioneer got the result via HTTP response while other clients got it via channel push — two delivery paths for one event.

| Operation | Transport | Why |
|---|---|---|
| Create user | GraphQL mutation (HTTP) | Must happen before socket connects — need user ID for socket params |
| Create auction | Channel `push("create_auction")` | Auctioneer already on channel; broadcast notifies all clients uniformly |
| All auction state reads | Channel `:after_join` | Dual read path: GenServer if alive, DB if not |
| Place bid | Channel `push("place_bid")` | Needs instant broadcast to all clients |
| Bid/close updates | Channel `broadcast!/push` | Server-initiated, real-time |

**Client lifecycle:**
```
1. Page load → nothing connected
2. User types name, clicks "Save" → createUser mutation (HTTP) → get userId
3. Socket opens → new Socket(url, { params: { user_id: userId } })
4. Join channel → socket.channel("auction:lobby").join()
   → :after_join pushes current auction state (or "no_active_auction")
5. Auctioneer types item name, clicks "Start" → channel.push("create_auction", { item_name })
   → GenServer starts → channel broadcasts "auction_started" to all clients
6. Bidders click "Bid" → channel.push("place_bid") → broadcast to all
7. Timer fires → GenServer broadcasts close → all clients notified
```

**One GraphQL call per session, then everything is channels.**

### File Structure

```
lib/auction_api_web/
├── schema.ex                          # Root schema (replace :hello with :create_user)
└── schema/
    ├── types/
    │   └── user_types.ex              # :user object type
    ├── mutations/
    │   └── user_mutations.ex          # :create_user field
    └── resolvers/
        └── user_resolver.ex           # Accounts context call
```

No auction types, mutations, or resolvers in GraphQL — all auction operations live in the channel.

### Types

```elixir
# lib/auction_api_web/schema/types/user_types.ex
defmodule AuctionApiWeb.Schema.Types.UserTypes do
  use Absinthe.Schema.Notation

  object :user do
    field :id, non_null(:id)
    field :name, non_null(:string)
  end
end
```

### Mutations

```elixir
# lib/auction_api_web/schema/mutations/user_mutations.ex
defmodule AuctionApiWeb.Schema.Mutations.UserMutations do
  use Absinthe.Schema.Notation

  alias AuctionApiWeb.Schema.Resolvers.UserResolver

  object :user_mutations do
    @desc "Create a new user. Returns the user with their assigned ID."
    field :create_user, :user do
      arg :name, non_null(:string)
      resolve(&UserResolver.create_user/3)
    end
  end
end
```

### Resolver

```elixir
# lib/auction_api_web/schema/resolvers/user_resolver.ex
defmodule AuctionApiWeb.Schema.Resolvers.UserResolver do
  alias AuctionApi.Accounts

  def create_user(_parent, %{name: name}, _resolution) do
    case Accounts.create_user(%{name: name}) do
      {:ok, user} -> {:ok, user}
      {:error, changeset} -> {:error, format_errors(changeset)}
    end
  end

  defp format_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
    |> Enum.map(fn {field, messages} -> "#{field}: #{Enum.join(messages, ", ")}" end)
    |> Enum.join("; ")
  end
end
```

**`format_errors/1`:** Absinthe expects `{:error, String.t()}` or `{:error, [String.t()]}`. Ecto changesets need to be traversed and flattened. This helper turns `%{name: ["can't be blank"]}` into `"name: can't be blank"`.

### Root Schema (replaces existing skeleton)

```elixir
# lib/auction_api_web/schema.ex
defmodule AuctionApiWeb.Schema do
  use Absinthe.Schema

  import_types AuctionApiWeb.Schema.Types.UserTypes
  import_types AuctionApiWeb.Schema.Mutations.UserMutations

  query do
    # Absinthe requires at least one query field — GraphQL spec mandates it.
    @desc "Health check"
    field :health, :string do
      resolve(fn _, _ -> {:ok, "ok"} end)
    end
  end

  mutation do
    import_fields :user_mutations
  end
end
```

### Accounts Context

```elixir
# lib/auction_api/accounts.ex
defmodule AuctionApi.Accounts do
  alias AuctionApi.Repo
  alias AuctionApi.Accounts.User

  def create_user(attrs) do
    %User{}
    |> User.changeset(attrs)
    |> Repo.insert()
  end

  def get_user(id), do: Repo.get(User, id)
end
```

### Client Usage

```graphql
# Only GraphQL call in the entire app:
mutation {
  createUser(name: "Alice") {
    id
    name
  }
}
# → { "data": { "createUser": { "id": "a1b2c3...", "name": "Alice" } } }
# → Client stores userId, opens socket, joins "auction:lobby"
# → Everything from here on is channels
```

### Router (already wired — no changes needed)

The existing router at `lib/auction_api_web/router.ex` already has:

```elixir
scope "/api" do
  pipe_through(:api)
  forward("/graphiql", Absinthe.Plug.GraphiQL, schema: AuctionApiWeb.Schema)
  forward("/", Absinthe.Plug, schema: AuctionApiWeb.Schema)
end
```

`/api/graphiql` gives you the GraphQL Playground for interactive testing during the interview.

---

## 4. Real-Time Layer (Phoenix PubSub + Channels)

### Architecture

```
GenServer (auction state)              Browser (React)
         │                                  │
         │ PubSub.broadcast/3               │ phoenix JS client
         ▼                                  ▼
   AuctionApi.PubSub  ◄──────────►  AuctionChannel process
   (server-side bus)                 (one per connected client)
                                            │
                                            │ push/3
                                            ▼
                                     WebSocket to browser
```

**Two broadcast paths:**
1. **Client-initiated** (auction created, bid placed) — channel receives `handle_in`, calls context/GenServer, then `broadcast!/3` to all clients on the topic
2. **Server-initiated** (auction closed) — GenServer timer fires, calls `PubSub.broadcast/3` directly, channel processes receive via `handle_info/2` and push to their clients

### 1. UserSocket — WebSocket entry point

```elixir
# lib/auction_api_web/channels/user_socket.ex
defmodule AuctionApiWeb.UserSocket do
  use Phoenix.Socket

  channel "auction:lobby", AuctionApiWeb.AuctionChannel

  @impl true
  def connect(%{"user_id" => user_id}, socket, _connect_info) do
    {:ok, assign(socket, :user_id, user_id)}
  end

  def connect(_params, _socket, _connect_info), do: :error

  @impl true
  def id(socket), do: "user_socket:#{socket.assigns.user_id}"
end
```

**What this does:**
- `channel "auction:lobby"` — routes the fixed lobby topic to AuctionChannel. Since only one auction runs at a time, there's no need for dynamic topic routing
- `connect/3` — called once when the browser opens the WebSocket. Grabs `user_id` from params and stores it in socket assigns — every subsequent channel message knows who sent it
- `id/1` — unique socket identifier. Enables force-disconnect via `AuctionApiWeb.Endpoint.broadcast("user_socket:#{id}", "disconnect", %{})`

**Why `user_id` in connect params (not a token):** The prompt has no auth requirement. For a real system you'd pass a signed token and verify it here. For this interview scope, passing the user ID directly is sufficient — acknowledge the shortcut verbally.

### 2. Wire socket into Endpoint

Add to `endpoint.ex` (before the static plug):

```elixir
socket "/socket", AuctionApiWeb.UserSocket,
  websocket: [check_origin: false],
  longpoll: false
```

**`check_origin: false`** because the React client runs on a different port (Next.js dev server vs Phoenix). In production, you'd set `check_origin: ["//yourdomain.com"]`.

### 3. AuctionChannel — the core real-time module

```elixir
# lib/auction_api_web/channels/auction_channel.ex
defmodule AuctionApiWeb.AuctionChannel do
  use AuctionApiWeb, :channel

  alias AuctionApi.Auctions

  # --- Join: client connects to "auction:lobby" ---
  @impl true
  def join("auction:lobby", _params, socket) do
    # Subscribe to a separate PubSub topic for GenServer events (auction close).
    # Can't reuse "auction:lobby" — broadcast!/3 already uses it internally,
    # which would cause duplicate Phoenix.Socket.Broadcast messages and crash
    # on missing handle_out/3.
    Phoenix.PubSub.subscribe(AuctionApi.PubSub, "auction:events")
    send(self(), :after_join)
    {:ok, socket}
  end

  # --- After join: push current state to this client only ---
  @impl true
  def handle_info(:after_join, socket) do
    case Auctions.get_current_auction() do
      {:ok, state} ->
        push(socket, "auction_state", serialize_state(state, socket.assigns.user_id))
        {:noreply, socket}

      {:error, :not_found} ->
        push(socket, "auction_state", %{status: "no_active_auction"})
        {:noreply, socket}
    end
  end

  # --- Client pushes "create_auction" ---
  @impl true
  def handle_in("create_auction", %{"item_name" => item_name}, socket) do
    case Auctions.start_auction(socket.assigns.user_id, item_name) do
      {:ok, state} ->
        # Broadcast to ALL clients — everyone sees the new auction.
        # Send raw data, not per-user serialized state — broadcast payload
        # must be the same for all recipients. Each client derives
        # "is this my auction?" from auctioneer_id locally.
        broadcast!(socket, "auction_started", %{
          id: state.id,
          item_name: state.item_name,
          auctioneer_id: state.auctioneer_id,
          current_bid: state.current_bid,
          current_bidder_id: state.current_bidder_id,
          closes_at: DateTime.to_iso8601(state.closes_at),
          status: to_string(state.status)
        })
        {:reply, {:ok, %{message: "Auction started", id: state.id}}, socket}

      {:error, :already_started} ->
        {:reply, {:error, %{reason: "An auction is already running"}}, socket}
    end
  end

  # --- Client pushes "place_bid" ---
  @impl true
  def handle_in("place_bid", _payload, socket) do
    case Auctions.place_bid(socket.assigns.user_id) do
      {:ok, bid_data} ->
        # Broadcast to ALL clients on this topic (including sender)
        broadcast!(socket, "new_bid", %{
          amount: bid_data.amount,
          bidder_id: bid_data.user_id
        })
        {:reply, {:ok, %{message: "Bid placed", amount: bid_data.amount}}, socket}

      {:error, reason} ->
        {:reply, {:error, %{reason: to_string(reason)}}, socket}
    end
  end

  # --- PubSub broadcast from GenServer: auction closed ---
  @impl true
  def handle_info({:auction_closed, payload}, socket) do
    push(socket, "auction_closed", %{
      winner_id: payload.winner_id,
      winning_bid: payload.winning_bid,
      item_name: payload.item_name
    })
    {:noreply, socket}
  end

  # --- Helpers ---

  defp serialize_state(state, _user_id) do
    %{
      id: state.id,
      item_name: state.item_name,
      auctioneer_id: state.auctioneer_id,
      current_bid: state.current_bid,
      current_bidder_id: state.current_bidder_id,
      closes_at: DateTime.to_iso8601(state.closes_at),
      status: to_string(state.status)
    }
  end
end
```

**Why `serialize_state` sends raw IDs instead of pre-computed booleans:** The original version sent `is_highest_bidder` (computed per-user via `push/3`). The updated version sends `current_bidder_id` and `auctioneer_id` instead. This means the `auction_state` payload on join is now the same shape as the `auction_started` broadcast payload — one shape to handle on the client, not two. The client derives `isHighestBidder` and `isAuctioneer` locally from `current_bidder_id === userId` and `auctioneer_id === userId`.

The `user_id` parameter is kept (as `_user_id`) so the function signature stays consistent with `push/3`'s per-client context — if we ever need per-user fields again, the plumbing is there.

**Callback reference:**

| Callback | Triggered by | Direction | Purpose |
|---|---|---|---|
| `join/3` | Client calls `channel.join()` | client → server | Subscribe to PubSub topic, push initial state |
| `handle_in/3` | Client calls `channel.push("event")` | client → server | Create auction, place bids |
| `handle_info/2` | PubSub broadcast or `send(self(), ...)` | server → channel | Relay GenServer events to client |

**Response methods:**

| Method | Recipient | Use case |
|---|---|---|
| `push/3` | Only this client | Initial state on join, server-originated events |
| `reply/3` | Only this client, as response to their push | Auction created / bid confirmation |
| `broadcast!/3` | All clients on the topic (including sender) | New auction started, new bid placed |

**Why `send(self(), :after_join)` instead of pushing directly in `join/3`:** `join/3` must return `{:ok, socket}` before the channel is fully set up. Pushing in `join` can race with the client's `join().receive("ok")` handler. The `send(self(), :after_join)` pattern defers the push to after the join completes — the message lands in the channel process mailbox and is handled in order.

**Why `broadcast!` for bids and auction creation but `push` for auction_closed:** Bids and auction creation originate from a client message (`handle_in`), so `broadcast!/3` is available — it sends to all clients on the topic. Auction close originates from the GenServer timer (no client involved), so it arrives via PubSub → `handle_info` — each channel process pushes to its own client independently.

### 4. GenServer broadcasts (updates to Section 1)

The GenServer's `handle_call` for bids and `handle_info` for close need to broadcast:

```elixir
# In Server — successful bid handler
def handle_call({:place_bid, user_id}, _from, %{status: :open} = state) do
  next_amount = next_bid_amount(state.current_bid)
  new_state = %{state | current_bid: next_amount, current_bidder_id: user_id}

  # No PubSub broadcast here — the Channel's handle_in does broadcast!/3 after
  # receiving the {:ok, bid_data} reply. Avoids double-broadcasting.

  {:reply, {:ok, %{amount: next_amount, user_id: user_id}}, new_state}
end

# In Server — timer fires
def handle_info(:close_auction, state) do
  # 1. Broadcast to all connected clients via PubSub
  # Broadcast on "auction:events" — separate from the channel topic "auction:lobby".
  # Channel's broadcast!/3 uses "auction:lobby" internally; subscribing to the same
  # topic would cause duplicate messages and a missing handle_out/3 crash.
  Phoenix.PubSub.broadcast(AuctionApi.PubSub, "auction:events", {
    :auction_closed,
    %{
      winner_id: state.current_bidder_id,
      winning_bid: state.current_bid,
      item_name: state.item_name
    }
  })

  # 2. Stop the process — frees the Registry key so a new auction can start
  #    No DB write needed here: auction row was persisted in init/1,
  #    bids were persisted synchronously in handle_call. DB is already complete.
  {:stop, :normal, state}
end
```

**Why `{:stop, :normal, state}`:** Terminates the GenServer cleanly. This frees the `:active_auction` Registry key, allowing a new auction to start. Without this, the closed auction holds the key forever and blocks all future auctions. `:normal` exit means the `:temporary` DynamicSupervisor won't attempt a restart.

**Why bids and auction creation don't use PubSub directly:** Both flows follow the same pattern: client pushes → channel `handle_in` → context/GenServer → reply → channel calls `broadcast!/3`. The channel already has a built-in broadcast path. Adding a PubSub broadcast would cause every client to receive the event twice (once from `broadcast!`, once from PubSub `handle_info`).

**Why close uses PubSub directly:** The timer fires inside the GenServer — no channel is involved. `PubSub.broadcast/3` is the only way to reach the channel processes. Each channel process receives the `{:auction_closed, payload}` tuple in its `handle_info` and pushes to its client.

### 5. Client-Side Socket (React/Next.js)

Install the `phoenix` npm package (provides the JS socket client):

```bash
cd auction-client && npm install phoenix
```

```typescript
// lib/socket.ts
import { Socket, Channel } from "phoenix"

let socket: Socket | null = null
let channel: Channel | null = null

export function connectToAuction(
  userId: string,
  callbacks: {
    onState: (state: AuctionState) => void
    onAuctionStarted: (auction: AuctionData) => void
    onNewBid: (bid: BidData) => void
    onClosed: (result: AuctionResult) => void
  }
) {
  // 1. Open WebSocket — calls UserSocket.connect/3
  socket = new Socket("ws://localhost:4000/socket", {
    params: { user_id: userId }
  })
  socket.connect()

  // 2. Join fixed lobby topic — calls AuctionChannel.join/3
  channel = socket.channel("auction:lobby")

  // 3. Listen for server events
  channel.on("auction_state", callbacks.onState)           // pushed in after_join
  channel.on("auction_started", callbacks.onAuctionStarted) // broadcast when auction created
  channel.on("new_bid", callbacks.onNewBid)                 // broadcast on each bid
  channel.on("auction_closed", callbacks.onClosed)          // pushed when timer fires

  // 4. Join the channel
  channel.join()
    .receive("ok", () => console.log("joined auction"))
    .receive("error", (resp) => console.error("join failed", resp))

  return channel
}

export function createAuction(channel: Channel, itemName: string): Promise<{ok: boolean, data: any}> {
  return new Promise((resolve) => {
    channel.push("create_auction", { item_name: itemName })
      .receive("ok", (resp) => resolve({ ok: true, data: resp }))
      .receive("error", (resp) => resolve({ ok: false, data: resp }))
  })
}

export function placeBid(channel: Channel): Promise<{ok: boolean, data: any}> {
  return new Promise((resolve) => {
    channel.push("place_bid", {})
      .receive("ok", (resp) => resolve({ ok: true, data: resp }))
      .receive("error", (resp) => resolve({ ok: false, data: resp }))
  })
}

export function disconnect() {
  channel?.leave()
  socket?.disconnect()
}
```

**Key points:**
- `channel.push("create_auction", { item_name })` — only sends the item name. The server knows the user from socket assigns and generates the auction ID.
- `channel.push("place_bid", {})` — sends no payload. Server knows the user and calculates the bid amount. Server-authoritative bidding.
- `.receive("ok"/"error")` — maps to the `{:reply, {:ok, ...}}` / `{:reply, {:error, ...}}` from `handle_in`. This is the caller's confirmation.
- `channel.on("event", callback)` — listens for `push/3` and `broadcast!/3` from the server. This is how ALL clients (including the sender) get state updates.

### Tests for the Channel

```elixir
defmodule AuctionApiWeb.AuctionChannelTest do
  use AuctionApiWeb.ChannelCase

  alias AuctionApi.Auction.Server

  setup do
    start_supervised!({Registry, keys: :unique, name: AuctionApi.Auction.Registry})
    start_supervised!({DynamicSupervisor, name: AuctionApi.Auction.Supervisor, strategy: :one_for_one})

    {:ok, _, socket} =
      AuctionApiWeb.UserSocket
      |> socket("user:user-1", %{user_id: "user-1"})
      |> subscribe_and_join(AuctionApiWeb.AuctionChannel, "auction:lobby")

    %{socket: socket}
  end

  # --- Join (no active auction) ---

  test "sends no_active_auction state when no auction exists", %{socket: _socket} do
    assert_push "auction_state", %{status: "no_active_auction"}
  end

  # --- Create Auction ---

  test "create_auction replies with ok and broadcasts", %{socket: socket} do
    ref = push(socket, "create_auction", %{"item_name" => "Rare Painting"})
    assert_reply ref, :ok, %{message: "Auction started"}
    assert_broadcast "auction_started", %{
      item_name: "Rare Painting",
      auctioneer_id: "user-1",
      current_bid: 0,
      status: "open"
    }
  end

  test "create_auction fails if auction already running", %{socket: socket} do
    push(socket, "create_auction", %{"item_name" => "First Item"})
    # Wait for GenServer to start
    assert_reply _, :ok, _

    ref = push(socket, "create_auction", %{"item_name" => "Second Item"})
    assert_reply ref, :error, %{reason: "An auction is already running"}
  end

  # --- Bidding (requires an active auction) ---

  describe "with active auction" do
    setup %{socket: socket} do
      ref = push(socket, "create_auction", %{"item_name" => "Test Item"})
      assert_reply ref, :ok, _
      # Drain the auction_started broadcast
      assert_broadcast "auction_started", _
      :ok
    end

    test "place_bid replies with ok and broadcasts", %{socket: socket} do
      # user-1 is the auctioneer, so we need a second user to bid
      {:ok, _, socket2} =
        AuctionApiWeb.UserSocket
        |> socket("user:user-2", %{user_id: "user-2"})
        |> subscribe_and_join(AuctionApiWeb.AuctionChannel, "auction:lobby")

      ref = push(socket2, "place_bid", %{})
      assert_reply ref, :ok, %{amount: 1}
      assert_broadcast "new_bid", %{amount: 1, bidder_id: "user-2"}
    end

    test "auctioneer cannot bid on own auction", %{socket: socket} do
      ref = push(socket, "place_bid", %{})
      assert_reply ref, :error, %{reason: "auctioneer_cannot_bid"}
    end

    test "place_bid on closed auction replies with error", %{socket: socket} do
      [{pid, _}] = Registry.lookup(AuctionApi.Auction.Registry, :active_auction)
      send(pid, :close_auction)
      Process.sleep(50) # Allow GenServer to process and terminate

      # Need a non-auctioneer socket
      {:ok, _, socket2} =
        AuctionApiWeb.UserSocket
        |> socket("user:user-2", %{user_id: "user-2"})
        |> subscribe_and_join(AuctionApiWeb.AuctionChannel, "auction:lobby")

      ref = push(socket2, "place_bid", %{})
      assert_reply ref, :error, %{reason: "no_active_auction"}
    end
  end

  # --- Auction Close ---

  test "auction_closed is pushed when GenServer timer fires", %{socket: socket} do
    push(socket, "create_auction", %{"item_name" => "Test Item"})
    assert_reply _, :ok, _

    [{pid, _}] = Registry.lookup(AuctionApi.Auction.Registry, :active_auction)
    send(pid, :close_auction)

    assert_push "auction_closed", %{
      winner_id: nil,
      winning_bid: 0,
      item_name: "Test Item"
    }
  end
end
```

**Test helpers from `ChannelCase`:**
- `socket/3` — creates a test socket with assigns
- `subscribe_and_join/3` — joins the channel and subscribes to broadcasts
- `push/3` — simulates a client push
- `assert_reply` — asserts the reply to a push
- `assert_push` — asserts a `push/3` was sent to the client
- `assert_broadcast` — asserts a `broadcast!/3` was sent to the topic

**Test structure change:** The setup no longer pre-creates an auction. Tests for bidding create one first via the channel (`push(socket, "create_auction", ...)`), which exercises the full flow. The "no active auction" test verifies the join behavior when nothing is running.

---

## 5. Frontend (React/Next.js)

### What's Already Scaffolded

- **Next.js 14** with Pages Router, TypeScript, Tailwind CSS
- **Apollo Client** in `_app.tsx` — HTTP-only, pointing at a remote URL (needs localhost)
- **`pages/index.tsx`** — static template with Create User form, Create Auction form, and a hardcoded auction card. Zero event handlers, no state, all values hardcoded
- **No `phoenix` package** — the WebSocket client needs to be installed
- **No hooks, no lib, no types** — all to be created

The page prompt says: _"Connect the API you've built to make the below UI functional."_ The structure exists; we're wiring it to real data.

### Install Dependencies

```bash
cd auction-client && npm install phoenix
```

The `phoenix` npm package provides the JS `Socket` and `Channel` classes that speak Phoenix's WebSocket protocol (heartbeats, reconnection, `push`/`receive` replies, channel multiplexing). A raw `WebSocket` would need all of that reimplemented. The package is ~15KB gzipped.

### File Structure

```
auction-client/
├── pages/
│   ├── index.tsx          # Main page — conditional rendering by phase
│   ├── _app.tsx           # Apollo provider (update URI to localhost)
│   └── _document.tsx      # Unchanged
├── lib/
│   ├── graphql.ts         # createUser mutation definition
│   └── types.ts           # TypeScript interfaces for all payloads
└── hooks/
    ├── useAuction.ts      # Socket + channel + state machine
    └── useCountdown.ts    # Countdown timer from closes_at
```

**No components directory.** For a timed interview, conditional rendering in one page is faster to build and easier to follow than extracting components. Mention componentization as a follow-up if time permits.

### Server Event Reference

The frontend consumes these channel events. This table is the contract between frontend and backend:

| Event | Direction | Trigger | Payload |
|---|---|---|---|
| `auction_state` | server → one client | After channel join | `{ id, item_name, auctioneer_id, current_bid, current_bidder_id, closes_at, status }` or `{ status: "no_active_auction" }` |
| `auction_started` | server → all clients | `create_auction` push | `{ id, item_name, auctioneer_id, current_bid, current_bidder_id, closes_at, status }` |
| `new_bid` | server → all clients | `place_bid` push | `{ amount, bidder_id }` |
| `auction_closed` | server → one client | GenServer timer fires | `{ winner_id, winning_bid, item_name }` |

**Replies** (to the pushing client only):

| Push | Success Reply | Error Reply |
|---|---|---|
| `create_auction` | `{ message, id }` | `{ reason }` |
| `place_bid` | `{ message, amount }` | `{ reason }` |

**Required update to Section 4:** `serialize_state/2` needs `auctioneer_id` and `current_bidder_id` added — the frontend needs both to derive `isAuctioneer` and `isHighestBidder`:

```elixir
defp serialize_state(state, _user_id) do
  %{
    id: state.id,
    item_name: state.item_name,
    auctioneer_id: state.auctioneer_id,
    current_bid: state.current_bid,
    current_bidder_id: state.current_bidder_id,
    closes_at: DateTime.to_iso8601(state.closes_at),
    status: to_string(state.status)
  }
end
```

Dropped `is_highest_bidder` — the client derives it from `current_bidder_id === userId`. One less field to maintain, and it makes the broadcast and push payloads the same shape.

**Backend assumption:** When `get_current_auction/0` returns a closed auction from DB (GenServer not running), the channel must derive `current_bid` and `current_bidder_id` from the preloaded bids before serializing. The Ecto `Auction` struct doesn't have these fields natively — they come from `Enum.max_by(auction.bids, & &1.amount)`. This normalization happens in the channel or context, not the frontend.

### Types

```typescript
// lib/types.ts

/** Phases of the UI state machine */
export type Phase =
  | "idle"            // No user yet — show Create User form
  | "connecting"      // User created, socket connecting
  | "no_auction"      // Connected, no active auction — show Create Auction form
  | "auction_open"    // Live auction in progress
  | "auction_closed"  // Auction ended — show result + Create Auction form

/** Live auction data (from auction_state or auction_started events) */
export interface AuctionData {
  id: string
  itemName: string
  auctioneerId: string
  currentBid: number
  currentBidderId: string | null
  closesAt: string // ISO 8601
}

/** Auction result (from auction_closed event) */
export interface AuctionResult {
  winnerId: string | null
  winningBid: number
  itemName: string
}

/** Feedback toast shown after actions */
export interface Feedback {
  type: "success" | "error"
  message: string
}
```

### State Machine

```
                    createUser()
    ┌─────────┐  ───────────────►  ┌──────────────┐
    │  idle    │                    │  connecting   │
    └─────────┘                    └──────┬───────┘
                                          │ channel.join()
                                          │ receives auction_state
                                          ▼
                              ┌─── status? ───┐
                              │               │
                              ▼               ▼
                     ┌──────────────┐  ┌──────────────┐
                     │  no_auction  │  │ auction_open  │◄── new_bid
                     └──────┬───────┘  └──────┬───────┘    (updates bid)
                            │                 │
                  auction_started        auction_closed
                            │                 │
                            │                 ▼
                            │         ┌──────────────┐
                            └────────►│auction_closed │
                                      └──────┬───────┘
                                             │
                              auction_started│ (new auction)
                                             └──► auction_open
```

| Phase | Visible UI | Available Actions |
|---|---|---|
| `idle` | Create User form | Enter name, click Save |
| `connecting` | Loading indicator | None (transitional) |
| `no_auction` | User greeting + Create Auction form | Enter item name, click Save |
| `auction_open` | Auction card: item, bid, bidder, timer, bid button | Click Bid (non-auctioneers only) |
| `auction_closed` | Result card + Create Auction form | Start a new auction |

### Apollo Config (`pages/_app.tsx`)

```typescript
import "@/styles/globals.css";
import type { AppProps } from "next/app";
import { ApolloClient, InMemoryCache, ApolloProvider } from "@apollo/client";

const client = new ApolloClient({
  uri: "http://localhost:4000/api",  // ← local Phoenix endpoint
  cache: new InMemoryCache(),
});

export default function App({ Component, pageProps }: AppProps) {
  return (
    <ApolloProvider client={client}>
      <Component {...pageProps} />
    </ApolloProvider>
  );
}
```

Only change: `uri` points to localhost. Apollo is used for exactly one operation (`createUser`). No WebSocket link needed — all real-time goes through Phoenix Channels, not GraphQL subscriptions.

**Why keep Apollo at all?** The scaffolding already has it, and ripping it out to use `fetch` costs interview time for no benefit. One `useMutation` call is clean enough. Mention during interview: "In production I'd evaluate whether Apollo's bundle size is justified for a single mutation."

### GraphQL Operation

```typescript
// lib/graphql.ts
import { gql } from "@apollo/client"

export const CREATE_USER = gql`
  mutation CreateUser($name: String!) {
    createUser(name: $name) {
      id
      name
    }
  }
`
```

### `useCountdown` Hook

```typescript
// hooks/useCountdown.ts
import { useState, useEffect } from "react"

/**
 * Countdown timer derived from a server-provided ISO 8601 closes_at timestamp.
 * Re-renders every second. Returns formatted string and expired flag.
 */
export function useCountdown(closesAt: string | null) {
  const [now, setNow] = useState(Date.now())

  useEffect(() => {
    if (!closesAt) return
    const interval = setInterval(() => setNow(Date.now()), 1000)
    return () => clearInterval(interval)
  }, [closesAt])

  if (!closesAt) return { display: "--:--", isExpired: true }

  const diff = Math.max(0, new Date(closesAt).getTime() - now)
  const totalSeconds = Math.ceil(diff / 1000)
  const mins = Math.floor(totalSeconds / 60)
  const secs = totalSeconds % 60

  return {
    display: `${mins}:${secs.toString().padStart(2, "0")}`,
    isExpired: diff <= 0,
  }
}
```

**Why `Math.ceil`:** At 29.3 seconds remaining, we show `0:30`, not `0:29`. Rounding up feels right — the auction is still open for another tick.

**Why `setNow(Date.now())` instead of decrementing a counter:** Decrementing drifts. If `setInterval` fires late (tab backgrounded, GC pause), a decrement-based counter misses time. Reading `Date.now()` on each tick always reflects wall-clock reality.

**Clock drift:** This trusts the client's system clock. If the client is 5 seconds behind, the countdown runs 5 seconds long. For a 30-second auction, acceptable. A production fix: have the server send `server_time` on join, compute the offset, and adjust `Date.now()` reads. Not worth the complexity here — the server is authoritative regardless (bids are validated against server time, not client time).

### `useAuction` Hook

The core of the frontend. Manages the entire lifecycle: user creation → socket connection → channel events → UI state.

```typescript
// hooks/useAuction.ts
import { useState, useRef, useCallback, useEffect } from "react"
import { useMutation } from "@apollo/client"
import { Socket, Channel } from "phoenix"
import { CREATE_USER } from "@/lib/graphql"
import type { Phase, AuctionData, AuctionResult, Feedback } from "@/lib/types"

export function useAuction() {
  // --- State ---
  const [phase, setPhase] = useState<Phase>("idle")
  const [userId, setUserId] = useState<string | null>(null)
  const [userName, setUserName] = useState<string | null>(null)
  const [auction, setAuction] = useState<AuctionData | null>(null)
  const [result, setResult] = useState<AuctionResult | null>(null)
  const [feedback, setFeedback] = useState<Feedback | null>(null)

  // --- Refs (mutable, no re-renders) ---
  const socketRef = useRef<Socket | null>(null)
  const channelRef = useRef<Channel | null>(null)

  // --- Apollo mutation ---
  const [createUserMutation] = useMutation(CREATE_USER)

  // ────────────────────────────────────────────
  // Action: Create user → connect socket → join channel
  // ────────────────────────────────────────────
  const createUser = useCallback(async (name: string) => {
    // Guard: don't create a second socket on double-click
    if (socketRef.current) return

    try {
      const { data } = await createUserMutation({ variables: { name } })
      const user = data.createUser
      setUserId(user.id)
      setUserName(user.name)
      setPhase("connecting")

      // 1. Open WebSocket → calls UserSocket.connect/3
      const socket = new Socket("ws://localhost:4000/socket", {
        params: { user_id: user.id },
      })
      socket.connect()
      socketRef.current = socket

      // 2. Create channel (register listeners BEFORE join — see note below)
      const channel = socket.channel("auction:lobby")
      channelRef.current = channel

      // 3. Register channel event listeners

      channel.on("auction_state", (payload: any) => {
        if (payload.status === "no_active_auction") {
          setPhase("no_auction")
        } else if (payload.status === "open") {
          setAuction({
            id: payload.id,
            itemName: payload.item_name,
            auctioneerId: payload.auctioneer_id,
            currentBid: payload.current_bid,
            currentBidderId: payload.current_bidder_id,
            closesAt: payload.closes_at,
          })
          setPhase("auction_open")
        } else {
          // Closed auction from DB — show result
          setResult({
            winnerId: payload.current_bidder_id,
            winningBid: payload.current_bid,
            itemName: payload.item_name,
          })
          setPhase("auction_closed")
        }
      })

      channel.on("auction_started", (payload: any) => {
        setAuction({
          id: payload.id,
          itemName: payload.item_name,
          auctioneerId: payload.auctioneer_id,
          currentBid: payload.current_bid,
          currentBidderId: payload.current_bidder_id,
          closesAt: payload.closes_at,
        })
        setResult(null)
        setFeedback(null)
        setPhase("auction_open")
      })

      channel.on("new_bid", (payload: any) => {
        setAuction((prev) =>
          prev
            ? {
                ...prev,
                currentBid: payload.amount,
                currentBidderId: payload.bidder_id,
              }
            : null
        )
      })

      channel.on("auction_closed", (payload: any) => {
        setResult({
          winnerId: payload.winner_id,
          winningBid: payload.winning_bid,
          itemName: payload.item_name,
        })
        setAuction(null)
        setPhase("auction_closed")
      })

      // 4. Join the channel
      channel
        .join()
        .receive("ok", () => console.log("Joined auction:lobby"))
        .receive("error", (resp: any) => {
          console.error("Join failed:", resp)
          setFeedback({ type: "error", message: "Failed to join auction channel" })
        })
    } catch {
      setFeedback({ type: "error", message: "Failed to create user" })
    }
  }, [createUserMutation])

  // ────────────────────────────────────────────
  // Action: Start a new auction
  // ────────────────────────────────────────────
  const createAuction = useCallback((itemName: string) => {
    channelRef.current
      ?.push("create_auction", { item_name: itemName })
      .receive("ok", () => {
        setFeedback({ type: "success", message: "Auction started!" })
      })
      .receive("error", (resp: any) => {
        setFeedback({ type: "error", message: resp.reason })
      })
  }, [])

  // ────────────────────────────────────────────
  // Action: Place a bid
  // ────────────────────────────────────────────
  const placeBid = useCallback(() => {
    channelRef.current
      ?.push("place_bid", {})
      .receive("ok", (resp: any) => {
        setFeedback({ type: "success", message: `Bid placed: $${resp.amount}` })
      })
      .receive("error", (resp: any) => {
        setFeedback({ type: "error", message: resp.reason })
      })
  }, [])

  // ────────────────────────────────────────────
  // Cleanup on unmount
  // ────────────────────────────────────────────
  useEffect(() => {
    return () => {
      channelRef.current?.leave()
      socketRef.current?.disconnect()
    }
  }, [])

  // ────────────────────────────────────────────
  // Derived state
  // ────────────────────────────────────────────
  const isAuctioneer = auction?.auctioneerId === userId
  const isHighestBidder = auction?.currentBidderId === userId

  return {
    phase,
    userId,
    userName,
    auction,
    result,
    feedback,
    isAuctioneer,
    isHighestBidder,
    createUser,
    createAuction,
    placeBid,
    clearFeedback: useCallback(() => setFeedback(null), []),
  }
}
```

**Key decisions in this hook:**

**Why `useRef` for socket/channel:** These are imperative objects with their own lifecycle (open/close, event listeners). Storing them in `useState` would cause unnecessary re-renders on assignment and risk stale closures. Refs hold the reference without triggering renders — we read them imperatively in `createAuction` and `placeBid`.

**Why socket creation lives inside `createUser` (not a `useEffect`):** We can't open the socket until we have a `userId`, which doesn't exist until the mutation resolves. An effect like `useEffect(() => { if (userId) connect() }, [userId])` adds an extra render cycle for the same result. Doing it inline in the callback is simpler and runs immediately after we get the user ID.

**Why `channel.on` before `channel.join`:** The server pushes `auction_state` in `:after_join` — which fires right after the join succeeds. If we registered listeners *after* calling `.join()`, there's a window where the push arrives before the listener exists and the event is dropped. Registering first guarantees we catch every server event.

**Why individual `useState` calls instead of `useReducer`:** Five independent state fields is around the break-even point. Below that, `useState` is clearer and easier to follow. Above ~7 fields with complex interdependent transitions, `useReducer` wins. We're at the boundary — either works. `useState` was chosen for directness; `useReducer` is a valid alternative if the state transitions feel hard to follow.

**Double-click guard on `createUser`:** `if (socketRef.current) return` prevents creating a second socket if the user clicks "Save" twice before the mutation resolves. Without this, you get two sockets, two channels, double events.

**`setAuction` functional update in `new_bid`:** `setAuction(prev => ...)` uses the previous state, not a stale closure value. Without this, rapid successive `new_bid` events could clobber each other because each handler closure captured the `auction` value at registration time (which never changes — it's the initial `null`). Functional updates always read the latest state from React's internal queue.

**No optimistic UI for bids:** When the user clicks "Bid," we wait for the server reply before showing confirmation. We don't optimistically increment the bid amount because: (1) the server computes the bid amount — the client doesn't know it in advance, (2) the bid might be rejected (auction closed, already highest bidder), (3) the `new_bid` broadcast arrives within milliseconds anyway, updating the UI. The feedback toast (`"Bid placed: $110"`) from the `.receive("ok")` handler is the confirmation the spec requires.

### Page Implementation (`pages/index.tsx`)

```typescript
import { useState } from "react"
import { useAuction } from "@/hooks/useAuction"
import { useCountdown } from "@/hooks/useCountdown"

export default function Home() {
  const {
    phase, userId, userName, auction, result, feedback,
    isAuctioneer, isHighestBidder,
    createUser, createAuction, placeBid, clearFeedback,
  } = useAuction()

  const { display: countdown, isExpired } = useCountdown(
    auction?.closesAt ?? null
  )

  // --- Local form state ---
  const [nameInput, setNameInput] = useState("")
  const [itemInput, setItemInput] = useState("")

  return (
    <div className="mx-auto max-w-7xl px-4 pt-4 sm:px-6 lg:px-8">
      <div className="mx-auto max-w-3xl">
        <h1 className="text-3xl font-bold py-4">Auction</h1>

        {/* ── Feedback toast ── */}
        {feedback && (
          <div
            className={`mb-4 rounded-md p-4 ${
              feedback.type === "success"
                ? "bg-green-50 text-green-800"
                : "bg-red-50 text-red-800"
            }`}
          >
            <div className="flex justify-between">
              <p className="text-sm">{feedback.message}</p>
              <button
                onClick={clearFeedback}
                className="text-sm font-medium underline"
              >
                Dismiss
              </button>
            </div>
          </div>
        )}

        {/* ── Phase: idle — Create User ── */}
        {phase === "idle" && (
          <form
            onSubmit={(e) => {
              e.preventDefault()
              createUser(nameInput)
            }}
            className="space-y-12"
          >
            <div className="border-b border-gray-900/10 pb-12">
              <h2 className="text-base font-semibold leading-7 text-gray-900">
                Create User
              </h2>
              <div className="mt-4 grid grid-cols-1 gap-x-6 gap-y-8 sm:grid-cols-6">
                <div className="sm:col-span-3">
                  <label
                    htmlFor="name"
                    className="block text-sm font-medium leading-6 text-gray-900"
                  >
                    Name
                  </label>
                  <div className="mt-2">
                    <input
                      type="text"
                      id="name"
                      value={nameInput}
                      onChange={(e) => setNameInput(e.target.value)}
                      required
                      className="block w-full rounded-md border-0 py-1.5 text-gray-900 shadow-sm ring-1 ring-inset ring-gray-300 placeholder:text-gray-400 focus:ring-2 focus:ring-inset focus:ring-indigo-600 sm:text-sm sm:leading-6"
                    />
                  </div>
                </div>
              </div>
            </div>
            <div className="flex items-center justify-end gap-x-6">
              <button
                type="submit"
                className="rounded-md bg-indigo-600 px-3 py-2 text-sm font-semibold text-white shadow-sm hover:bg-indigo-500"
              >
                Save
              </button>
            </div>
          </form>
        )}

        {/* ── User greeting (all phases after idle) ── */}
        {userId && (
          <p className="text-sm text-gray-500 py-2">
            Logged in as <strong>{userName}</strong>
          </p>
        )}

        {/* ── Phase: no_auction or auction_closed — Create Auction form ── */}
        {(phase === "no_auction" || phase === "auction_closed") && (
          <form
            onSubmit={(e) => {
              e.preventDefault()
              createAuction(itemInput)
              setItemInput("")
            }}
            className="space-y-12"
          >
            <div className="border-b border-gray-900/10 pb-12">
              <h2 className="text-base font-semibold leading-7 text-gray-900">
                Create Auction
              </h2>
              <div className="mt-4 grid grid-cols-1 gap-x-6 gap-y-8 sm:grid-cols-6">
                <div className="sm:col-span-3">
                  <label
                    htmlFor="item-name"
                    className="block text-sm font-medium leading-6 text-gray-900"
                  >
                    Item Name
                  </label>
                  <div className="mt-2">
                    <input
                      type="text"
                      id="item-name"
                      value={itemInput}
                      onChange={(e) => setItemInput(e.target.value)}
                      required
                      className="block w-full rounded-md border-0 py-1.5 text-gray-900 shadow-sm ring-1 ring-inset ring-gray-300 placeholder:text-gray-400 focus:ring-2 focus:ring-inset focus:ring-indigo-600 sm:text-sm sm:leading-6"
                    />
                  </div>
                </div>
              </div>
            </div>
            <div className="flex items-center justify-end gap-x-6">
              <button
                type="submit"
                className="rounded-md bg-indigo-600 px-3 py-2 text-sm font-semibold text-white shadow-sm hover:bg-indigo-500"
              >
                Save
              </button>
            </div>
          </form>
        )}

        {/* ── Phase: auction_closed — Result card ── */}
        {phase === "auction_closed" && result && (
          <div className="rounded-lg bg-gray-50 p-6 mt-4">
            <h2 className="text-lg font-semibold">
              {result.winnerId
                ? "Auction Complete"
                : "Auction Ended — No Bids"}
            </h2>
            {result.winnerId && (
              <>
                <p className="text-2xl font-bold mt-2">
                  Winning Bid: ${result.winningBid}
                </p>
                <p
                  className={`mt-1 text-lg font-medium ${
                    result.winnerId === userId
                      ? "text-green-600"
                      : "text-gray-600"
                  }`}
                >
                  {result.winnerId === userId
                    ? "You won!"
                    : "You didn't win this time."}
                </p>
              </>
            )}
          </div>
        )}

        {/* ── Phase: auction_open — Live auction card ── */}
        {phase === "auction_open" && auction && (
          <>
            <dl className="mx-auto grid grid-cols-1 gap-px sm:grid-cols-3">
              <div className="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-2 bg-white px-4 py-10 sm:px-6 xl:px-8">
                <dt className="text-sm font-medium leading-6 text-gray-500">
                  Item Name
                </dt>
                <dd className="w-full flex-none text-3xl font-medium leading-10 tracking-tight text-gray-900">
                  {auction.itemName}
                </dd>
              </div>
              <div className="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-2 bg-white px-4 py-10 sm:px-6 xl:px-8">
                <dt className="text-sm font-medium leading-6 text-gray-500">
                  Current Bid
                </dt>
                <dd className="w-full flex-none text-3xl font-medium leading-10 tracking-tight text-gray-900">
                  {auction.currentBid === 0
                    ? "No bids yet"
                    : `$${auction.currentBid}`}
                </dd>
              </div>
              <div className="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-2 bg-white px-4 py-10 sm:px-6 xl:px-8">
                <dt className="text-sm font-medium leading-6 text-gray-500">
                  High Bidder
                </dt>
                <dd
                  className={`w-full flex-none text-3xl font-medium leading-10 tracking-tight ${
                    isHighestBidder ? "text-green-600" : "text-gray-900"
                  }`}
                >
                  {auction.currentBidderId == null
                    ? "—"
                    : isHighestBidder
                    ? "You!"
                    : "Someone else"}
                </dd>
              </div>
            </dl>

            <div className="mt-4 flex items-center justify-end gap-x-6">
              {/* Timer badge */}
              <span className="inline-flex items-center gap-x-1.5 rounded-full px-2 py-1 text-xs font-medium text-gray-900 ring-1 ring-inset ring-gray-200">
                <svg
                  className={`h-1.5 w-1.5 ${
                    isExpired ? "fill-red-500" : "fill-green-500"
                  }`}
                  viewBox="0 0 6 6"
                  aria-hidden="true"
                >
                  <circle cx={3} cy={3} r={3} />
                </svg>
                {countdown}
              </span>

              {/* Bid button — only for non-auctioneers */}
              {!isAuctioneer && (
                <button
                  type="button"
                  onClick={placeBid}
                  disabled={isExpired}
                  className="inline-flex items-center gap-x-2 rounded-md bg-indigo-600 px-3.5 py-2.5 text-sm font-semibold text-white shadow-sm hover:bg-indigo-500 focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-indigo-600 disabled:opacity-50 disabled:cursor-not-allowed"
                >
                  Bid
                </button>
              )}
            </div>

            {/* Auctioneer indicator */}
            {isAuctioneer && (
              <p className="mt-2 text-right text-sm text-gray-500">
                You are the auctioneer — watching bids come in
              </p>
            )}
          </>
        )}
      </div>
    </div>
  )
}
```

**Rendering rules by phase:**

| Phase | Create User | Create Auction | Auction Card | Result Card |
|---|---|---|---|---|
| `idle` | visible | — | — | — |
| `connecting` | — | — | — | — |
| `no_auction` | — | visible | — | — |
| `auction_open` | — | — | visible | — |
| `auction_closed` | — | visible | — | visible |

**Why the Bid button is hidden (not disabled) for the auctioneer:** The prompt says "other non-auctioneer users can hit a button to bid." The button doesn't exist for the auctioneer — it's not their action. Disabling it implies they *could* bid but something prevents it. Hiding it communicates intent clearly.

**Why `currentBid === 0` shows "No bids yet" instead of "$0":** The GenServer starts with `current_bid: 0` meaning no one has bid yet. Displaying "$0" is misleading — it looks like someone bid zero dollars.

**Why the Bid button is disabled when `isExpired`:** The client-side countdown reaching zero doesn't mean the server has closed the auction yet (clock drift). But letting users click a button that will definitely fail is poor UX. The `disabled` state is a cosmetic hint; the server is the real authority. If the bid somehow gets through before the server closes, it's valid.

**High Bidder: "You!" vs "Someone else":** The prompt says users should see "whether that bid is theirs." We don't expose other users' names or IDs — just whether the current user is winning. This satisfies the spec and avoids leaking user data.

### Key Decisions & Trade-offs

**No Context or Redux.** The auction state is consumed by exactly one page. No sibling components share it. Lifting state into Context adds provider/consumer boilerplate for zero benefit. If the app grew to multiple pages or deeply nested components, Context would be the first thing to add.

**No component extraction.** The `index.tsx` has conditional blocks per phase, each ~30-50 lines. Extracting `<CreateUserForm>`, `<AuctionCard>`, `<ResultCard>` would reduce the page to ~40 lines. That's cleaner — but costs interview time for file creation, prop typing, and imports. Build it monolithic first. Extract if time permits or interviewer asks.

**Apollo for one mutation, channels for everything else.** This is an unusual split. Most apps pick one transport. Here, the constraint is structural: the user doesn't exist when we need to make the first request, so there's no socket yet. HTTP for user creation, WebSocket for everything after. The split is motivated by the lifecycle, not a preference.

**Feedback auto-dismiss.** The current implementation requires manual dismiss. A `setTimeout` to auto-clear after 3 seconds would be friendlier. Easy to add:

```typescript
// Inside the receive handlers:
setFeedback({ type: "success", message: `Bid placed: $${resp.amount}` })
setTimeout(() => setFeedback(null), 3000)
```

Left out to keep the hook simpler — add if time permits.
