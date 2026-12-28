import { act, renderHook, waitFor } from "@testing-library/react"
import { beforeEach, expect, it, vi } from "vitest"
import type { PluginMeta } from "@/lib/plugin-types"
import type { PluginState } from "@/hooks/app/types"

const {
  traySetIconMock,
  traySetTooltipMock,
  trayGetByIdMock,
  resolveResourceMock,
  renderTrayBarsIconMock,
  imageCloseMock,
} = vi.hoisted(() => {
  const imageCloseMock = vi.fn(async () => {})
  return {
    traySetIconMock: vi.fn(async () => {}),
    traySetTooltipMock: vi.fn(async () => {}),
    trayGetByIdMock: vi.fn(),
    resolveResourceMock: vi.fn(async () => "/resource/icons/tray-icon.png"),
    renderTrayBarsIconMock: vi.fn(async () => ({ close: imageCloseMock })),
    imageCloseMock,
  }
})

vi.mock("@tauri-apps/api/core", () => ({ invoke: vi.fn(), isTauri: () => true }))
vi.mock("@tauri-apps/api/path", () => ({ resolveResource: resolveResourceMock }))
vi.mock("@tauri-apps/api/tray", () => ({ TrayIcon: { getById: trayGetByIdMock } }))
vi.mock("@/lib/tray-bars-icon", () => ({
  getTrayForegroundHex: () => "#000000",
  renderTrayBarsIcon: renderTrayBarsIconMock,
}))

import { useTrayIcon } from "@/hooks/app/use-tray-icon"

const meta: PluginMeta = {
  id: "a",
  name: "Alpha",
  iconUrl: "icon-a",
  iconFilePath: "",
  primaryCandidates: ["Session"],
  lines: [{ type: "progress", label: "Session", scope: "overview" }],
}

const readyState: PluginState = {
  data: {
    providerId: "a",
    displayName: "Alpha",
    iconUrl: "icon-a",
    lines: [{ type: "progress", label: "Session", used: 40, limit: 100, format: { kind: "percent" } }],
  },
  loading: false,
  error: null,
  lastManualRefreshAt: null,
  lastUpdatedAt: null,
}

type HookProps = Parameters<typeof useTrayIcon>[0]

function baseProps(overrides: Partial<HookProps> = {}): HookProps {
  return {
    pluginsMeta: [meta],
    pluginSettings: { order: ["a"], disabled: [] },
    pluginStates: { a: readyState },
    displayMode: "left",
    menubarIconStyle: "provider",
    preferMenubarWeeklyLimit: false,
    activeView: "home",
    uiLayout: "classic",
    ...overrides,
  }
}

beforeEach(() => {
  traySetIconMock.mockClear()
  traySetTooltipMock.mockClear()
  imageCloseMock.mockClear()
  renderTrayBarsIconMock.mockClear()
  trayGetByIdMock.mockResolvedValue({
    setIconWithAsTemplate: traySetIconMock,
    setTitle: vi.fn(async () => {}),
    setTooltip: traySetTooltipMock,
  })
})

it("applies the initial tray icon once and does not redraw on plugin settings edits", async () => {
  const { result, rerender } = renderHook((props: HookProps) => useTrayIcon(props), {
    initialProps: baseProps(),
  })

  await waitFor(() => expect(renderTrayBarsIconMock).toHaveBeenCalledTimes(1))
  await waitFor(() => expect(traySetTooltipMock).toHaveBeenCalled())
  expect(renderTrayBarsIconMock.mock.calls[0]?.[0]).toMatchObject({ percentText: "60%" })

  renderTrayBarsIconMock.mockClear()
  traySetIconMock.mockClear()

  // A tray-line edit changes the pluginSettings object; it must wait for the
  // explicit (debounced) schedule instead of forcing an immediate redraw.
  rerender(baseProps({
    pluginSettings: { order: ["a"], disabled: [], trayLines: { a: ["__NONE__"] } },
  }))
  await act(async () => {})
  expect(renderTrayBarsIconMock).not.toHaveBeenCalled()

  act(() => {
    result.current.scheduleTrayIconUpdate("settings", 0)
  })
  await waitFor(() => expect(renderTrayBarsIconMock).toHaveBeenCalledTimes(1))
  expect(renderTrayBarsIconMock.mock.calls[0]?.[0]).toMatchObject({ percentText: "--%" })
})
