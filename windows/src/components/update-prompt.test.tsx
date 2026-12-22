import { render, screen, waitFor } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { beforeEach, describe, expect, it, vi } from "vitest"

const { saveAlwaysUpdate } = vi.hoisted(() => ({ saveAlwaysUpdate: vi.fn() }))
vi.mock("@/lib/settings", () => ({ saveAlwaysUpdate, loadAlwaysUpdate: vi.fn() }))

import { UpdatePrompt } from "@/components/update-prompt"
import { useAlwaysUpdateStore } from "@/stores/always-update-store"

const ready = (version: string) => ({ status: "ready" as const, version })

describe("UpdatePrompt", () => {
  beforeEach(() => {
    useAlwaysUpdateStore.setState({ alwaysUpdate: false })
    saveAlwaysUpdate.mockReset().mockResolvedValue(undefined)
  })

  it("stays out of the way until an update is ready", () => {
    render(<UpdatePrompt updateStatus={{ status: "downloading", progress: 10 }} onUpdateInstall={vi.fn()} />)
    expect(screen.queryByRole("button")).toBeNull()
  })

  it("updates once without changing the saved choice", async () => {
    const install = vi.fn()
    render(<UpdatePrompt updateStatus={ready("1.2.0")} onUpdateInstall={install} />)
    await userEvent.click(screen.getByRole("button", { name: "Update Now" }))
    expect(install).toHaveBeenCalledTimes(1)
    expect(saveAlwaysUpdate).not.toHaveBeenCalled()
  })

  it("remembers Always Update and installs", async () => {
    const install = vi.fn()
    render(<UpdatePrompt updateStatus={ready("1.2.0")} onUpdateInstall={install} />)
    await userEvent.click(screen.getByRole("button", { name: "Always Update" }))
    await waitFor(() => expect(install).toHaveBeenCalledTimes(1))
    expect(saveAlwaysUpdate).toHaveBeenCalledWith(true)
    expect(useAlwaysUpdateStore.getState().alwaysUpdate).toBe(true)
  })

  it("does not install when the choice could not be saved", async () => {
    saveAlwaysUpdate.mockRejectedValue(new Error("disk full"))
    const install = vi.fn()
    render(<UpdatePrompt updateStatus={ready("1.2.0")} onUpdateInstall={install} />)
    await userEvent.click(screen.getByRole("button", { name: "Always Update" }))
    expect((await screen.findByRole("alert")).textContent).toContain("Could not save")
    expect(install).not.toHaveBeenCalled()
  })

  it("asks again for a newer version after Later", async () => {
    const { rerender } = render(<UpdatePrompt updateStatus={ready("1.2.0")} onUpdateInstall={vi.fn()} />)
    await userEvent.click(screen.getByRole("button", { name: "Later" }))
    expect(screen.queryByRole("button")).toBeNull()
    rerender(<UpdatePrompt updateStatus={ready("1.3.0")} onUpdateInstall={vi.fn()} />)
    expect(screen.getByRole("button", { name: "Update Now" })).toBeTruthy()
  })
})
