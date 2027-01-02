use crate::limit_speed::{self, Activity, Tokens, Workload};
use crate::pricing::ModelPricing;
use crate::providers::codex::cost::codex_priority_multiplier;
use crate::providers::codex::event::Event;
use crate::providers::codex::router::RouterEvent;
use crate::providers::codex::service_tier::codex_service_tier_multiplier;
use crate::providers::codex::sessions::cost;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

#[derive(Default)]
pub(super) struct ObservedWorkload {
    pub events: Vec<Activity>,
    pub direct: i64,
    pub t3: i64,
    pub router: i64,
    pub unattributed: i64,
}

pub(super) fn workload(
    account: &str,
    native: &[Event],
    router: &[RouterEvent],
    t3: &[limit_speed::t3::Turn],
    pricing: &ModelPricing,
) -> ObservedWorkload {
    let mut out = ObservedWorkload::default();
    let t3_keys: HashSet<_> = t3
        .iter()
        .filter(|turn| turn.strong)
        .map(|turn| (turn.session.as_str(), turn.turn.as_str()))
        .collect();
    let mut native_keys = HashSet::new();
    let mut native_samples = HashSet::new();
    let mut router_ids = HashMap::new();
    let mut router_by_time: Vec<_> = router.iter().collect();
    router_by_time.sort_by(|a, b| a.timestamp.total_cmp(&b.timestamp));
    for event in native {
        let tokens = codex_tokens(event.input, event.cached, event.output, event.reasoning);
        if !native_samples.insert((
            event.timestamp.to_bits(),
            event.model.as_ref(),
            tokens.input,
            tokens.output,
            tokens.cache_read,
            tokens.reasoning,
            event
                .quota
                .as_ref()
                .and_then(|e| e.context.session.as_deref()),
        )) {
            continue;
        }
        let Some(evidence) = event.quota.as_ref() else {
            out.add_unattributed(event.timestamp, tokens);
            continue;
        };
        let context = &evidence.context;
        let key = context.session.as_deref().zip(context.turn.as_deref());
        if let Some(key) = key {
            native_keys.insert(key);
        }
        if context
            .account
            .as_deref()
            .is_some_and(|owner| !owner.eq_ignore_ascii_case(account))
        {
            continue;
        }
        if !context.native || context.account.is_none() {
            // A known non-native route is metered by its provider or router, not as Codex native usage.
            if context.native || context.account.is_none() {
                out.add_unattributed(event.timestamp, tokens);
            }
            continue;
        }
        let begin = router_by_time.partition_point(|row| row.timestamp < event.timestamp - 120.0);
        let end = router_by_time.partition_point(|row| row.timestamp <= event.timestamp + 120.0);
        let mut ambiguous = false;
        let mut matched = false;
        for routed in &router_by_time[begin..end] {
            if codex_tokens(routed.input, routed.cached, routed.output, routed.reasoning) != tokens
            {
                continue;
            }
            if routed
                .request_id
                .as_deref()
                .is_some_and(|id| Some(id) == context.turn.as_deref())
            {
                matched = true;
                break;
            }
            ambiguous = true;
        }
        if matched {
            continue;
        }
        if ambiguous {
            out.add_unattributed(event.timestamp, tokens);
            continue;
        }
        if context.t3_origin || key.is_some_and(|key| t3_keys.contains(&key)) {
            out.t3 = out.t3.saturating_add(tokens.sum());
        } else {
            out.direct = out.direct.saturating_add(tokens.sum());
        }
        out.events.push(Activity {
            at: event.timestamp,
            uncovered_since: None,
            tokens,
            workload: event
                .has_complete_cost_breakdown
                .then(|| weight(event, context.effort.as_deref(), "native", pricing))
                .flatten(),
        });
    }
    for row in router {
        let tokens = codex_tokens(row.input, row.cached, row.output, row.reasoning);
        let Some(id) = row.request_id.as_deref() else {
            out.add_unattributed(row.timestamp, tokens);
            continue;
        };
        if let Some(prior) = router_ids.insert(id, row) {
            if prior != row {
                out.add_unattributed(prior.timestamp, Tokens::default());
                out.add_unattributed(row.timestamp, Tokens::default());
            }
            continue;
        }
        if row.account_id.is_none() && row.account_fingerprint.is_none() {
            out.add_unattributed(row.timestamp, tokens);
            continue;
        }
        out.router = out.router.saturating_add(tokens.sum());
        out.events.push(Activity {
            at: row.timestamp,
            uncovered_since: None,
            tokens,
            workload: (row.complete_cost_breakdown() && row.reasoning <= row.output)
                .then(|| {
                    external_weight(
                        &row.model,
                        tokens,
                        row.effort.as_deref(),
                        row.service_tier.as_deref(),
                        row.timestamp,
                        "router",
                        pricing,
                    )
                })
                .flatten(),
        });
    }
    let mut t3_seen = HashSet::new();
    for turn in t3 {
        let key = (turn.session.as_str(), turn.turn.as_str());
        if turn.strong && (native_keys.contains(&key) || !t3_seen.insert(key)) {
            continue;
        }
        if turn
            .account
            .as_deref()
            .is_some_and(|owner| !owner.eq_ignore_ascii_case(account))
        {
            continue;
        }
        let priced = if turn.complete && turn.account.is_some() && turn.tokens.cache_write == 0 {
            turn.model.as_deref().and_then(|model| {
                external_weight(
                    model,
                    turn.tokens,
                    turn.effort.as_deref(),
                    turn.tier.as_deref(),
                    turn.at,
                    "t3",
                    pricing,
                )
            })
        } else {
            None
        };
        if let Some(workload) = priced {
            out.t3 = out.t3.saturating_add(turn.tokens.sum());
            out.events.push(Activity {
                at: turn.at,
                uncovered_since: None,
                tokens: turn.tokens,
                workload: Some(workload),
            });
        } else {
            out.unattributed = out.unattributed.saturating_add(turn.tokens.sum());
            out.events.push(Activity {
                at: turn.at,
                uncovered_since: Some(turn.started),
                tokens: turn.tokens,
                workload: None,
            });
        }
    }
    out.events.sort_by(|a, b| a.at.total_cmp(&b.at));
    out
}

impl ObservedWorkload {
    fn add_unattributed(&mut self, at: f64, tokens: Tokens) {
        self.unattributed = self.unattributed.saturating_add(tokens.sum());
        self.events.push(Activity {
            at,
            uncovered_since: None,
            tokens,
            workload: None,
        });
    }
}

pub(super) fn codex_tokens(input: i64, cached: i64, output: i64, reasoning: i64) -> Tokens {
    Tokens {
        input: (input - cached).max(0),
        output: (output - reasoning).max(0),
        cache_read: cached,
        cache_write: 0,
        reasoning,
    }
}

fn external_weight(
    model: &str,
    tokens: Tokens,
    effort: Option<&str>,
    tier: Option<&str>,
    at: f64,
    source: &str,
    pricing: &ModelPricing,
) -> Option<Workload> {
    let tier = tier?;
    weight(
        &Event {
            timestamp: at,
            model: Arc::from(model),
            pricing_model: None,
            input: tokens.input.checked_add(tokens.cache_read)?,
            cached: tokens.cache_read,
            output: tokens.output.checked_add(tokens.reasoning)?,
            reasoning: tokens.reasoning,
            total: tokens.sum(),
            has_complete_cost_breakdown: true,
            is_fast: matches!(tier, "fast" | "priority"),
            service_tier: Some(Arc::from(tier)),
            quota: None,
        },
        effort,
        source,
        pricing,
    )
}

fn weight(
    event: &Event,
    effort: Option<&str>,
    source: &str,
    pricing: &ModelPricing,
) -> Option<Workload> {
    let effort = effort.filter(|s| {
        matches!(
            *s,
            "none" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max"
        )
    })?;
    let model = event.model.as_ref();
    if event.pricing_model.is_some() || model.contains("spark") || model.contains("reserve") {
        return None;
    }
    let (canonical, rates) = pricing.evidence_rates(model)?;
    let rate_model = canonical.strip_suffix("-fast").unwrap_or(&canonical);
    let tier = event.service_tier.as_deref().unwrap_or("default");
    let service_multiplier = codex_service_tier_multiplier(rate_model, Some(tier), event.timestamp);
    let multiplier =
        service_multiplier.unwrap_or_else(|| codex_priority_multiplier(rate_model, &rates));
    let amount = cost(
        &rates,
        event,
        rate_model,
        service_multiplier.is_some() || event.is_fast || canonical.ends_with("-fast"),
        multiplier,
    );
    (amount.is_finite() && amount > 0.0).then(|| Workload {
        mix: format!(
            "{source}:{model}:{effort}:{tier}:{multiplier}:{}",
            pricing.aggregate_cache_token()
        ),
        weight: amount,
    })
}
