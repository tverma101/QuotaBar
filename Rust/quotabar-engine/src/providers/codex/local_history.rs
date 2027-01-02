use super::*;

#[cfg(test)]
#[path = "local_history_tests.rs"]
mod tests;

impl CodexProvider {
    /// Registered sources contribute native history and optional shared-catalog dollar estimates.
    /// Never consult auth, the shared Router/FCC/pi sources, or quota learning here.
    pub(super) fn history_only_snapshot(
        &self,
        info: &ProviderInfo,
        config: &CodexConfig,
        ctx: &RefreshContext,
    ) -> ProviderSnapshot {
        if ctx.is_cancelled() {
            return cancelled_snapshot(info, ctx);
        }
        if ctx.scope.skips_local_accounting() {
            return ProviderSnapshot::new(info, None, Vec::new(), ctx.now);
        }
        // An empty explicit source list must never fall back to the subscription's default home.
        let homes = config
            .log_homes
            .iter()
            .map(|home| paths::expand_home(home))
            .collect();
        let scanner = CodexSessionScanner::new(self.home.clone(), homes, Vec::new(), None);
        let days = UsageHistoryWindow::lifetime_days(ctx.now, DayZone::Local);
        let pricing = if config.estimate_costs {
            crate::pricing::shared().current(ctx.skip_model_catalog_refresh)
        } else {
            Arc::new(crate::pricing::ModelPricing::default())
        };
        let scan = match scanner.scan_result(days, ctx.now, &pricing, &ctx.cancel) {
            CodexScanResult::Complete(scan) => scan.unwrap_or_default(),
            CodexScanResult::Incomplete => {
                if ctx.is_cancelled() {
                    return cancelled_snapshot(info, ctx);
                }
                qlog!(Error, "codex", "Codex-compatible local history scan failed");
                return ProviderSnapshot::error(info,
                    "Couldn’t read the registered Codex-compatible history. Your saved history has been kept.",
                    ErrorCategory::Decoding, ctx.now);
            }
        };
        // Every dollar in a native-only source is imputed. The native fold leaves this marker
        // implicit, so make it explicit before combining with provider-recorded account costs.
        let estimated_cost_days = scan
            .series
            .daily
            .iter()
            .filter(|day| day.cost_usd.is_some())
            .filter_map(|day| crate::accounting::day_key_from_usage_date(&day.date, DayZone::Local))
            .collect();
        let history = ProviderUsageHistory {
            series: scan.series,
            model_usage: scan.model_usage,
            unknown_models_by_day: scan.unknown_models_by_day,
            api_estimate_by_day: scan.api_estimate_by_day,
            api_estimate_incomplete_days: scan.api_estimate_incomplete_days,
            partial_days: None,
            estimated_cost_days: Some(estimated_cost_days),
        };
        let note = if config.estimate_costs {
            "From your registered Codex-compatible logs. Dollars are model pricing estimates, not billed spend."
        } else {
            "From your registered Codex-compatible logs. Token history only; dollar estimates are disabled."
        };
        let mut lines = Vec::new();
        append_token_usage(
            &history.series,
            &mut lines,
            ctx.now,
            &TokenUsageOptions {
                unknown_models_by_day: if config.estimate_costs {
                    history.unknown_models_by_day.clone()
                } else {
                    Default::default()
                },
                model_usage: history.model_usage.clone(),
                model_source_note: Some(note.into()),
                api_estimate_by_day: history.api_estimate_by_day.clone(),
                estimated_cost_days: history.estimated_cost_days.clone(),
                ..TokenUsageOptions::default()
            },
        );
        append_usage_trend(
            &history.series,
            &mut lines,
            ctx.now,
            note,
            &Default::default(),
            None,
        );
        ProviderSnapshot::new(info, None, lines, ctx.now).with_usage_history(Some(history))
    }
}
