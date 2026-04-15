export type Phase = "idle" | "connecting" | "no_auction" | "auction_open" | "auction_closed"

export interface AuctionData {
  id: string
  itemName: string
  auctioneerId: string
  currentBid: number
  currentBidderId: string | null
  closesAt: string
}

export interface AuctionResult {
  winnerId: string | null
  winningBid: number
  itemName: string
}

export interface Feedback {
  type: "success" | "error"
  message: string
}
