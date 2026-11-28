import { useEffect, useRef, useState, type ReactNode, type RefObject } from "react"
import { cn } from "@/lib/utils"

export function ClassicScrollArea({
  scrollRef,
  children,
}: {
  scrollRef: RefObject<HTMLDivElement | null>
  children: ReactNode
}) {
  const endRef = useRef<HTMLSpanElement>(null)
  const [canScrollDown, setCanScrollDown] = useState(false)

  useEffect(() => {
    const root = scrollRef.current
    const end = endRef.current
    if (!root || !end) return

    const observer = new IntersectionObserver(
      ([entry]) => {
        if (entry) setCanScrollDown(entry.intersectionRatio < 1)
      },
      { root, threshold: 1, rootMargin: "0px 0px 1px" },
    )
    observer.observe(end)
    return () => observer.disconnect()
  }, [scrollRef])

  return (
    <>
      <div ref={scrollRef} data-panel-scroll className="min-h-0 flex-1 overflow-y-auto scrollbar-none">
        <div className="min-h-full min-w-0">{children}</div>
        {/* Overlap the last pixel so the marker contributes no scroll height. */}
        <span ref={endRef} aria-hidden className="pointer-events-none -mt-px block h-px opacity-0" />
      </div>
      <div
        aria-hidden
        className={cn(
          "app-scroll-fade pointer-events-none absolute inset-x-0 bottom-0 h-14 transition-opacity duration-200",
          canScrollDown ? "opacity-100" : "opacity-0",
        )}
      />
    </>
  )
}
