use crate::scan::{Reader, Record, Writer};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::sync::Arc;

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub(super) struct Context {
    pub account: Option<Arc<str>>,
    pub session: Option<Arc<str>>,
    pub turn: Option<Arc<str>>,
    pub effort: Option<Arc<str>>,
    pub t3_origin: bool,
    pub native: bool,
}

impl Context {
    pub(super) fn session(&mut self, payload: &Map<String, Value>) {
        self.session = field(payload, "id").or_else(|| field(payload, "session_id"));
        self.native = payload.get("model_provider").and_then(Value::as_str) == Some("openai");
        self.account = payload
            .get("account_scoped")
            .and_then(Value::as_bool)
            .filter(|scoped| *scoped)
            .and_then(|_| field(payload, "creator_account_id"));
        self.t3_origin = payload
            .get("originator")
            .and_then(Value::as_str)
            .is_some_and(|origin| origin.to_ascii_lowercase().contains("t3"));
    }

    pub(super) fn turn(&mut self, payload: &Map<String, Value>) {
        self.turn = field(payload, "turn_id");
        self.effort = field(payload, "effort").or_else(|| field(payload, "reasoning_effort"));
        // Later turn-level evidence takes precedence over the initial session identity.
        if payload.contains_key("account_id") {
            self.account = field(payload, "account_id");
        }
        if payload.contains_key("model_provider") {
            self.native = payload.get("model_provider").and_then(Value::as_str) == Some("openai");
        }
    }
}

fn field(object: &Map<String, Value>, name: &str) -> Option<Arc<str>> {
    let value = object.get(name)?.as_str()?.trim();
    (!value.is_empty() && value.len() <= 180).then(|| Arc::from(value))
}

impl Record for Context {
    fn encode(&self, writer: &mut Writer) {
        writer.opt_str(self.account.as_deref());
        writer.opt_str(self.session.as_deref());
        writer.opt_str(self.turn.as_deref());
        writer.opt_str(self.effort.as_deref());
        writer.bool(self.t3_origin);
        writer.bool(self.native);
    }

    fn decode(reader: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            account: reader.opt_str()?,
            session: reader.opt_str()?,
            turn: reader.opt_str()?,
            effort: reader.opt_str()?,
            t3_origin: reader.bool()?,
            native: reader.bool()?,
        })
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(super) struct RolloutLimits {
    pub plan: Option<Arc<str>>,
    pub session: Option<QuotaWindow>,
    pub weekly: Option<QuotaWindow>,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub(super) struct QuotaWindow {
    pub used: f64,
    pub reset: Option<f64>,
}

impl RolloutLimits {
    pub(super) fn parse(payload: &Map<String, Value>, at: f64) -> Option<Self> {
        let limits = payload.get("rate_limits")?.as_object()?;
        if !matches!(
            limits.get("limit_id").and_then(Value::as_str),
            Some("codex") | None
        ) || limits.get("limit_name").is_some_and(Value::is_string)
        {
            return None;
        }
        let read = |minutes| {
            ["primary", "secondary"].into_iter().find_map(|key| {
                let window = limits.get(key)?.as_object()?;
                (window.get("window_minutes")?.as_i64()? == minutes).then_some(())?;
                let used = window.get("used_percent")?.as_f64()?;
                let reset = window
                    .get("resets_at")
                    .and_then(Value::as_f64)
                    .filter(|reset| *reset > 0.0 && *reset - at <= minutes as f64 * 60.0 + 300.0);
                (0.0..=100.0)
                    .contains(&used)
                    .then_some(QuotaWindow { used, reset })
            })
        };
        let session = read(300);
        let weekly = read(10_080);
        (session.is_some() || weekly.is_some()).then_some(())?;
        Some(Self {
            plan: field(limits, "plan_type"),
            session,
            weekly,
        })
    }
}

impl Record for RolloutLimits {
    fn encode(&self, writer: &mut Writer) {
        writer.opt_str(self.plan.as_deref());
        for window in [self.session, self.weekly] {
            writer.opt_f64(window.map(|w| w.used));
            writer.opt_f64(window.and_then(|w| w.reset));
        }
    }

    fn decode(reader: &mut Reader<'_>) -> Option<Self> {
        let plan = reader.opt_str()?;
        let mut window = || {
            let used = reader.opt_f64()?;
            let reset = reader.opt_f64()?;
            Some(used.map(|used| QuotaWindow { used, reset }))
        };
        Some(Self {
            plan,
            session: window()?,
            weekly: window()?,
        })
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(super) struct Evidence {
    pub context: Arc<Context>,
    pub limits: Option<RolloutLimits>,
}

impl Record for Evidence {
    fn encode(&self, writer: &mut Writer) {
        self.context.encode(writer);
        writer.bool(self.limits.is_some());
        if let Some(limits) = &self.limits {
            limits.encode(writer);
        }
    }

    fn decode(reader: &mut Reader<'_>) -> Option<Self> {
        let context = Arc::new(Context::decode(reader)?);
        let limits = if reader.bool()? {
            Some(RolloutLimits::decode(reader)?)
        } else {
            None
        };
        Some(Self { context, limits })
    }
}
