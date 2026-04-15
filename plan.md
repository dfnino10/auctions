# Auction System — Implementation Plan

Step-by-step build order for a live coding session. Each step produces working, testable code.

**Starting state:** Phoenix 1.7 + Absinthe scaffolded (GraphQL at `/api`), Next.js 14 + Apollo scaffolded (static UI template). No business logic, no migrations, no channels, no schemas.

---

## Phase 1: Data Layer (Ecto Schemas + Migrations)

**Goal:** Database tables exist, schemas compile, changesets validate.

### Step 1.1 — Generate schemas and migrations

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

Each command creates two files: schema module in `lib/` + migration in `priv/repo/migrations/`.

### Step 1.2 — Add relationships to schemas

The generator does NOT create `belongs_to`/`has_many`. Update all three:

**`lib/auction_api/accounts/user.ex`**
- Add `has_many :auctions` (foreign_key: `:auctioneer_id`)
- Add `has_many :bids`
- Changeset: `cast([:name])`, `validate_required([:name])`

**`lib/auction_api/auctions/auction.ex`**
- Add `belongs_to :auctioneer, User`
- Add `has_many :bids`
- Add virtual field: `field :status, Ecto.Enum, values: [:open, :closed], virtual: true, default: :closed`
- Changeset: cast `[:item_name, :auctioneer_id, :closes_at]`, validate_required, foreign_key_constraint

**`lib/auction_api/auctions/bid.ex`**
- Add `belongs_to :auction`
- Add `belongs_to :user`
- Changeset: cast `[:amount, :auction_id, :user_id]`, validate_required, `validate_number(:amount, greater_than: 0)`, foreign_key_constraints

### Step 1.3 — Run migrations

```bash
mix ecto.create && mix ecto.migrate
```

### Step 1.4 — Create context modules

**`lib/auction_api/accounts.ex`** — minimal:
- `create_user(attrs)` — `%User{} |> changeset(attrs) |> Repo.insert()`
- `get_user(id)` — `Repo.get(User, id)`

**`lib/auction_api/auctions.ex`** — will grow in Phase 2:
- `create_auction(attrs)` — insert to DB
- `create_bid(attrs)` — insert to DB
- `get_auction(id)` — `Repo.get` with preloaded bids ordered by `amount desc`

**Checkpoint:** `mix compile` succeeds. Can insert users/auctions/bids via `iex -S mix`.

---

## Phase 2: GenServer (Auction State Machine)

**Goal:** In-memory auction process handles bids, enforces rules, auto-closes after 30s.

### Step 2.1 — Add process infrastructure to supervision tree

**`lib/auction_api/application.ex`** — add two children before `Endpoint`:
```elixir
{Registry, keys: :unique, name: AuctionApi.Auction.Registry},
{DynamicSupervisor, name: AuctionApi.Auction.Supervisor, strategy: :one_for_one},
```

**Why DynamicSupervisor:** Auctions start on demand. Regular Supervisor expects static children at boot.

### Step 2.2 — Create the GenServer

**`lib/auction_api/auction/server.ex`**

**State struct:**
```elixir
defstruct [:id, :item_name, :auctioneer_id, :closes_at, :timer_ref,
           current_bid: 0, current_bidder_id: nil, status: :open]
```

**Client API:**
- `start_auction(attrs)` — `DynamicSupervisor.start_child(Supervisor, {__MODULE__, attrs})`
- `start_link(attrs)` — `GenServer.start_link(__MODULE__, attrs, name: via_tuple())`
- `child_spec(attrs)` — override with `restart: :temporary`
- `place_bid(user_id)` — `GenServer.call(via_tuple(), {:place_bid, user_id})`
- `get_state()` — `GenServer.call(via_tuple(), :get_state)`
- `active?()` — `Registry.lookup(@registry, @active_key) != []`
- `via_tuple()` — `{:via, Registry, {@registry, :active_auction}}`

**Why fixed-key Registry:** Only one auction at a time. `:unique` Registry makes the singleton constraint structural — second `start_link` returns `{:error, {:already_started, pid}}`.

**Why `call` not `cast`:** Prompt requires bid confirmation. `call` blocks until processed and returns `{:ok, bid}` or `{:error, reason}`.

**Why `:temporary` restart:** If GenServer crashes, timer and state are gone. Silent restart with empty state is worse than visible failure. DB has the persisted data.

**Server callbacks:**

`init/1`:
- Calculate `closes_at` = now + 30s
- `Process.send_after(self(), :close_auction, 30_000)`
- Persist auction to DB via context
- Return `{:ok, state}`

`handle_call({:place_bid, _}, _, %{status: :closed})` → `{:error, :auction_closed}`
`handle_call({:place_bid, user_id}, _, %{auctioneer_id: user_id})` → `{:error, :auctioneer_cannot_bid}`
`handle_call({:place_bid, user_id}, _, %{current_bidder_id: user_id})` → `{:error, :already_highest_bidder}`
`handle_call({:place_bid, user_id}, _, %{status: :open})` → compute next amount, persist bid to DB, update state, reply `{:ok, %{amount, user_id}}`

**Pattern match order matters:** closed → auctioneer → already highest → success. Each clause handles one concern.

`handle_call(:get_state, _, state)` → `{:reply, {:ok, state}, state}`

`handle_info(:close_auction, state)`:
- `PubSub.broadcast("auction:events", {:auction_closed, payload})` (separate topic from channel's "auction:lobby" to avoid `broadcast!/3` collision)
- `{:stop, :normal, state}` — frees Registry key so new auction can start

**Why `{:stop, :normal}`:** Terminates cleanly. `:temporary` supervisor won't restart. Without this, closed auction holds the Registry key forever.

### Step 2.3 — Minimum increment algorithm

```elixir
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

**Why `Integer.digits` not `:math.log10`:** Floating point. `:math.log10(1000)` can return `2.999...`, floor gives `2` instead of `3`. Integer digit counting is exact.

**Verification:** 0→1, 9→10, 90→91, 99→100, 100→110, 999→1009, 1000→1100.

### Step 2.4 — Wire GenServer into context

**Update `lib/auction_api/auctions.ex`:**

- `start_auction(auctioneer_id, item_name)` — generate UUID, call `Server.start_auction(attrs)`, return state
- `get_current_auction()` — **dual read path**: Registry lookup → if alive, ask GenServer; if dead, query latest from DB
- `place_bid(user_id)` — guard with `Server.active?()`, then `Server.place_bid(user_id)`

**Design rule:** Channel never calls Server directly — always through context. Context guards every GenServer call behind `active?()`.

### Step 2.5 — GenServer tests

**`test/auction_api/auction/server_test.exs`** — `async: false`

Setup: `start_supervised!` Registry and DynamicSupervisor.

Test groups:
- **Lifecycle:** starts open with no bids, closes_at ~30s from now
- **Auto-close:** `send(pid, :close_auction)` → status becomes `:closed`
- **Bidding:** first bid = $1, sequential bids increment, boundary transitions ($99→$100→$110)
- **Rejections:** closed auction, auctioneer bidding, already highest bidder
- **Concurrency:** `Task.async` two simultaneous bids → both succeed with different amounts
- **Singleton:** second `start_auction` fails, works after first is stopped
- **Unit tests:** `min_increment/1` and `next_bid_amount/1` across all ranges

**Checkpoint:** `mix test` passes. GenServer handles full auction lifecycle.

---

## Phase 3: GraphQL (createUser Only)

**Goal:** Single HTTP mutation to create a user. Everything else will go through channels.

**Why only createUser in GraphQL:** Client needs a user ID to open the WebSocket (`params: { user_id }`). User doesn't exist yet — no socket to push through. HTTP is the only option.

### Step 3.1 — Create schema directory structure

```
lib/auction_api_web/schema/
├── types/user_types.ex
├── mutations/user_mutations.ex
└── resolvers/user_resolver.ex
```

### Step 3.2 — Implement types, mutations, resolver

**`user_types.ex`:**
```elixir
object :user do
  field :id, non_null(:id)
  field :name, non_null(:string)
end
```

**`user_mutations.ex`:**
```elixir
object :user_mutations do
  field :create_user, :user do
    arg :name, non_null(:string)
    resolve(&UserResolver.create_user/3)
  end
end
```

**`user_resolver.ex`:**
- Call `Accounts.create_user(%{name: name})`
- On error, format changeset errors with `traverse_errors` → flat string

### Step 3.3 — Update root schema

**Replace `lib/auction_api_web/schema.ex`:**
- `import_types` for UserTypes and UserMutations
- `query` block: keep a `:health` field (Absinthe requires at least one query)
- `mutation` block: `import_fields :user_mutations`

### Step 3.4 — Test via GraphiQL

```bash
mix phx.server
```

Open `http://localhost:4000/api/graphiql`:
```graphql
mutation { createUser(name: "Alice") { id name } }
```

**Checkpoint:** User created in DB, UUID returned. Router already wired (`/api` → Absinthe.Plug).

---

## Phase 4: Real-Time Layer (Phoenix Channels)

**Goal:** WebSocket connection, channel join pushes current state, bid/create events broadcast to all clients.

### Step 4.1 — Create UserSocket

**`lib/auction_api_web/channels/user_socket.ex`:**
```elixir
use Phoenix.Socket
channel "auction:lobby", AuctionApiWeb.AuctionChannel

def connect(%{"user_id" => user_id}, socket, _connect_info) do
  {:ok, assign(socket, :user_id, user_id)}
end
def connect(_params, _socket, _connect_info), do: :error

def id(socket), do: "user_socket:#{socket.assigns.user_id}"
```

**Why `user_id` in connect params:** No auth requirement in prompt. Real system would use a signed token. Acknowledge the shortcut verbally.

### Step 4.2 — Wire socket into Endpoint

**Add to `lib/auction_api_web/endpoint.ex`** (before static plug):
```elixir
socket "/socket", AuctionApiWeb.UserSocket,
  websocket: [check_origin: false],
  longpoll: false
```

**`check_origin: false`** because React runs on different port.

### Step 4.3 — Create AuctionChannel

**`lib/auction_api_web/channels/auction_channel.ex`:**

**`join("auction:lobby", _, socket)`:**
- `Phoenix.PubSub.subscribe(AuctionApi.PubSub, "auction:events")` (separate topic — can't reuse `"auction:lobby"` because `broadcast!/3` uses it internally, causing duplicate messages and missing `handle_out/3`)
- `send(self(), :after_join)`
- Return `{:ok, socket}`

**Why `send(self(), :after_join)`:** `join/3` must return `{:ok, socket}` before channel is fully set up. Pushing in join races with client's `.receive("ok")` handler.

**`handle_info(:after_join, socket)`:**
- Call `Auctions.get_current_auction()`
- Push `"auction_state"` with serialized state or `%{status: "no_active_auction"}`

**`handle_in("create_auction", %{"item_name" => item_name}, socket)`:**
- Call `Auctions.start_auction(socket.assigns.user_id, item_name)`
- On success: `broadcast!(socket, "auction_started", payload)` → reply `{:ok, ...}`
- On error: reply `{:error, %{reason: "An auction is already running"}}`

**`handle_in("place_bid", _, socket)`:**
- Call `Auctions.place_bid(socket.assigns.user_id)`
- On success: `broadcast!(socket, "new_bid", %{amount, bidder_id})` → reply `{:ok, ...}`
- On error: reply `{:error, %{reason: to_string(reason)}}`

**`handle_info({:auction_closed, payload}, socket)`:**
- `push(socket, "auction_closed", %{winner_id, winning_bid, item_name})`

**Broadcast rules:**
| Method | Recipient | Use case |
|--------|-----------|----------|
| `push/3` | Only this client | Initial state on join, server-originated events |
| `reply/3` | Only this client | Response to their push (confirmation) |
| `broadcast!/3` | All clients on topic | New auction, new bid |

**Why bids use `broadcast!` but close uses `push`:**
- Bids originate from `handle_in` (client push) → `broadcast!` available
- Close originates from GenServer timer (no client) → arrives via PubSub → each channel process pushes to its own client

### Step 4.4 — Channel tests

**`test/auction_api_web/channels/auction_channel_test.exs`:**

Setup: `start_supervised!` Registry + DynamicSupervisor, `subscribe_and_join` as user-1.

Tests:
- Join with no auction → pushes `%{status: "no_active_auction"}`
- `create_auction` → replies `:ok`, broadcasts `"auction_started"`
- Double `create_auction` → second replies `:error`
- `place_bid` by non-auctioneer → replies `:ok`, broadcasts `"new_bid"` with `amount: 1`
- `place_bid` by auctioneer → replies `:error` with `"auctioneer_cannot_bid"`
- `place_bid` on closed auction → replies `:error` with `"no_active_auction"`
- Timer fires → pushes `"auction_closed"` with winner info

**Checkpoint:** `mix test` passes. Full backend complete.

---

## Phase 5: Frontend — Socket & State

**Goal:** React app connects to Phoenix channel, manages state across auction lifecycle.

### Step 5.1 — Install phoenix JS client

```bash
cd auction-client && npm install phoenix
```

Provides `Socket` and `Channel` classes that speak Phoenix's WebSocket protocol (heartbeats, reconnection, push/receive replies).

### Step 5.2 — Update Apollo config

**`pages/_app.tsx`:** Change URI to `http://localhost:4000/api`

### Step 5.3 — Create type definitions

**`lib/types.ts`:**
```typescript
export type Phase = "idle" | "connecting" | "no_auction" | "auction_open" | "auction_closed"

export interface AuctionData {
  id: string; itemName: string; auctioneerId: string;
  currentBid: number; currentBidderId: string | null; closesAt: string;
}

export interface AuctionResult {
  winnerId: string | null; winningBid: number; itemName: string;
}

export interface Feedback { type: "success" | "error"; message: string; }
```

### Step 5.4 — Create GraphQL mutation

**`lib/graphql.ts`:**
```typescript
export const CREATE_USER = gql`
  mutation CreateUser($name: String!) {
    createUser(name: $name) { id name }
  }
`
```

### Step 5.5 — Create useCountdown hook

**`hooks/useCountdown.ts`:**
- Takes `closesAt: string | null`
- `setInterval(() => setNow(Date.now()), 1000)`
- Compute diff = `max(0, new Date(closesAt) - now)`
- Return `{ display: "M:SS", isExpired: boolean }`

**Why `Date.now()` not decrementing a counter:** Decrementing drifts when tab is backgrounded. Reading wall clock is always correct.

**Why `Math.ceil`:** At 29.3s remaining, show `0:30` not `0:29`. Auction is still open.

### Step 5.6 — Create useAuction hook

**`hooks/useAuction.ts`** — the core hook. State machine for the entire lifecycle.

**State:**
```typescript
const [phase, setPhase] = useState<Phase>("idle")
const [userId, setUserId] = useState<string | null>(null)
const [userName, setUserName] = useState<string | null>(null)
const [auction, setAuction] = useState<AuctionData | null>(null)
const [result, setResult] = useState<AuctionResult | null>(null)
const [feedback, setFeedback] = useState<Feedback | null>(null)
```

**Refs (no re-renders):**
```typescript
const socketRef = useRef<Socket | null>(null)
const channelRef = useRef<Channel | null>(null)
```

**Why `useRef` for socket/channel:** Imperative objects with own lifecycle. `useState` would cause unnecessary re-renders.

**`createUser(name)` flow:**
1. Guard: `if (socketRef.current) return` — prevents double-click creating two sockets
2. `createUserMutation({ variables: { name } })` → get `user.id`
3. `new Socket("ws://localhost:4000/socket", { params: { user_id } })` → `.connect()`
4. `socket.channel("auction:lobby")` → register all `channel.on()` listeners
5. `channel.join()` → receive ok/error

**Critical: register `channel.on()` BEFORE `channel.join()`** — server pushes `auction_state` in `:after_join` immediately. If listeners registered after join, the push is dropped.

**Channel event handlers:**
- `"auction_state"` → check `status`, set phase to `no_auction`, `auction_open`, or `auction_closed`
- `"auction_started"` → set auction data, clear result/feedback, set phase to `auction_open`
- `"new_bid"` → **functional update** `setAuction(prev => ({...prev, currentBid, currentBidderId}))` — avoids stale closure bug with rapid successive events
- `"auction_closed"` → set result, clear auction, set phase to `auction_closed`

**`createAuction(itemName)`:**
- `channelRef.current?.push("create_auction", { item_name })` → receive ok/error → set feedback

**`placeBid()`:**
- `channelRef.current?.push("place_bid", {})` → receive ok/error → set feedback
- No payload sent. Server knows user from socket assigns, calculates bid amount. Server-authoritative.

**Cleanup:** `useEffect` return → `channel.leave()`, `socket.disconnect()`

**Derived state:**
```typescript
const isAuctioneer = auction?.auctioneerId === userId
const isHighestBidder = auction?.currentBidderId === userId
```

**Returns:** `{ phase, userId, userName, auction, result, feedback, isAuctioneer, isHighestBidder, createUser, createAuction, placeBid, clearFeedback }`

---

## Phase 6: Frontend — UI

**Goal:** Wire the hook to the existing template. Conditional rendering by phase.

### Step 6.1 — Rewrite `pages/index.tsx`

Import `useAuction` and `useCountdown`. Add local form state for name/item inputs.

**Phase rendering:**

| Phase | Shows |
|-------|-------|
| `idle` | Create User form |
| `connecting` | (brief, transitional) |
| `no_auction` | User greeting + Create Auction form |
| `auction_open` | Auction card: item, bid, bidder, timer, bid button |
| `auction_closed` | Result card + Create Auction form |

**Feedback toast:** Shown at top when `feedback` is set. Green for success, red for error. Dismiss button.

**Auction card details:**
- Item Name, Current Bid (`$0` → "No bids yet"), High Bidder ("You!" / "Someone else" / "—")
- Timer badge with green/red dot based on `isExpired`
- Bid button: **hidden** (not disabled) for auctioneer. Disabled when `isExpired`.
- Auctioneer sees "You are the auctioneer — watching bids come in"

**Result card:**
- "Auction Complete" or "Auction Ended — No Bids"
- Winning bid amount
- "You won!" (green) or "You didn't win this time." (gray)

**Why Bid button is hidden for auctioneer:** Prompt says "other non-auctioneer users can hit a button." The button doesn't exist for the auctioneer — disabling implies they could bid.

**Why "Someone else" instead of showing bidder name:** Spec says "whether that bid is theirs." No need to expose other user data.

**Checkpoint:** Full app working end-to-end. Open two browser windows, create user in each, one starts auction, other bids.

---

## State Machine Diagram (Reference)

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
                            ▼                 ▼
                     auction_open     ┌──────────────┐
                                      │auction_closed │
                                      └──────┬───────┘
                                             │
                              auction_started│ (new auction)
                                             └──► auction_open
```

---

## Channel Event Contract (Reference)

| Event | Direction | Payload |
|-------|-----------|---------|
| `auction_state` | server → one client | `{ id, item_name, auctioneer_id, current_bid, current_bidder_id, closes_at, status }` or `{ status: "no_active_auction" }` |
| `auction_started` | server → all | `{ id, item_name, auctioneer_id, current_bid, current_bidder_id, closes_at, status }` |
| `new_bid` | server → all | `{ amount, bidder_id }` |
| `auction_closed` | server → one client | `{ winner_id, winning_bid, item_name }` |
| `create_auction` reply | server → caller | ok: `{ message, id }` / error: `{ reason }` |
| `place_bid` reply | server → caller | ok: `{ message, amount }` / error: `{ reason }` |

---

## Quick Verification Checklist

- [ ] `mix test` — all backend tests pass
- [ ] Create user via GraphiQL
- [ ] Open two browser tabs, create users
- [ ] Tab A starts auction → both tabs see it
- [ ] Tab B clicks Bid → both tabs see $1 bid, Tab B sees "You!", Tab A sees "Someone else"
- [ ] Tab A clicks Bid → error (auctioneer)
- [ ] Tab B clicks Bid again → error (already highest)
- [ ] Wait 30s → both tabs see auction closed, Tab B sees "You won!"
- [ ] Tab A can start a new auction
