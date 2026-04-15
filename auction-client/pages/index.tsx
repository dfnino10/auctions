import { useState } from "react"
import { useAuction } from "@/hooks/useAuction"
import { useCountdown } from "@/hooks/useCountdown"

export default function Home() {
  const {
    phase,
    userName,
    auction,
    result,
    feedback,
    isAuctioneer,
    isHighestBidder,
    createUser,
    createAuction,
    placeBid,
    clearFeedback,
    userId,
  } = useAuction()

  const [nameInput, setNameInput] = useState("")
  const [itemInput, setItemInput] = useState("")

  const { display: countdown, isExpired } = useCountdown(
    auction?.closesAt ?? null
  )

  return (
    <div className="mx-auto max-w-7xl px-4 pt-4 sm:px-6 lg:px-8">
      <div className="mx-auto max-w-3xl">
        <h1 className="text-3xl font-bold py-4">Auction</h1>

        {/* Feedback toast */}
        {feedback && (
          <div
            className={`mb-4 flex items-center justify-between rounded-md px-4 py-3 text-sm font-medium ${
              feedback.type === "success"
                ? "bg-green-50 text-green-800"
                : "bg-red-50 text-red-800"
            }`}
          >
            <span>{feedback.message}</span>
            <button
              onClick={clearFeedback}
              className="ml-4 text-lg leading-none"
            >
              &times;
            </button>
          </div>
        )}

        {/* Phase: idle — Create User */}
        {phase === "idle" && (
          <form
            onSubmit={(e) => {
              e.preventDefault()
              if (nameInput.trim()) createUser(nameInput.trim())
            }}
          >
            <div className="space-y-12">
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
                        className="block w-full rounded-md border-0 py-1.5 text-gray-900 shadow-sm ring-1 ring-inset ring-gray-300 placeholder:text-gray-400 focus:ring-2 focus:ring-inset focus:ring-indigo-600 sm:text-sm sm:leading-6"
                      />
                    </div>
                  </div>
                </div>
              </div>
            </div>
            <div className="mt-6 flex items-center justify-end gap-x-6">
              <button
                type="submit"
                className="rounded-md bg-indigo-600 px-3 py-2 text-sm font-semibold text-white shadow-sm hover:bg-indigo-500 focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-indigo-600"
              >
                Save
              </button>
            </div>
          </form>
        )}

        {/* Phase: connecting */}
        {phase === "connecting" && (
          <p className="py-4 text-gray-500">Connecting...</p>
        )}

        {/* Greeting shown when connected */}
        {phase !== "idle" && phase !== "connecting" && userName && (
          <p className="py-2 text-sm text-gray-600">
            Signed in as <strong>{userName}</strong>
          </p>
        )}

        {/* Phase: no_auction — Create Auction form */}
        {phase === "no_auction" && (
          <form
            onSubmit={(e) => {
              e.preventDefault()
              if (itemInput.trim()) {
                createAuction(itemInput.trim())
                setItemInput("")
              }
            }}
          >
            <div className="space-y-12">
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
                        className="block w-full rounded-md border-0 py-1.5 text-gray-900 shadow-sm ring-1 ring-inset ring-gray-300 placeholder:text-gray-400 focus:ring-2 focus:ring-inset focus:ring-indigo-600 sm:text-sm sm:leading-6"
                      />
                    </div>
                  </div>
                </div>
              </div>
            </div>
            <div className="mt-6 flex items-center justify-end gap-x-6">
              <button
                type="submit"
                className="rounded-md bg-indigo-600 px-3 py-2 text-sm font-semibold text-white shadow-sm hover:bg-indigo-500 focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-indigo-600"
              >
                Start Auction
              </button>
            </div>
          </form>
        )}

        {/* Phase: auction_open — Auction card */}
        {phase === "auction_open" && auction && (
          <div>
            <dl className="grid grid-cols-1 gap-px sm:grid-cols-3 lg:grid-cols-3">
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
                  {auction.currentBid > 0
                    ? `$${auction.currentBid}`
                    : "No bids yet"}
                </dd>
              </div>
              <div className="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-2 bg-white px-4 py-10 sm:px-6 xl:px-8">
                <dt className="text-sm font-medium leading-6 text-gray-500">
                  High Bidder
                </dt>
                <dd className="w-full flex-none text-3xl font-medium leading-10 tracking-tight text-gray-900">
                  {auction.currentBidderId === null
                    ? "\u2014"
                    : isHighestBidder
                      ? "You!"
                      : "Someone else"}
                </dd>
              </div>
            </dl>

            <div className="mt-4 flex items-center justify-end gap-x-6">
              <span
                className={`inline-flex items-center gap-x-1.5 rounded-full px-2 py-1 text-xs font-medium text-gray-900 ring-1 ring-inset ring-gray-200`}
              >
                <svg
                  className={`h-1.5 w-1.5 ${isExpired ? "fill-red-500" : "fill-green-500"}`}
                  viewBox="0 0 6 6"
                  aria-hidden="true"
                >
                  <circle cx={3} cy={3} r={3} />
                </svg>
                {countdown}
              </span>

              {isAuctioneer ? (
                <span className="text-sm text-gray-500 italic">
                  You are the auctioneer &mdash; watching bids come in
                </span>
              ) : (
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
          </div>
        )}

        {/* Phase: auction_closed — Result card + Create Auction form */}
        {phase === "auction_closed" && result && (
          <div>
            <div className="rounded-lg bg-white p-6 shadow ring-1 ring-gray-200 mb-8">
              <h2 className="text-lg font-semibold text-gray-900 mb-2">
                {result.winningBid > 0
                  ? "Auction Complete"
                  : "Auction Ended \u2014 No Bids"}
              </h2>
              {result.winningBid > 0 && (
                <>
                  <p className="text-3xl font-bold text-gray-900 mb-1">
                    ${result.winningBid}
                  </p>
                  <p className="text-sm text-gray-500 mb-4">
                    for {result.itemName}
                  </p>
                  {result.winnerId === userId ? (
                    <p className="text-sm font-medium text-green-600">
                      You won!
                    </p>
                  ) : (
                    <p className="text-sm text-gray-500">
                      You didn&apos;t win this time.
                    </p>
                  )}
                </>
              )}
            </div>

            <form
              onSubmit={(e) => {
                e.preventDefault()
                if (itemInput.trim()) {
                  createAuction(itemInput.trim())
                  setItemInput("")
                }
              }}
            >
              <div className="space-y-12">
                <div className="border-b border-gray-900/10 pb-12">
                  <h2 className="text-base font-semibold leading-7 text-gray-900">
                    Start New Auction
                  </h2>
                  <div className="mt-4 grid grid-cols-1 gap-x-6 gap-y-8 sm:grid-cols-6">
                    <div className="sm:col-span-3">
                      <label
                        htmlFor="item-name-closed"
                        className="block text-sm font-medium leading-6 text-gray-900"
                      >
                        Item Name
                      </label>
                      <div className="mt-2">
                        <input
                          type="text"
                          id="item-name-closed"
                          value={itemInput}
                          onChange={(e) => setItemInput(e.target.value)}
                          className="block w-full rounded-md border-0 py-1.5 text-gray-900 shadow-sm ring-1 ring-inset ring-gray-300 placeholder:text-gray-400 focus:ring-2 focus:ring-inset focus:ring-indigo-600 sm:text-sm sm:leading-6"
                        />
                      </div>
                    </div>
                  </div>
                </div>
              </div>
              <div className="mt-6 flex items-center justify-end gap-x-6">
                <button
                  type="submit"
                  className="rounded-md bg-indigo-600 px-3 py-2 text-sm font-semibold text-white shadow-sm hover:bg-indigo-500 focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-indigo-600"
                >
                  Start Auction
                </button>
              </div>
            </form>
          </div>
        )}
      </div>
    </div>
  )
}
