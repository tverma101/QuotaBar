import crypto from "node:crypto"
import fs from "node:fs"
import path from "node:path"
import { describe, expect, it } from "vitest"
import fixture01 from "../../../fixtures/customization/cases/01-merge-dormant-order.json"
import fixture02 from "../../../fixtures/customization/cases/02-reorder-subset-preserves-disabled.json"
import fixture03 from "../../../fixtures/customization/cases/03-reconcile-dormant-and-pin-cap.json"
import fixture06 from "../../../fixtures/customization/cases/06-portable-parse-rejects-contradictory-flags.json"
import fixture07 from "../../../fixtures/customization/cases/07-portable-preview-show-provider-breakdown-and-dormant.json"
import fixture08 from "../../../fixtures/customization/cases/08-reconcile-all-on-demand-promotes-without-mutating.json"
import fixture09 from "../../../fixtures/customization/cases/09-migrate-windows-double-colon.json"
import { migrateAntigravityLineLabel } from "@/lib/antigravity-label-migration"
import {
  SHARED_CUSTOMIZATION_CATALOG,
  SHARED_DEFAULT_ENABLED_PROVIDERS,
  SHARED_MAX_PINS_PER_PROVIDER,
  SHARED_PROVIDER_ORDER_HEAD,
  canonicalProviderId,
  defaultVisibleLabelsForProvider,
  fetchNativeCustomizationCatalog,
  isRetiredWindowsMetricId,
  mergePreservedIds,
  reorderSubsetPreservingRest,
  sharedDefaultPinnedMetricIds,
  windowsProviderId,
} from "@/lib/customization-client"
import { metricId } from "@/lib/metric-id"
import {
  EMPTY_MODERN_LAYOUT,
  migrateCombinedAntigravityLayout,
  normalizeModernLayout,
  normalizePinnedMetricIds,
} from "@/lib/modern-layout"
import { MAX_PROFILE_BYTES, PROFILE_SCHEMA, parseProfile, previewProfilePreferences } from "@/lib/portable-profile"
import { exportProfileLayout, previewProfileLayout } from "@/lib/portable-profile-layout"
import { DEFAULT_MODERN_APPEARANCE } from "@/lib/modern-appearance"
import type { MetricDescriptor } from "@/lib/metric-registry"

describe("shared customization fixtures & catalog parity", () => {
  it("matches golden fixture 01 (mergePreservedIds keeps dormant items in place)", () => {
    const actual = mergePreservedIds(fixture01.input.ordered, fixture01.input.previous)
    expect(actual).toEqual(fixture01.expected)
  })

  it("matches golden fixture 02 (reorderSubsetPreservingRest keeps disabled & dormant slots)", () => {
    const actual = reorderSubsetPreservingRest(
      fixture02.input.fullOrder,
      fixture02.input.reorderedSubset,
    )
    expect(actual).toEqual(fixture02.expected)
  })

  it("matches golden fixture 06 (portable parse rejects contradictory onDemandOnEnable/explicitlyEnabled)", () => {
    expect(() => parseProfile(fixture06.input.text)).toThrow()
  })

  it("matches golden fixture 03 (dormant preservation, retired pruning, strip-order pin cap)", () => {
    const toWin = (dotId: string) => {
      const [provider, key] = dotId.split(".")
      const label = key === "session" ? "Session" : key === "weekly" ? "Weekly" : key === "sonnet" ? "Sonnet" : key === "today" ? "Today" : key === "geminiFlash" ? "Gemini Flash" : key
      return metricId(provider, label)
    }
    const inputPins = fixture03.input.state.pinnedMetricIds.map(toWin)
    const activeOrder = fixture03.input.state.metricOrderByProvider.claude.map(toWin)
    const onDemandOverrides = Object.fromEntries(
      fixture03.input.state.onDemandMetricIds.map((id) => [toWin(id), true]),
    )
    const withoutRetired = inputPins.filter((id) => {
      const [provider, label] = id.split("::")
      return !isRetiredWindowsMetricId(provider, label)
    })
    const normalized = normalizePinnedMetricIds(withoutRetired, {
      metricOrderByProvider: { claude: activeOrder },
      onDemandOverrides,
    })
    expect(normalized).toEqual([
      metricId("factory", "Today"),
      metricId("claude", "Weekly"),
      metricId("claude", "Session"),
    ])
  })

  it("matches golden fixture 07 (portable preview handles show-provider-breakdown and dormant providers)", () => {
    const parsed = parseProfile(JSON.stringify(fixture07.input.document))
    const prefs = previewProfilePreferences(
      parsed,
      {
        themeMode: "system",
        modernAppearance: DEFAULT_MODERN_APPEARANCE,
        modernDensity: "regular",
        timeFormatMode: "auto",
        reduceAnimations: false,
        displayMode: "left",
        resetTimerDisplayMode: "relative",
        showTotalSpend: true,
        totalSpendMetric: "tokens",
      },
      {
        alwaysShowPacing: false,
        showTurnedOffUsage: true,
        showProviderBreakdown: false,
        spendPeriods: null,
      },
    )
    expect(prefs.supported).toBe(fixture07.expected.supported.settings)
    expect(prefs.preferences.modernDensity).toBe("compact")
    expect(prefs.usage.showProviderBreakdown).toBe(true)
    expect(prefs.usage.spendPeriods?.middle).toBe("14 Days")

    const descriptors: MetricDescriptor[] = [
      { id: metricId("claude", "Session"), pluginId: "claude", lineLabel: "Session", lineType: "progress", bounded: true, scope: "overview" },
      { id: metricId("claude", "Weekly"), pluginId: "claude", lineLabel: "Weekly", lineType: "progress", bounded: true, scope: "overview" },
    ]
    const layout = previewProfileLayout(
      parsed.providers ?? [],
      { order: ["claude"], disabled: [] },
      { ...EMPTY_MODERN_LAYOUT, initialized: true },
      descriptors,
    )
    expect(layout.bindings).toHaveLength(fixture07.expected.supported.providers)
    expect(layout.metrics).toBe(fixture07.expected.supported.metrics)
    // Fixture 07 has 3 cross-platform skipped items (hide-account-names, allCodexAccountsHidden, zai)
    // plus 2 macOS-only metric flags (explicitlyEnabled, onDemandOnEnable) skipped on Windows.
    expect(prefs.skipped + layout.skipped).toBe(fixture07.expected.skipped + 2)
  })

  it("matches golden fixture 08 (all-on-demand overrides stay intact without mutation)", () => {
    const overrides = Object.fromEntries(
      fixture08.input.state.onDemandMetricIds.map((dotId) => {
        const [provider, key] = dotId.split(".")
        return [metricId(provider, key === "session" ? "Session" : "Sonnet"), true]
      }),
    )
    const normalized = normalizeModernLayout({
      initialized: true,
      providerOrder: fixture08.input.state.providerOrder,
      onDemandOverrides: overrides,
    })
    expect(normalized.onDemandOverrides).toEqual(overrides)
  })

  it("matches golden fixture 09 (Windows double-colon antigravity-cli -> antigravity migration)", () => {
    const migrated = migrateCombinedAntigravityLayout({
      ...EMPTY_MODERN_LAYOUT,
      initialized: true,
      placedMetricIds: fixture09.input.state.visibleMetricIds,
      providerOrder: fixture09.input.state.providerOrder,
      metricOrderByProvider: fixture09.input.state.metricOrderByProvider,
      pinnedMetricIds: fixture09.input.state.pinnedMetricIds,
      onDemandOverrides: fixture09.input.state.onDemandOverrides,
      hiddenTrayProviderIds: fixture09.input.state.hiddenMenuBarProviderIds,
      trayFocusProviderId: fixture09.input.state.trayFocusProviderId,
    })
    expect(migrated.providerOrder).toEqual(fixture09.expected.state.providerOrder)
    expect(migrated.placedMetricIds).toEqual(fixture09.expected.state.visibleMetricIds)
    expect(migrated.metricOrderByProvider).toEqual(fixture09.expected.state.metricOrderByProvider)
    expect(migrated.pinnedMetricIds).toEqual(fixture09.expected.state.pinnedMetricIds)
    expect(migrated.onDemandOverrides).toEqual(fixture09.expected.state.onDemandOverrides)
    expect(migrated.hiddenTrayProviderIds).toEqual(fixture09.expected.state.hiddenMenuBarProviderIds)
    expect(migrated.trayFocusProviderId).toEqual(fixture09.expected.state.trayFocusProviderId)
  })

  it("derives core defaults and curated provider metrics from the shared catalog", () => {
    expect(SHARED_MAX_PINS_PER_PROVIDER).toBe(2)
    expect(SHARED_DEFAULT_ENABLED_PROVIDERS).toEqual(["claude", "codex", "cursor"])
    expect(SHARED_PROVIDER_ORDER_HEAD).toEqual(["claude", "codex", "cursor"])
    expect(SHARED_CUSTOMIZATION_CATALOG.providers.length).toBeGreaterThanOrEqual(14)

    expect(defaultVisibleLabelsForProvider("claude", ["Session", "Weekly", "Sonnet", "Today"]))
      .toEqual(["Session", "Weekly", "Today"])
    expect(defaultVisibleLabelsForProvider("cursor", ["Cursor Models", "Other Models", "Credits", "Today"]))
      .toEqual(["Cursor Models", "Other Models", "Today"])
    expect(defaultVisibleLabelsForProvider("opencode-go", ["Session", "Weekly", "Monthly", "Today"]))
      .toEqual(["Session", "Weekly", "Monthly", "Today"])
    expect(canonicalProviderId("opencode-go")).toBe("opencode")
    expect(windowsProviderId("opencode")).toBe("opencode-go")

    expect(sharedDefaultPinnedMetricIds()).toEqual([
      metricId("antigravity", "Session"),
      metricId("antigravity", "Weekly"),
      metricId("claude", "Session"),
      metricId("claude", "Weekly"),
      metricId("codex", "Session"),
      metricId("codex", "Weekly"),
      metricId("cursor", "Cursor Models"),
      metricId("cursor", "Other Models"),
      metricId("freebuff", "Daily Hours"),
      metricId("copilot", "Credits"),
      metricId("openrouter", "Credits"),
      metricId("zai", "Session"),
      metricId("zai", "Weekly"),
    ])
  })

  it("matches every real Windows plugin or engine provider manifest label for shared catalog providers", () => {
    const pluginsRoot = path.resolve(process.cwd(), "plugins")
    const engineRoot = path.resolve(process.cwd(), "crates/quotabar-core/resources/engine_providers")
    for (const provider of SHARED_CUSTOMIZATION_CATALOG.providers) {
      if (!provider.platforms.includes("windows")) continue
      const winId = windowsProviderId(provider.id)
      const pluginManifest = path.join(pluginsRoot, winId, "plugin.json")
      const engineManifest = path.join(engineRoot, winId, "plugin.json")
      const manifestPath = fs.existsSync(pluginManifest) ? pluginManifest : engineManifest
      expect(fs.existsSync(manifestPath), `missing Windows plugin or engine manifest for ${provider.id} (${winId})`).toBe(true)
      const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8")) as {
        id: string
        lines?: Array<{ label: string }>
      }
      const catalogLabels = new Set(provider.metrics.map((metric) => metric.label))
      for (const line of manifest.lines ?? []) {
        expect(
          catalogLabels.has(line.label),
          `Windows manifest ${winId} line "${line.label}" missing from shared catalog provider "${provider.id}"`,
        ).toBe(true)
      }
    }
  })

  it("round-trips opencode-go through canonical opencode in portable profiles", () => {
    const descriptors: MetricDescriptor[] = [
      { id: metricId("opencode-go", "Session"), pluginId: "opencode-go", lineLabel: "Session", lineType: "progress", bounded: true, scope: "overview" },
      { id: metricId("opencode-go", "Weekly"), pluginId: "opencode-go", lineLabel: "Weekly", lineType: "progress", bounded: true, scope: "overview" },
    ]
    const exported = exportProfileLayout(
      { order: ["opencode-go"], disabled: [] },
      { ...EMPTY_MODERN_LAYOUT, initialized: true, pinnedMetricIds: [metricId("opencode-go", "Session")] },
      descriptors,
    )
    expect(exported).toHaveLength(1)
    expect(exported[0].id).toBe("opencode")
    expect(exported[0].metrics.map((m) => m.id)).toEqual(["opencode.session", "opencode.weekly"])

    const preview = previewProfileLayout(
      exported,
      { order: ["opencode-go"], disabled: ["opencode-go"] },
      { ...EMPTY_MODERN_LAYOUT, initialized: true },
      descriptors,
    )
    expect(preview.metrics).toBe(2)
    expect(preview.skipped).toBe(0)
    expect(preview.plugins.disabled).toEqual([])
    expect(preview.layout.pinnedMetricIds).toEqual([metricId("opencode-go", "Session")])
  })

  it("identifies explicitly retired metrics (including scoped accounts) while preserving dormant unknown ones", () => {
    expect(isRetiredWindowsMetricId("antigravity", "Gemini Flash")).toBe(true)
    expect(isRetiredWindowsMetricId("antigravity:work", "Gemini Flash")).toBe(true)
    expect(isRetiredWindowsMetricId("antigravity-cli", "Gemini Flash")).toBe(true)
    expect(isRetiredWindowsMetricId("zai", "Z.Code Tokens")).toBe(true)
    expect(isRetiredWindowsMetricId("zai:work", "Z.Code Tokens")).toBe(true)
    expect(isRetiredWindowsMetricId("zai", "ZCode Tokens")).toBe(true)
    expect(isRetiredWindowsMetricId("claude", "Session")).toBe(false)
    expect(isRetiredWindowsMetricId("custom-provider", "Live Only")).toBe(false)
    expect(migrateAntigravityLineLabel("antigravity", "Gemini Weekly")).toBe("Weekly")
    expect(migrateAntigravityLineLabel("antigravity", "Gemini Pro")).toBe("Session")
  })

  it("returns exact canonical SHA-256 catalogChecksum matching Rust catalog_reply outside Tauri", async () => {
    const canonicalize = (value: unknown): string => {
      if (Array.isArray(value)) return `[${value.map(canonicalize).join(",")}]`
      if (value !== null && typeof value === "object") {
        const entries = Object.entries(value as Record<string, unknown>)
          .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
        return `{${entries.map(([k, v]) => `${JSON.stringify(k)}:${canonicalize(v)}`).join(",")}}`
      }
      return JSON.stringify(value)
    }
    const catalogPath = path.resolve(
      process.cwd(),
      "../Rust/quotabar-engine/src/customization/customization_catalog.json",
    )
    const expectedChecksum = crypto
      .createHash("sha256")
      .update(canonicalize(JSON.parse(fs.readFileSync(catalogPath, "utf8"))))
      .digest("hex")
    const reply = await fetchNativeCustomizationCatalog() as { catalog: unknown; catalogChecksum: string }
    expect(reply.catalog).toBe(SHARED_CUSTOMIZATION_CATALOG)
    expect(reply.catalogChecksum).toBe(expectedChecksum)
    expect(reply.catalogChecksum).toMatch(/^[0-9a-f]{64}$/)
  })

  it("enforces the shared pin cap in strip order when normalizing pinnedMetricIds", () => {
    const p1 = metricId("claude", "Session")
    const p2 = metricId("claude", "Weekly")
    const p3 = metricId("claude", "Sonnet")
    const other = metricId("codex", "Session")
    expect(
      normalizePinnedMetricIds([p3, other, p1, p2], {
        metricOrderByProvider: { claude: [p1, p2, p3] },
        onDemandOverrides: { [p3]: true },
      }),
    ).toEqual([other, p1, p2])
  })

  it("enforces 256 KB profile limit, single-line 512-byte bounds, and case-insensitive booleans", () => {
    const oversized = JSON.stringify({
      schema: PROFILE_SCHEMA,
      padding: "x".repeat(MAX_PROFILE_BYTES),
    })
    expect(() => parseProfile(oversized)).toThrow("under 256 KB")

    expect(() => parseProfile(JSON.stringify({
      schema: PROFILE_SCHEMA,
      settings: { density: "compact\nextra" },
    }))).toThrow("single lines of 1 to 512 bytes")

    expect(() => parseProfile(JSON.stringify({
      schema: PROFILE_SCHEMA,
      providers: [{ id: "x".repeat(513), enabled: true, menuBarVisible: true, metrics: [] }],
    }))).toThrow("single lines of 1 to 512 bytes")

    const parsed = parseProfile(JSON.stringify({
      schema: PROFILE_SCHEMA,
      windowsDefaultSpendPeriods: false,
      settings: {
        "middle-period": "last 7 days",
        "last-period": "30 days",
        "show-provider-breakdown": "ON",
        "reduce-animations": "True",
        "always-show-pacing": "Yes",
      },
      providers: [
        {
          id: "claude",
          enabled: true,
          menuBarVisible: true,
          metrics: [
            { id: "claude.session", visible: true, onDemand: false, pinned: true, explicitlyEnabled: true },
            { id: "claude.sonnet", visible: false, onDemand: false, pinned: false, onDemandOnEnable: true },
          ],
        },
      ],
    }))
    expect(parsed.windowsDefaultSpendPeriods).toBe(false)
    expect(parsed.providers?.[0].metrics[0].explicitlyEnabled).toBe(true)
    expect(parsed.providers?.[0].metrics[1].onDemandOnEnable).toBe(true)

    const preview = previewProfilePreferences(
      parsed,
      {
        themeMode: "system",
        modernAppearance: DEFAULT_MODERN_APPEARANCE,
        modernDensity: "regular",
        timeFormatMode: "auto",
        reduceAnimations: false,
        displayMode: "left",
        resetTimerDisplayMode: "relative",
        showTotalSpend: true,
        totalSpendMetric: "tokens",
      },
      {
        alwaysShowPacing: false,
        showTurnedOffUsage: true,
        showProviderBreakdown: false,
        spendPeriods: null,
      },
    )
    expect(preview.usage.showProviderBreakdown).toBe(true)
    expect(preview.preferences.reduceAnimations).toBe(true)
    expect(preview.usage.alwaysShowPacing).toBe(true)
    expect(preview.usage.spendPeriods).toEqual({
      first: "Today",
      middle: "7 Days",
      last: "30 Days",
    })
  })
})
