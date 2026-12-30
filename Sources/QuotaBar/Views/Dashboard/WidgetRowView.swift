import SwiftUI

/// One metric as a row inside a provider's card. The provider mark is drawn once in the card header
/// (not per row), so a row shows only the metric. Layouts:
/// - **Bounded** (`limit != nil`, meter row): the label on the left and the reading ("36% left") on the
///   right of one line, a full-width line meter under it (color = pace verdict, with the even-pace
///   tick), and a quiet footer — the pace warning (flame + run-out time, or "~3% spare") or secondary
///   detail on the left, the reset countdown on the right.
/// - **Unbounded** (`limit == nil`, text-only row): **no bar**. A muted label on the left, a single
///   right-aligned value ("1,503 left") and an optional secondary line ("on-device estimate").
/// - **Stat** (`presentation == .stat`): one cell of a provider's spend strip — a mono micro label over
///   the value, with any second value ("1.6B tokens") beneath. The list lays the cells side by side.
/// Rows size to their own content (variable height). Same `WidgetData` the menu bar uses — only layout differs.
struct WidgetRowView: View {
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback
    enum Presentation: Equatable {
        case row
        case stat
        case resetDetail
    }

    let data: WidgetData
    var providerID: String? = nil
    /// Flips the global relative/absolute reset display. Supplied where the row has the data store
    /// (the dashboard list); `nil` in static contexts like the drag-reorder preview, where the reset
    /// label stays plain text.
    var onToggleResetDisplay: (() -> Void)?
    /// Flips the global Used/Left meter style — the headline's counterpart to the reset toggle.
    /// Same supply rules as `onToggleResetDisplay`.
    var onToggleMeterStyle: (() -> Void)?
    /// True when this text-only row sits directly under another text-only row. Rows don't know
    /// their neighbors — the list supplies it — and both densities use it to pull consecutive
    /// one-liners into a single cluster (Compact a step harder).
    var condensedTop: Bool = false
    var presentation: Presentation = .row
    /// False on a turned-off provider's card: its reset detail renders read-only, because claiming a
    /// credit would refresh a provider the user switched off.
    var allowsLiveActions: Bool = true

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @Environment(\.reduceAnimations) private var reduceAnimations
    @State private var modelHover = HoverPopoverState()
    /// Backs the resets popover's claim flow; `nil` outside the live dashboard (previews, share
    /// renders), which renders the timeline read-only.
    @Environment(\.codexResetClaim) private var codexResetClaim
    @Environment(\.codexResetClaimRouter) private var codexResetClaimRouter
    @Environment(CodexAutoResetCoordinator.self) private var codexAutoReset: CodexAutoResetCoordinator?
    @AppStorage(CodexAutoResetCoordinator.enabledKey) private var autoUseResets = false
    /// Party easter egg: fill meter bars with the party gradient instead of the severity color. Off by
    /// default everywhere else.
    @Environment(\.popoverPartyMode) private var partyMode

    /// The metric label font comes from the density setting: point sizes — not just padding — are
    /// what make Compact read as a denser mode.
    /// The row's horizontal inset inside its card; account quota rows reuse it so they line up.
    static let horizontalInset: CGFloat = 16

    private var labelFont: Font {
        .system(size: density.supportingPointSize + 1, weight: .medium)
    }

    /// Footer and warning copy under a meter.
    private var footerFont: Font {
        .system(size: density.supportingPointSize - 0.5)
    }

    var body: some View {
        switch presentation {
        case .stat:
            statCell
        case .row:
            rowBody
        case .resetDetail:
            resetCreditsDetail(followsHover: false)
        }
    }

    private var rowBody: some View {
        // A row with a concrete reset date derives time-sensitive state (reset countdown, pace marker,
        // "Runs out in …") from the current clock, so it re-renders on a 30s tick — the cadence the
        // original app uses — instead of waiting for the next data refresh. The structural wrapper
        // removes the clock while the AppKit panel is hidden (the panel's SwiftUI tree survives
        // orderOut). Rows without a reset date are static.
        Group {
            if data.resetsAt != nil || !data.expiriesAt.isEmpty {
                VisibilityGatedPeriodicTimeline(every: 30) { _ in
                    rowContent
                }
            } else {
                rowContent
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Self.horizontalInset)
        // Bar rows are multi-line and earn breathing room; single-line text rows (Today / Yesterday /
        // Last 30 Days) stay tighter so consecutive ones read as a cluster, not evenly-spaced
        // full-height rows. This differentiation — not the fonts — is what kills the "jumpy" rhythm.
        // All values come from the global density setting; a text row pulls up against a preceding
        // text row (`condensedTop`) in both densities.
        .padding(.top, topPadding)
        .padding(.bottom, bottomPadding)
    }

    private var topPadding: CGFloat {
        if data.isBounded { return density.barRowPadding }
        return condensedTop ? density.condensedTextRowTopPadding : density.textRowPadding
    }

    private var bottomPadding: CGFloat {
        data.isBounded ? density.barRowPadding : density.textRowPadding
    }

    @ViewBuilder
    private var rowContent: some View {
        if data.isChart, data.hasData {
            // The sparkline owns its own label + bars; a chart with no real points falls through to the
            // unbounded "No data" row below (and so descriptor template data never leaks here).
            UsageSparkline(data: data)
        } else if data.isBounded {
            boundedRow
        } else {
            unboundedRow
        }
    }

    /// Bounded: label + reading → line meter → footer. The three lines are one perceptual unit on the
    /// tight inner step; the row's vertical padding separates it from its neighbors.
    private var boundedRow: some View {
        let state = data.meterState()
        return VStack(alignment: .leading, spacing: density.rowInnerSpacing + 3) {
            boundedLabelRow(state)
            meter(state)
            if hasBoundedFooter(state) {
                boundedFooterRow(state)
            }
        }
        .onChange(of: data.activeSessions) { _, _ in
            if !modelHover.isPinned { modelHover.dismiss() }
        }
        .onDisappear { modelHover.dismiss() }
    }

    /// Label on the left, the reading on the right. The reading keeps its full width; the title
    /// truncates.
    private func boundedLabelRow(_ state: WidgetData.MeterState) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(data.title)
                .font(labelFont)
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            headlineValue(state)
        }
    }

    /// Whether the footer's escalating warning slot has anything to say for this state.
    private func hasWarning(_ state: WidgetData.MeterState) -> Bool {
        switch state {
        case .spent, .runningOut, .closeToLimit: return true
        case .healthy: return data.alwaysShowPacing && state.tooltip != nil
        case .noData, .level: return false
        }
    }

    /// The single escalating warning slot at the start of the footer — one slot, escalating with the
    /// `MeterState`, switching exhaustively so the copy can never contradict the bar. Spent: a flame +
    /// "Limit reached", the terminal state that outranks any pace projection. Running out: a flame +
    /// projected run-out time, read as "Limit in 3h 45m" ⟷ "Limit today at 11:49 PM" (following the
    /// global countdown/exact mode) — clicking the time flips the global mode like the reset label.
    /// Close to limit: a quiet "~3% spare" — the cushion projected at reset. Healthy / level / no-data:
    /// nothing unless "always show pacing" surfaces the projection on blue. Hovering shows the pace
    /// projection at reset.
    @ViewBuilder
    private func warning(_ state: WidgetData.MeterState) -> some View {
        switch state {
        case .spent:
            flameWarning(text: "Limit reached", state: state, accessibility: "Limit reached")
        case .runningOut(let eta, _):
            // `eta == nil` is the float-edge case: the flame stands alone (the projection lives in
            // the tooltip), rather than printing a misleading time. A shown time reads "Limit in 3h
            // 45m" (or the exact "Limit today at …"), carrying its own verb and following the global
            // countdown/exact mode, so — exactly like the reset label — clicking it flips that mode
            // (lifted reorder previews pass no toggle and render it inert).
            flameWarning(text: eta, state: state,
                         accessibility: eta ?? "Will reach limit",
                         action: eta == nil ? nil : onToggleResetDisplay)
        case .closeToLimit(let spare, _):
            Text(spare)
                .font(footerFont)
                .foregroundStyle(Theme.meterFill(.warning))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .hoverTooltip { state.tooltip }
        case .healthy where data.alwaysShowPacing:
            // "Always show pacing" surfaces the projection on the otherwise-silent on-track row: the
            // same quiet secondary note as the amber case, but the cushion ("~33% left at reset")
            // rather than the spare. No flame (blue isn't a warning) and no hover tooltip — the copy
            // already *is* the projection the amber case hides in its tooltip.
            if let projection = state.tooltip {
                Text(projection)
                    .font(footerFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        case .noData, .healthy, .level:
            EmptyView()
        }
    }

    /// Flame icon + optional label text, carrying the state's projection tooltip — shared by the
    /// spent and running-out cases. Only the flame is severity-tinted; the copy stays secondary
    /// (tint on glass is reserved for the symbol). An optional `action` wraps the warning in a
    /// plain button (the run-out time's countdown/exact toggle).
    @ViewBuilder
    private func flameWarning(text: String?, state: WidgetData.MeterState,
                              accessibility: String, action: (() -> Void)? = nil) -> some View {
        let label = HStack(spacing: 3) {
            Image(systemName: "flame.fill")
                .font(.system(size: density.supportingPointSize - 1))
                .foregroundStyle(severityColor(state.severity))
                .accessibilityHidden(true) // the warning text alongside carries the message
            if let text {
                Text(text)
                    .font(footerFont)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .foregroundStyle(severityColor(state.severity))
        .hoverTooltip { state.tooltip }
        .accessibilityLabel(accessibility)

        if let action {
            Button(action: action) { label }
                .buttonStyle(.plain)
        } else {
            label
        }
    }

    /// Bar/copy color for a severity, or the inactive gray when there's none (the no-data track).
    private func severityColor(_ severity: WidgetData.MeterSeverity?) -> AnyShapeStyle {
        severity.map(Theme.meterFill) ?? AnyShapeStyle(Color.secondary)
    }

    /// Quiet line under the meter: the pace warning, then secondary detail (or the Freebuff sessions
    /// badge) on the left, the reset/limit context on the right. The sessions-badge footer stacks
    /// the reset onto a second line when warning + badge + reset don't fit one line (see
    /// `boundedFooterRow`), rather than truncating the badge and the reset together.
    private func hasBoundedFooter(_ state: WidgetData.MeterState) -> Bool {
        hasWarning(state) || data.visibleBoundedDetail() != nil || !activeSessions.isEmpty
            || data.boundedTrailingText() != nil
    }

    @ViewBuilder
    private func boundedFooterRow(_ state: WidgetData.MeterState) -> some View {
        if let detail = data.visibleBoundedDetail(), detail.contains("\n") {
            VStack(alignment: .leading, spacing: density.rowInnerSpacing) {
                if hasWarning(state) || data.boundedTrailingText() != nil {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        warning(state)
                        Spacer(minLength: 8)
                        trailingContext
                    }
                }
                Text(detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(footerFont)
        } else if data.visibleBoundedDetail() == nil, !activeSessions.isEmpty, data.boundedTrailingText() != nil {
            // Only the Freebuff Daily Hours row carries the sessions badge, and its footer can
            // overflow the ~255pt line inside the 320pt panel: a pace warning ("Limit reached",
            // "Limit in …", "~3% spare" — all fixed-size) plus the badge plus an absolute reset
            // label ("Resets tomorrow at 11:59 PM") needs ~340pt, so the flexible badge and
            // reset texts truncated together. Keep the one line when it fits; when it doesn't,
            // stack the reset under the warning/badge at full size instead of squeezing either.
            // The badge and reset are fixed-size in the one-line candidate so `ViewThatFits`
            // measures the true one-line width, not an already-truncated squeeze. Copy and
            // reading order (warning, badge, reset) are identical in both layouts.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    warning(state)
                    activeSessionsBadge
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 8)
                    trailingContext
                        .fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: density.rowInnerSpacing) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        warning(state)
                        activeSessionsBadge
                    }
                    trailingContext
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .font(footerFont)
            .lineLimit(1)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                warning(state)
                // Secondary figure (a percent meter's local dollar context, e.g. "$1.08 of $12"). The row's
                // payload stays the reading; this is context. `boundedDetail` never reaches the tray.
                if let detail = data.visibleBoundedDetail() {
                    Text(detail)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(0)
                } else if !activeSessions.isEmpty {
                    activeSessionsBadge
                }
                Spacer(minLength: 8)
                trailingContext
            }
            .font(footerFont)
            .lineLimit(1)
        }
    }

    private var activeSessions: [FreebuffActiveSession] {
        let currentNow = Date()
        return data.activeSessions.filter { $0.expiresAt > currentNow }
    }

    @ViewBuilder
    private var activeSessionsBadge: some View {
        let currentSessions = activeSessions
        HStack(spacing: 4) {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 5, height: 5)
            Text(currentSessions.count == 1 ? "1 session" : "\(currentSessions.count) sessions")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .layoutPriority(0)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .background {
            panelStyle.shape(cornerRadius: 4)
                .fill(.quaternary)
                .opacity(showActiveSessionsHighlight ? 1 : 0)
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            if case .active = phase {
                modelHover.inlineHover(true)
            } else {
                modelHover.inlineHover(false)
            }
        }
        .onTapGesture {
            guard !currentSessions.isEmpty else { return }
            modelHover.presentForTap()
        }
        .motionAwareHoverPopover(
            isPresented: Binding(
                get: { !currentSessions.isEmpty && modelHover.isPresented },
                set: { if !$0 { modelHover.dismiss() } }
            ),
            reduceAnimations: reduceAnimations
        ) {
            FreebuffActiveSessionsDetail(sessions: currentSessions) { inside in
                modelHover.detailHover(inside)
            }
        }
    }

    private var showActiveSessionsHighlight: Bool {
        !activeSessions.isEmpty && (modelHover.overInline || modelHover.isPresented)
    }

    /// The bounded reading split into the value ("36%") and the lowercase mode word ("left" / "used").
    /// Overrides and no-data rows show as-is with no mode word.
    private var valueParts: (value: String, word: String?) {
        guard data.hasData else { return (WidgetData.noDataHeadline, nil) }
        if let override = data.valueTextOverride { return (override, nil) }
        return (data.valueText, data.displayMode.label.lowercased())
    }

    /// The row's payload — the number the user opened the popover to read — at the end of the label
    /// line. A projected run-out tints it red. When the reading can flip, it is the global Used/Left
    /// toggle, with the opposite reading in its tooltip (the counterpart of the reset label's toggle).
    @ViewBuilder
    private func headlineValue(_ state: WidgetData.MeterState) -> some View {
        let parts = valueParts
        let reading = HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(parts.value)
                .font(.system(size: density.headlineValuePointSize, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(state.severity == .critical
                    ? Theme.meterFill(.critical) : AnyShapeStyle(.primary))
                .figureTransition()
            if let word = parts.word {
                Text(word)
                    .font(.system(size: density.supportingPointSize))
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .contentShape(Rectangle())

        if data.hasMeterStyleToggle, let onToggleMeterStyle {
            Button(action: onToggleMeterStyle) { reading }
                .buttonStyle(.plain)
                // Plain text toggles must not keep a keyboard-navigation focus ring after click.
                .focusEffectDisabled()
                .hoverTooltip { data.meterStyleTooltip }
                .accessibilityLabel(data.headline)
                // The flip's result otherwise exists only in that hover tooltip.
                .accessibilityHint(data.meterStyleTooltip.map { "Show \($0)" } ?? "Toggle between used and left")
        } else {
            reading
                .accessibilityElement(children: .combine)
        }
    }

    /// Reset/limit context on the trailing edge. When it's a concrete reset countdown it becomes a
    /// click target that flips the global relative/absolute mode (with the opposite format in its
    /// tooltip), mirroring the original. Otherwise it's plain text.
    @ViewBuilder
    private var trailingContext: some View {
        if let text = data.boundedTrailingText() {
            if data.hasResetLabel(), let onToggleResetDisplay {
                Button(action: onToggleResetDisplay) {
                    Text(text).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .hoverTooltip { data.resetTooltip() }
                // The opposite format otherwise exists only in that hover tooltip.
                .accessibilityHint(data.resetTooltip().map { "Show \($0)" } ?? "")
            } else {
                Text(text).foregroundStyle(.secondary)
                    .hoverTooltip { data.resetTooltip() }
            }
        }
    }

    /// Unbounded: no bar. Label on the left, with a single right-aligned descriptive line ("1,503 left")
    /// and an optional secondary line ("on-device estimate") beneath it.
    private func tracksPopover<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: data.modelBreakdown) { _, _ in
                if !modelHover.isPinned { modelHover.dismiss() }
            }
            // A refresh can replace the reset credits (count and expiries) while the popover is open;
            // drop it so it never lingers over a stale timeline — except while the claim flow has the
            // popover pinned: the claim's own forced refresh is what changes the credits, and dismissing
            // on it would close the popover before the claim's result banner ever renders. The pinned
            // popover re-renders from the new data instead (the detail view reconciles its own state).
            .onChange(of: data.expiriesAt) { _, _ in
                if !modelHover.isPinned { modelHover.dismiss() }
            }
            .onDisappear { modelHover.dismiss() }
    }

    private var unboundedRow: some View {
        tracksPopover(unboundedRowContent)
    }

    /// The value column reveals the model breakdown on hover, so it lights up under the pointer the way
    /// a Finder / System Settings list row does — the native cue that "this is a target." Lit the moment
    /// the pointer arrives (`overInline`, before the reveal dwell) and held lit while the popover is open,
    /// so the value reads as the popover's source. Both flags live on `modelHover`, so the panel's close
    /// path (`dismissAll`) clears the highlight even though this view's state survives `orderOut`. Only
    /// rows that actually have a breakdown light up.
    private var showValueHighlight: Bool {
        hasHoverPopover && (modelHover.overInline || modelHover.isPresented)
    }

    /// Whether the value column reveals a hover popover: the model breakdown on spend rows, or the
    /// resets timeline on the Codex rate-limit-resets row. One `modelHover` coordinator drives both — a
    /// row is only ever one kind — so lighting the value and anchoring the popover share the spend
    /// row's machinery. The resets row qualifies even at "0 available" (empty `expiriesAt`), so its
    /// empty-state popover stays reachable — but only with real data: a "No data" tile must not open a
    /// popover that reads as "zero credits" (`hasModelBreakdown` already carries its own `hasData`).
    private var hasHoverPopover: Bool {
        data.hasModelBreakdown || (data.showsResetExpiries && data.hasData)
    }

    private var unboundedRowContent: some View {
        HStack(alignment: .center, spacing: 10) {
            labelColumn
            Spacer(minLength: 12)
            interactiveValue(
                VStack(alignment: .trailing, spacing: 2) {
                    HStack(spacing: 4) {
                        expiryStatusDot
                        Text(data.unboundedDetail)
                            .font(.system(size: density.supportingPointSize + 0.5))
                            .monospacedDigit()
                            .foregroundStyle(.primary) // the value is the row's payload — match the bounded headline
                            .figureTransition()
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            // Hover target is the value text itself, not the whole row — the same
                            // per-element pattern the bounded row uses for "x left" and "Resets in …". Reveals
                            // the exact figures the compact value shortens, or "No usage in this period" on a
                            // zero row; nil (no tooltip) on a small, already-full, non-zero row. Suppressed
                            // when the model-breakdown popover is wired up — a text bubble and a popover
                            // fighting over the same hover reads as two competing surfaces, and the panel's
                            // per-model tooltips carry the exact figures instead. The resets row likewise
                            // drops its tooltip — the timeline popover replaces it.
                            .hoverTooltip { hasHoverPopover ? nil : data.unboundedValueTooltip }
                    }
                    if let subtitle = data.unboundedSubtitle {
                        // Secondary, not tertiary: the subtitle is informational ("on-device estimate"),
                        // and tertiary is reserved for inactive content on glass.
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .multilineTextAlignment(.trailing)
            )
        }
    }

    /// The hover/tap machinery shared by the unbounded row's value and a stat cell's value: a quiet
    /// highlight chip, and the model-breakdown or resets popover anchored on the figure.
    private func interactiveValue<Content: View>(_ content: Content) -> some View {
        content
            .background {
                panelStyle.shape(cornerRadius: 6)
                    .fill(.quaternary)
                    .padding(.horizontal, -7)
                    .padding(.vertical, -4)
                    .opacity(showValueHighlight ? 1 : 0)
            }
            .animation(.easeOut(duration: 0.12), value: showValueHighlight)
            // Both the hover trigger and the popover anchor live on the value column, not the whole
            // row: hovering the label (or empty gap) shouldn't reveal the breakdown — only the figure
            // it explains should — and the arrow then centers on that figure, matching the trend
            // popover's anchoring off the sparkline strip. The shape reaches 8pt past the text (past
            // the highlight chip's -7/-4) — the figure alone is a tiny target for the pointer to land
            // on, and a near-miss that lights nothing reads as "not interactive".
            .contentShape(Rectangle().inset(by: -8))
            .onContinuousHover { phase in
                guard hasHoverPopover else {
                    modelHover.dismiss()
                    return
                }
                if case .active = phase {
                    modelHover.inlineHover(true)
                } else {
                    modelHover.inlineHover(false)
                }
            }
            // Tap opens the same popover, with no dwell: hovering a small value is fiddly, and the
            // 400 ms reveal outwaits a quick click. A tap only opens — closing belongs to hover-out
            // and panel close, so a second tap can't tear the surface down. Only rows that actually
            // have a popover respond — a tap on a plain row is a no-op, exactly like hovering it.
            .onTapGesture {
                guard hasHoverPopover else { return }
                modelHover.presentForTap()
            }
            .motionAwareHoverPopover(
                isPresented: Binding(
                    get: { hasHoverPopover && modelHover.isPresented },
                    // A close that skips the `.ended` hover event (popover teardown, refresh, panel
                    // close) removes the detail view, so a plain assignment would strand
                    // `overDetail == true` and block future hides.
                    set: { if !$0 { modelHover.dismiss() } }
                ),
                reduceAnimations: reduceAnimations
            ) {
                if let breakdown = data.modelBreakdown {
                    ModelUsageDetail(title: data.title, breakdown: breakdown) { inside in
                        modelHover.detailHover(inside)
                    }
                } else if data.showsResetExpiries {
                    resetCreditsDetail(followsHover: true)
                }
            }
    }

    private func resetCreditsDetail(followsHover: Bool) -> some View {
        RateLimitResetsDetail(
            count: data.resetCreditCount,
            expiries: data.expiriesAt,
            onHoverChange: { inside in if followsHover { modelHover.detailHover(inside) } },
            onPinChange: followsHover ? { pinned in modelHover.setPinned(pinned) } : nil,
            claim: (allowsLiveActions ? (providerID.flatMap { codexResetClaimRouter?.service(for: $0) }
                ?? (providerID == nil ? codexResetClaim : nil)) : nil).map { service in
                { expiry, redeemRequestID in
                    await service.claim(creditExpiringAt: expiry, redeemRequestID: redeemRequestID)
                }
            },
            autoResetStatus: allowsLiveActions
                ? providerID.flatMap { codexAutoReset?.status(for: $0, enabled: autoUseResets) }
                : nil
        )
    }

    // MARK: - Stat cell

    /// One cell of the spend strip: the period as a mono micro label (with the unknown-pricing mark),
    /// the first value large, and any further values ("1.6B tokens") beneath it, quieter.
    private var statCell: some View {
        let parts = statParts
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 3) {
                Text(data.title)
                    .microLabel(size: 9)
                    .lineLimit(1)
                unknownModelWarningIcon
            }
            interactiveValue(
                VStack(alignment: .leading, spacing: 2) {
                    Text(parts.primary)
                        .font(.system(size: density.supportingPointSize + 3, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(data.hasData ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .figureTransition()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .hoverTooltip { hasHoverPopover ? nil : data.unboundedValueTooltip }
                    if let secondary = parts.secondary {
                        Text(secondary)
                            .font(.system(size: density.supportingPointSize - 1.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: data.modelBreakdown) { _, _ in
            if !modelHover.isPinned { modelHover.dismiss() }
        }
        .onDisappear { modelHover.dismiss() }
    }

    /// The unbounded reading split at its first " · ": "$16.87 · 1.6B tokens" → "$16.87" over
    /// "1.6B tokens". A single value has no second line.
    private var statParts: (primary: String, secondary: String?) {
        Self.statParts(of: data.unboundedDetail)
    }

    static func statParts(of detail: String) -> (primary: String, secondary: String?) {
        let pieces = detail.components(separatedBy: " · ")
        guard pieces.count > 1 else { return (detail, nil) }
        return (pieces[0], pieces.dropFirst().joined(separator: " · "))
    }

    /// Small blue/yellow/red status dot shown just before the value when the row carries reset-credit
    /// expiries — colored by the soonest expiry. The per-credit detail (which credits, expiring when)
    /// lives in the resets popover the value column now reveals on hover, so the dot carries no tooltip
    /// of its own. Renders nothing when no credit is available (an empty `expiriesAt`).
    @ViewBuilder
    private var expiryStatusDot: some View {
        if let severity = data.expirySeverity() {
            Circle()
                .fill(severityColor(severity))
                .frame(width: 6, height: 6)
                .accessibilityLabel(expiryStatusAccessibilityLabel(severity))
        }
    }

    private func expiryStatusAccessibilityLabel(_ severity: WidgetData.MeterSeverity) -> String {
        switch severity {
        case .normal: return "Reset credits expire in more than 7 days"
        case .warning: return "A reset credit expires within 7 days"
        case .critical: return "A reset credit expires within 48 hours"
        }
    }

    private var labelColumn: some View {
        HStack(spacing: 4) {
            Text(data.title)
                // Same point size as the trailing value so the single-line row reads tight; the
                // muted label against the bright value carries the name/value hierarchy.
                .font(.system(size: density.supportingPointSize + 0.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            unknownModelWarningIcon
        }
    }

    /// Amber warning triangle shown just after a spend tile's label (Today / Yesterday / Last 30 Days)
    /// when the period used a model the pricing manifest can't price, so its cost is incomplete. Hovering
    /// lists the unknown model names. Renders nothing otherwise.
    @ViewBuilder
    private var unknownModelWarningIcon: some View {
        if data.hasUnknownModels {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: density.supportingPointSize - 1))
                .foregroundStyle(severityColor(.warning))
                .hoverTooltip { data.unknownModelTooltip }
                .accessibilityLabel("This period used a model with unknown pricing")
        }
    }

    /// Line meter (`LineMeter`): a filled line and knob whose color carries the pace verdict (blue =
    /// well within limits, yellow = projected to land inside the last 10%, red = projected to run out;
    /// `Theme.meterFill` / `MeterState.severity`). Just the empty track without data. A tick marks the
    /// even-pace line on yellow and red bars always, and on blue when "always show pacing" is on.
    /// Hovering shows the pace projection (`MeterState.tooltip`).
    private func meter(_ state: WidgetData.MeterState) -> some View {
        LineMeter(
            fraction: data.fraction,
            hasData: data.hasData,
            fill: partyMode ? PartyMode.meterFill : severityColor(state.severity),
            tick: data.paceTick(for: state),
            knobSize: density.meterKnobSize
        )
        .animation(Motion.spring, value: data.fraction)
        .accessibilityHidden(true)
        .hoverTooltip { state.tooltip }
    }
}
