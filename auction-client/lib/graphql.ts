import { gql } from "@apollo/client"

export const CREATE_USER = gql`
  mutation CreateUser($name: String!) {
    createUser(name: $name) {
      id
      name
    }
  }
`

export const CREATE_AUCTION = gql`
  mutation CreateAuction($itemName: String!) {
    createAuction(itemName: $itemName) {
      id
      itemName
      auctioneerId
      currentBid
      currentBidderId
      closesAt
      status
    }
  }
`

export const PLACE_BID = gql`
  mutation PlaceBid {
    placeBid {
      amount
      bidderId
    }
  }
`

export const CURRENT_AUCTION = gql`
  query CurrentAuction {
    currentAuction {
      id
      itemName
      auctioneerId
      currentBid
      currentBidderId
      closesAt
      status
    }
  }
`

export const AUCTION_STARTED = gql`
  subscription AuctionStarted {
    auctionStarted {
      id
      itemName
      auctioneerId
      currentBid
      currentBidderId
      closesAt
      status
    }
  }
`

export const BID_PLACED = gql`
  subscription BidPlaced {
    bidPlaced {
      amount
      bidderId
    }
  }
`

export const AUCTION_CLOSED = gql`
  subscription AuctionClosed {
    auctionClosed {
      winnerId
      winningBid
      itemName
    }
  }
`
