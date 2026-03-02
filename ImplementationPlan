# Auction System Implementation Plan

## Context

Hiive tech interview exercise. Two scaffolded projects: a Phoenix/Absinthe backend (empty domain) and a Next.js/Apollo frontend (static UI mockup). Build a real-time auction system where users bid on one item at a time, auction closes after 30 seconds, with a power-of-ten increment rule.

---

## Business Rules (from exercise)

1. **One item biddable at a time**
2. **Auction lasts 30 seconds** from creation
3. **Starting bid is $1** (first click places a $1 bid)
4. **Whole-dollar amounts only**
5. **Highest bidder when auction closes wins**
6. **Auctioneer** = user who creates the auction (names the item). **Cannot bid on their own auction.**
7. **Bid button** auto-calculates: `current_bid + min_increment(current_bid)`
8. **Minimum increment = previous power of ten:**
   - $1–$99 → increment $1 (next: $2, $3, ..., $100)
   - $100–$999 → increment $10 (next: $110, $120, ...)
   - $1000–$9999 → increment $100
   - Formula: `max(1, 10^(floor(log10(current_bid)) - 1))`
9. **Bid succeeds if:** auction still active AND bid ≥ current minimum
10. **Users see:** current winning bid, whether their bid is winning, countdown to close
11. **After close:** winning bid amount, winner name, whether current user won

---

## Design Decisions

| Decision | Choice | Why |
|---|---|---|
| Real-time updates | Apollo `pollInterval` (1s) | `absinthe_phoenix` not in deps. Polling is invisible for a 30s window |
| Auction close | Derived from `ends_at` — no GenServer | Simplest. Bid validation checks `now < ends_at`. Status computed on read |
| Bid amounts | Stored as integers (whole dollars) | Exercise says whole-dollar amounts. No cents |
| `current_bid` | Computed from `bids` table | Single source of truth, no sync issues |
| Countdown | Client-side JS timer from server's `ends_at` | Server = truth, client = display |
| User identity | `useState` in React, no auth | Just a name + UUID, stored client-side |
| Subscriptions | Skipped | Needs new dep + socket + channel. Polling is fine for 30s demo |

---

## Domain Model

```
users                    auctions                    bids
─────────────────        ─────────────────           ─────────────────
id       (uuid, PK)      id           (uuid, PK)     id         (uuid, PK)
name     (string, req)   item_name    (string, req)   amount     (integer, req)
timestamps               auctioneer_id (FK → users)   auction_id (FK → auctions)
                         ends_at      (utc_datetime)   user_id    (FK → users)
                         timestamps                    timestamps
```

**Derived on read (not stored):**
- `auction.status` → `:active` if `ends_at > now`, else `:closed`
- `auction.current_bid` → `MAX(bids.amount)` for this auction, nil if no bids
- `auction.high_bidder` → user who placed the highest bid
- `auction.next_bid_amount` → `current_bid + min_increment(current_bid)`, or `1` if no bids

---

## Implementation

### Phase 1: Backend Data Layer (Ecto)

Standard Phoenix patterns — migrations, schemas, context.

#### Migrations

`priv/repo/migrations/<ts1>_create_users.exs`:
```elixir
defmodule AuctionApi.Repo.Migrations.CreateUsers do
  use Ecto.Migration

  def change do
    create table(:users, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false

      timestamps(type: :utc_datetime)
    end
  end
end
```

`priv/repo/migrations/<ts2>_create_auctions.exs`:
```elixir
defmodule AuctionApi.Repo.Migrations.CreateAuctions do
  use Ecto.Migration

  def change do
    create table(:auctions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :item_name, :string, null: false
      add :ends_at, :utc_datetime, null: false
      add :auctioneer_id, references(:users, type: :binary_id), null: false

      timestamps(type: :utc_datetime)
    end

    create index(:auctions, [:auctioneer_id])
    create index(:auctions, [:ends_at])
  end
end
```

`priv/repo/migrations/<ts3>_create_bids.exs`:
```elixir
defmodule AuctionApi.Repo.Migrations.CreateBids do
  use Ecto.Migration

  def change do
    create table(:bids, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :amount, :integer, null: false
      add :auction_id, references(:auctions, type: :binary_id), null: false
      add :user_id, references(:users, type: :binary_id), null: false

      timestamps(type: :utc_datetime)
    end

    create index(:bids, [:auction_id])
    create index(:bids, [:user_id])
    # Composite for fast "highest bid per auction" queries
    create index(:bids, [:auction_id, :amount])
  end
end
```

#### Schemas & Contexts

- `lib/auction_api/accounts/user.ex` — Ecto schema, validates `name` required
- `lib/auction_api/accounts.ex` — context: `create_user/1`, `get_user/1`
- `lib/auction_api/auctions/auction.ex` — Ecto schema, `ends_at` set to `now + 30s` on create, virtual fields for `current_bid`, `high_bidder`, `status`
- `lib/auction_api/auctions/bid.ex` — Ecto schema, validates `amount > 0`
- `lib/auction_api/auctions.ex` — context with core logic:

Key context functions:
```
create_auction(item_name, auctioneer_id)
  → checks no active auction exists (ends_at > now)
  → sets ends_at = now + 30s
  → returns {:ok, auction} | {:error, reason}

get_active_auction()
  → returns active auction with derived fields, OR most recently closed auction, OR nil

place_bid(auction_id, user_id)
  → validates auction is active (ends_at > now)
  → validates user is not the auctioneer
  → calculates amount: if no bids → $1, else current_bid + min_increment(current_bid)
  → inserts bid
  → returns {:ok, %{bid: bid, auction: auction}} | {:error, reason}

min_increment(current_bid)
  → max(1, 10^(digits(current_bid) - 2))
```

**Verify:** `mix ecto.reset`, test in `iex -S mix`:
```elixir
{:ok, alice} = Accounts.create_user(%{name: "Alice"})
{:ok, auction} = Auctions.create_auction(%{item_name: "Black Lotus", auctioneer_id: alice.id})
{:ok, bob} = Accounts.create_user(%{name: "Bob"})
{:ok, result} = Auctions.place_bid(auction.id, bob.id)  # amount = $1
{:ok, result} = Auctions.place_bid(auction.id, bob.id)  # amount = $2
```

### Phase 2: Backend GraphQL Layer (Absinthe)

Replace the `hello` stub with real types, queries, and mutations.

**New files:**
- `lib/auction_api_web/schema/types.ex` — GraphQL object types

```
:user    → id, name
:auction → id, item_name, status (enum: ACTIVE/CLOSED), current_bid, high_bidder (User),
           ends_at (ISO8601 string), auctioneer (User), next_bid_amount
:bid     → id, amount, user (User)
:bid_result → bid (Bid), auction (Auction)  # returned from placeBid mutation
```

**New files:**
- `lib/auction_api_web/resolvers/accounts_resolver.ex` — thin wrapper around Accounts context
- `lib/auction_api_web/resolvers/auctions_resolver.ex` — thin wrapper around Auctions context

**Modified files:**
- `lib/auction_api_web/schema.ex` — replace hello stub:
  - **Query:** `active_auction` → returns current/most-recent auction
  - **Mutation:** `create_user(name)`, `create_auction(item_name, auctioneer_id)`, `place_bid(auction_id, user_id)`

**Verify:** `mix phx.server`, open `http://localhost:4000/api/graphiql`:
```graphql
mutation { createUser(name: "Alice") { id name } }
mutation { createAuction(itemName: "Black Lotus", auctioneerId: "<id>") { id itemName endsAt status currentBid nextBidAmount } }
mutation { placeBid(auctionId: "<id>", userId: "<id>") { bid { id amount } auction { currentBid highBidder { name } status } } }
query { activeAuction { id itemName currentBid highBidder { name } status endsAt nextBidAmount } }
```

### Phase 3: Frontend Wiring (React/Apollo)

Connect the static mockup to the live API. Keep changes minimal — work with the existing structure.

**New files:**
- `auction-client/graphql/operations.ts` — all `gql` query/mutation definitions
- `auction-client/hooks/useCountdown.ts` — takes `endsAt` ISO string, returns `{ seconds, formatted, isExpired }`

**Modified files:**
- `pages/_app.tsx` — change URI to `http://localhost:4000/api`
- `pages/index.tsx` — the main wiring:

  **State:**
  - `useState` for `currentUser: { id, name } | null` and form inputs (`userName`, `itemName`)
  - `useQuery(ACTIVE_AUCTION, { pollInterval: 1000 })` for live auction data

  **Create User form:**
  - `useMutation(CREATE_USER)` with `onCompleted`: set `currentUser`, clear `userName` input
  - Form hidden once `currentUser` is set (user is locked in for the session)

  **Create Auction form:**
  - Only rendered when `currentUser` exists AND no active auction
  - `useMutation(CREATE_AUCTION)` passes `currentUser.id` as `auctioneerId`, `onCompleted`: clear `itemName` input

  **Auction display panel (replaces hardcoded values):**
  - Only rendered when an auction exists (active or closed)
  - Item Name, Current Bid, High Bidder → from `activeAuction` query data
  - Countdown from `useCountdown(auction.endsAt)` — green dot >10s, yellow ≤10s, red ≤5s

  **Bid button:**
  - `useMutation(PLACE_BID)` sends `auctionId` + `currentUser.id`
  - Disabled if: no `currentUser`, user is auctioneer, auction is closed
  - Show next bid amount on the button: "Bid $X" from `auction.nextBidAmount`
  - `onCompleted`: show success feedback
  - `onError`: show error message

  **Auction states:**
  - **Active:** show bid button, countdown ticking, "Your bid is winning" indicator
  - **Closed:** show winner name + amount, "You won!" badge if `currentUser` is high bidder, bid button hidden

---

## File Summary

| File | Action | Phase |
|---|---|---|
| `auction_api/priv/repo/migrations/*_create_users.exs` | Create | 1 |
| `auction_api/priv/repo/migrations/*_create_auctions.exs` | Create | 1 |
| `auction_api/priv/repo/migrations/*_create_bids.exs` | Create | 1 |
| `auction_api/lib/auction_api/accounts/user.ex` | Create | 1 |
| `auction_api/lib/auction_api/accounts.ex` | Create | 1 |
| `auction_api/lib/auction_api/auctions/auction.ex` | Create | 1 |
| `auction_api/lib/auction_api/auctions/bid.ex` | Create | 1 |
| `auction_api/lib/auction_api/auctions.ex` | Create | 1 |
| `auction_api/lib/auction_api_web/schema/types.ex` | Create | 2 |
| `auction_api/lib/auction_api_web/resolvers/accounts_resolver.ex` | Create | 2 |
| `auction_api/lib/auction_api_web/resolvers/auctions_resolver.ex` | Create | 2 |
| `auction_api/lib/auction_api_web/schema.ex` | Modify | 2 |
| `auction-client/graphql/operations.ts` | Create | 3 |
| `auction-client/hooks/useCountdown.ts` | Create | 3 |
| `auction-client/pages/_app.tsx` | Modify | 3 |
| `auction-client/pages/index.tsx` | Modify | 3 |

13 new files, 3 modified.

---

## Verification (end-to-end)

1. **Backend:** `cd auction_api && mix ecto.reset && mix phx.server`
2. **Frontend:** `cd auction-client && npm install && npm run dev`
3. **GraphiQL:** Full mutation/query cycle at `http://localhost:4000/api/graphiql`
4. **Browser tab 1:** Create user "Alice", create auction "Black Lotus"
5. **Browser tab 2:** Create user "Bob", click Bid → see $1, click again → $2
6. **Tab 1:** See Bob's bids appear via polling, Alice can't bid (she's the auctioneer)
7. **Both tabs:** Watch countdown tick down, verify closed state shows winner
8. **Edge cases:** Try bidding after close (should fail), try creating auction while one is active (should fail)
