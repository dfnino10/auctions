import { useState, useEffect } from "react"

export function useCountdown(closesAt: string | null) {
  const [now, setNow] = useState(Date.now())

  useEffect(() => {
    if (!closesAt) return

    const interval = setInterval(() => setNow(Date.now()), 1000)
    return () => clearInterval(interval)
  }, [closesAt])

  if (!closesAt) {
    return { display: "0:00", isExpired: true }
  }

  const diff = Math.max(0, new Date(closesAt).getTime() - now)
  const totalSeconds = Math.ceil(diff / 1000)
  const minutes = Math.floor(totalSeconds / 60)
  const seconds = totalSeconds % 60

  return {
    display: `${minutes}:${seconds.toString().padStart(2, "0")}`,
    isExpired: diff === 0,
  }
}
