import { act, fireEvent, render, screen } from "@testing-library/react"
import { afterEach, expect, it } from "vitest"
import { SettingsSaveNotice } from "@/components/app/settings-save-notice"
import { useSettingsSaveStore } from "@/stores/settings-save-store"

afterEach(() => useSettingsSaveStore.setState({ failed: false, loadFailed: false }))

it("shows a failed save until it is dismissed or a later save works", () => {
  render(<SettingsSaveNotice />)
  expect(screen.queryByRole("alert")).toBeNull()
  act(() => useSettingsSaveStore.getState().setFailed(true))
  expect(screen.getByRole("alert").textContent).toContain("Couldn’t save your settings")
  fireEvent.click(screen.getByRole("button", { name: "Dismiss" }))
  expect(screen.queryByRole("alert")).toBeNull()
  act(() => useSettingsSaveStore.getState().setFailed(true))
  act(() => useSettingsSaveStore.getState().setFailed(false))
  expect(screen.queryByRole("alert")).toBeNull()
})

it("shows dedicated load-failure copy instead of a save error when bootstrap load fails", () => {
  render(<SettingsSaveNotice />)
  act(() => useSettingsSaveStore.getState().setLoadFailed(true))
  expect(screen.getByRole("alert").textContent).toContain("Couldn’t load your saved settings")
  fireEvent.click(screen.getByRole("button", { name: "Dismiss" }))
  expect(screen.queryByRole("alert")).toBeNull()
})
