import { useState, useRef, useEffect, useCallback } from "react"
import { useMutation, ApolloClient, InMemoryCache } from "@apollo/client"
import { GraphQLWsLink } from "@apollo/client/link/subscriptions"
import { createClient } from "graphql-ws"
import {
  CREATE_USER,
  CREATE_AUCTION,
  PLACE_BID,
  CURRENT_AUCTION,
  AUCTION_STARTED,
  BID_PLACED,
  AUCTION_CLOSED,
} from "@/lib/graphql"
import type { Phase, AuctionData, AuctionResult, Feedback } from "@/lib/types"

export function useAuction() {
  const [phase, setPhase] = useState<Phase>("idle")
  const [userId, setUserId] = useState<string | null>(null)
  const [userName, setUserName] = useState<string | null>(null)
  const [auction, setAuction] = useState<AuctionData | null>(null)
  const [result, setResult] = useState<AuctionResult | null>(null)
  const [feedback, setFeedback] = useState<Feedback | null>(null)

  const wsClientRef = useRef<ApolloClient<any> | null>(null)

  const [createUserMutation] = useMutation(CREATE_USER)

  // Cleanup on unmount
  useEffect(() => {
    return () => {
      wsClientRef.current?.stop()
    }
  }, [])

  const createUser = useCallback(
    async (name: string) => {
      if (wsClientRef.current) return

      try {
        setPhase("connecting")
        const { data } = await createUserMutation({ variables: { name } })
        const user = data.createUser
        setUserId(user.id)
        setUserName(user.name)

        // Create WebSocket Apollo Client with user_id in connectionParams
        const wsLink = new GraphQLWsLink(
          createClient({
            url: "ws://localhost:4000/api/graphql-ws",
            connectionParams: { user_id: user.id }
          })
        )

        const wsClient = new ApolloClient({
          link: wsLink,
          cache: new InMemoryCache(),
        })
        wsClientRef.current = wsClient

        // Query initial state (replaces :after_join)
        const { data: auctionData } = await wsClient.query({
          query: CURRENT_AUCTION,
        })

        if (!auctionData.currentAuction) {
          setPhase("no_auction")
        } else if (auctionData.currentAuction.status === "open") {
          setAuction({
            id: auctionData.currentAuction.id,
            itemName: auctionData.currentAuction.itemName,
            auctioneerId: auctionData.currentAuction.auctioneerId,
            currentBid: auctionData.currentAuction.currentBid,
            currentBidderId: auctionData.currentAuction.currentBidderId,
            closesAt: auctionData.currentAuction.closesAt,
          })
          setPhase("auction_open")
        } else {
          setResult({
            winnerId: auctionData.currentAuction.currentBidderId,
            winningBid: auctionData.currentAuction.currentBid,
            itemName: auctionData.currentAuction.itemName,
          })
          setPhase("auction_closed")
        }

        // Subscribe to real-time events
        wsClient.subscribe({ query: AUCTION_STARTED }).subscribe({
          next: ({ data }) => {
            if (!data) return
            setAuction({
              id: data.auctionStarted.id,
              itemName: data.auctionStarted.itemName,
              auctioneerId: data.auctionStarted.auctioneerId,
              currentBid: data.auctionStarted.currentBid,
              currentBidderId: data.auctionStarted.currentBidderId,
              closesAt: data.auctionStarted.closesAt,
            })
            setResult(null)
            setFeedback(null)
            setPhase("auction_open")
          },
        })

        wsClient.subscribe({ query: BID_PLACED }).subscribe({
          next: ({ data }) => {
            if (!data) return
            if (data.bidPlaced.bidderId !== user.id) {
              setFeedback(null)
            }
            setAuction((prev) =>
              prev
                ? {
                    ...prev,
                    currentBid: data.bidPlaced.amount,
                    currentBidderId: data.bidPlaced.bidderId,
                  }
                : prev
            )
          },
        })

        wsClient.subscribe({ query: AUCTION_CLOSED }).subscribe({
          next: ({ data }) => {
            if (!data) return
            setResult({
              winnerId: data.auctionClosed.winnerId,
              winningBid: data.auctionClosed.winningBid,
              itemName: data.auctionClosed.itemName,
            })
            setAuction(null)
            setPhase("auction_closed")
          },
        })
      } catch {
        setFeedback({ type: "error", message: "Failed to create user" })
        setPhase("idle")
        wsClientRef.current = null
      }
    },
    [createUserMutation]
  )

  const createAuction = useCallback(async (itemName: string) => {
    try {
      await wsClientRef.current?.mutate({
        mutation: CREATE_AUCTION,
        variables: { itemName },
      })
      setFeedback({ type: "success", message: "Auction started!" })
    } catch (e: any) {
      setFeedback({ type: "error", message: e.message })
    }
  }, [])

  const placeBid = useCallback(async () => {
    try {
      const result = await wsClientRef.current?.mutate({
        mutation: PLACE_BID,
      })
      setFeedback({
        type: "success",
        message: `Bid placed: $${result?.data.placeBid.amount}`,
      })
    } catch (e: any) {
      setFeedback({ type: "error", message: e.message })
    }
  }, [])

  const clearFeedback = useCallback(() => setFeedback(null), [])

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
    clearFeedback,
  }
}
