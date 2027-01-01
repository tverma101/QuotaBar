//! Presentation comparison shared by synthetic provider fixtures.

use super::*;
use serde_json::Value;

/// Keep output fields, order and measurements. Normalize absent optional values, color case and
/// insignificant decimal zeroes in dollar text only. Never round or normalize measured numbers.
pub(super) fn presentation(output: &PluginOutput) -> Value {
    fn normalize(value: &mut Value) {
        match value {
            Value::Object(fields) => {
                fields.retain(|_, value| !value.is_null());
                if let Some(Value::String(color)) = fields.get_mut("color") {
                    color.make_ascii_lowercase();
                }
                if let Some(Value::String(text)) = fields.get_mut("value")
                    && text.starts_with('$')
                    && let Some((_, fraction)) = text.split_once('.')
                    && !fraction.is_empty()
                    && fraction.bytes().all(|byte| byte.is_ascii_digit())
                {
                    *text = text.trim_end_matches('0').trim_end_matches('.').to_string();
                }
                for value in fields.values_mut() {
                    normalize(value);
                }
            }
            Value::Array(values) => values.iter_mut().for_each(normalize),
            _ => {}
        }
    }
    let mut value = serde_json::to_value(output).unwrap();
    let fields = value.as_object_mut().unwrap();
    // Identity and icon are checked separately, not part of the provider's measured response.
    for key in ["providerId", "displayName", "iconUrl"] {
        fields.remove(key);
    }
    normalize(&mut value);
    value
}

#[test]
fn presentation_keeps_meaningful_amount_changes_and_row_order() {
    let make = |value: &str| {
        serde_json::from_value::<PluginOutput>(serde_json::json!({
        "providerId":"openrouter", "displayName":"OpenRouter", "iconUrl":"icon", "plan":null,
        "lines":[{"type":"text","label":"Today","value":value,"color":null,"subtitle":null,"modelBreakdown":null,"statusDot":null,"expiryTooltip":null}]
    })).unwrap()
    };
    assert_eq!(presentation(&make("$1.00")), presentation(&make("$1")));
    assert_ne!(presentation(&make("$1.01")), presentation(&make("$1")));
    assert_ne!(presentation(&make("$1.001")), presentation(&make("$1")));
    let mut ordered = make("$1");
    let mut second = ordered.lines[0].clone();
    if let MetricLine::Text { label, .. } = &mut second {
        *label = "This Week".into();
    }
    ordered.lines.push(second);
    let mut reversed = ordered.clone();
    reversed.lines.reverse();
    assert_ne!(presentation(&ordered), presentation(&reversed));
}
