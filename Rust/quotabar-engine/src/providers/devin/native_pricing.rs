//! Devin's own SWE rate card for self-serve Desktop/CLI extra usage (Swift `DevinNativePricing`).
//!
//! Rates from <https://docs.devin.ai/desktop/models> are dated: a metered call prices at the card
//! in effect when it ran, except that the documented free promotional windows price at the adjacent
//! discounted card rather than zero. The breakdown is a value-of-usage estimate, not a billing
//! statement: zeroed rows read as missing pricing and fold the heaviest models into Other. The
//! boundaries below are the same Pacific-midnight (08:00 UTC) instants the Swift engine uses, so an
//! old transcript folds to the same dollars as the app.
//!
//! This is deliberately a *native* card, not a shared-catalog alias: the SWE models are not in the
//! public catalogues, and folding them through a fuzzy match would silently change historical cost.

use crate::pricing::catalog::normalized_key;
use crate::pricing::{ModelRates, TokenBreakdown};

// Pacific-midnight / published UTC boundaries (epoch seconds, with their ISO spelling).
const SWE2_DOCUMENTED_RATES: f64 = 1_794_211_200.0; // 2026-11-09T08:00:00Z
const SWE2_LIST: f64 = 1_798_790_400.0; // 2027-01-01T08:00:00Z
const FLASH_LAUNCH: f64 = 1_793_779_200.0; // 2026-11-04T08:00:00Z
const SWE21_LAUNCH: f64 = 1_795_507_200.0; // 2026-11-24T08:00:00Z
const SWE21_LIST: f64 = 1_801_382_400.0; // 2027-01-31T08:00:00Z

const EFFORTS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DevinNativePricing {
    Swe2,
    Flash,
    Swe21,
    Ultrafast,
}

impl DevinNativePricing {
    /// Recognize a model spelling, including an effort suffix (`swe-2-max`, `SWE-2.1 (Max)`,
    /// `swe-2.1-ultrafast-high`) that folds into the base model's rate.
    pub fn from_model(model: &str) -> Option<Self> {
        let lowered = model.to_ascii_lowercase();
        let without_parens: String = lowered.chars().filter(|c| *c != '(' && *c != ')').collect();
        let key = normalized_key(&without_parens);
        if let Some(exact) = Self::from_key(&key) {
            return Some(exact);
        }
        let dash = key.rfind('-')?;
        if !EFFORTS.contains(&&key[dash + 1..]) {
            return None;
        }
        Self::from_key(&key[..dash])
    }

    fn from_key(key: &str) -> Option<Self> {
        match key {
            "swe-2" => Some(Self::Swe2),
            "swe-2-flash" => Some(Self::Flash),
            "swe-2-1" => Some(Self::Swe21),
            "swe-2-1-ultrafast" => Some(Self::Ultrafast),
            _ => None,
        }
    }

    /// The single identity rows fold under, regardless of the effort spelling that arrived.
    pub fn canonical_name(self) -> &'static str {
        match self {
            Self::Swe2 => "swe-2",
            Self::Flash => "swe-2-flash",
            Self::Swe21 => "swe-2.1",
            Self::Ultrafast => "swe-2.1-ultrafast",
        }
    }

    /// Dollars for one metered call at the rate in effect at `timestamp` (epoch seconds), or `None`
    /// when the call predates published rates or uses a cache-write lane the card does not price.
    pub fn estimate(self, tokens: &TokenBreakdown, timestamp: f64) -> Option<f64> {
        match self {
            Self::Swe2 => {
                if timestamp < SWE2_DOCUMENTED_RATES {
                    return None;
                }
                if timestamp < SWE2_LIST {
                    PROMO.estimate(tokens)
                } else {
                    SWE2_REGULAR.estimate(tokens)
                }
            }
            Self::Flash => {
                if timestamp < FLASH_LAUNCH {
                    return None;
                }
                FLASH_REGULAR.estimate(tokens)
            }
            Self::Swe21 => {
                if timestamp < SWE21_LAUNCH {
                    return None;
                }
                if timestamp < SWE21_LIST {
                    PROMO.estimate(tokens)
                } else {
                    SWE21_REGULAR.estimate(tokens)
                }
            }
            Self::Ultrafast => {
                if timestamp < SWE21_LAUNCH {
                    return None;
                }
                ULTRAFAST_REGULAR.estimate(tokens)
            }
        }
    }
}

/// Devin's internal context-compaction lane reports as `compactor` and has no published rate.
/// It runs inside the harness rather than on a model the user selects, so its usage estimates at
/// the SWE-2.1 card — the harness family current sessions run on — and usage predating that card
/// falls back to the promo rates instead of staying unpriced.
pub fn compactor_estimate(tokens: &TokenBreakdown, timestamp: f64) -> Option<f64> {
    DevinNativePricing::Swe21
        .estimate(tokens, timestamp)
        .or_else(|| PROMO.estimate(tokens))
}

#[derive(Clone, Copy)]
struct Price {
    input: f64,
    output: f64,
    cache_read: f64,
    cache_write: Option<f64>,
}

impl Price {
    fn estimate(self, tokens: &TokenBreakdown) -> Option<f64> {
        // Keep measured tokens unpriced rather than guessing a rate for a lane the card omits.
        if self.cache_write.is_none() && (tokens.cache_write_5m > 0 || tokens.cache_write_1h > 0) {
            return None;
        }
        let mut rates = ModelRates::new(
            self.input,
            self.output,
            self.cache_write.unwrap_or(0.0),
            self.cache_read,
        );
        rates.cache_write_1h_per_million = self.cache_write;
        Some(rates.cost_dollars(tokens, None, false))
    }
}

const PROMO: Price = Price {
    input: 0.50,
    output: 2.50,
    cache_read: 0.05,
    cache_write: None,
};
const SWE2_REGULAR: Price = Price {
    input: 3.0,
    output: 15.0,
    cache_read: 0.30,
    cache_write: None,
};
const FLASH_REGULAR: Price = Price {
    input: 0.10,
    output: 0.50,
    cache_read: 0.01,
    cache_write: Some(0.125),
};
const SWE21_REGULAR: Price = Price {
    input: 2.0,
    output: 10.0,
    cache_read: 0.20,
    cache_write: None,
};
const ULTRAFAST_REGULAR: Price = Price {
    input: 5.0,
    output: 25.0,
    cache_read: 0.50,
    cache_write: None,
};

#[cfg(test)]
mod tests {
    use super::*;

    fn metered() -> TokenBreakdown {
        TokenBreakdown {
            input: 1_000_000,
            cache_read: 1_000_000,
            output: 1_000_000,
            ..Default::default()
        }
    }

    fn at(iso: &str) -> f64 {
        crate::time::parse_iso8601(iso).unwrap()
    }

    fn assert_cost(model: DevinNativePricing, iso: &str, expected: f64, tokens: &TokenBreakdown) {
        let actual = model
            .estimate(tokens, at(iso))
            .unwrap_or_else(|| panic!("{model:?} at {iso} should be priced"));
        assert!(
            (actual - expected).abs() < 1e-6,
            "{model:?} at {iso}: expected {expected}, got {actual}"
        );
    }

    #[test]
    fn swe_rates_change_at_published_pacific_boundaries() {
        let tokens = metered();
        assert_cost(
            DevinNativePricing::Swe2,
            "2026-12-01T07:59:59Z",
            3.05,
            &tokens,
        );
        assert_cost(
            DevinNativePricing::Swe2,
            "2026-12-01T08:00:00Z",
            3.05,
            &tokens,
        );
        assert_cost(
            DevinNativePricing::Swe2,
            "2027-01-01T08:00:00Z",
            18.30,
            &tokens,
        );
        assert_cost(
            DevinNativePricing::Swe21,
            "2026-12-09T07:59:59Z",
            3.05,
            &tokens,
        );
        assert_cost(
            DevinNativePricing::Swe21,
            "2026-12-09T08:00:00Z",
            3.05,
            &tokens,
        );
        assert_cost(
            DevinNativePricing::Swe21,
            "2027-01-31T07:59:59Z",
            3.05,
            &tokens,
        );
        assert_cost(
            DevinNativePricing::Swe21,
            "2027-01-31T08:00:00Z",
            12.20,
            &tokens,
        );
        assert_cost(
            DevinNativePricing::Ultrafast,
            "2026-11-25T08:00:00Z",
            30.50,
            &tokens,
        );
    }

    #[test]
    fn flash_prices_at_the_regular_card_from_launch() {
        let mut tokens = metered();
        tokens.cache_write_5m = 1_000_000;
        assert_cost(
            DevinNativePricing::Flash,
            "2026-12-04T17:59:59Z",
            0.735,
            &tokens,
        );
        assert_cost(
            DevinNativePricing::Flash,
            "2026-12-04T18:00:00Z",
            0.735,
            &tokens,
        );
        // swe-2.1 promo rates do not publish a cache-write lane: keep the tokens, not a guess.
        assert_eq!(
            DevinNativePricing::Swe21.estimate(&tokens, at("2026-12-09T08:00:00Z")),
            None
        );
    }

    #[test]
    fn compactor_estimates_at_the_swe21_card_across_eras() {
        let tokens = metered();
        // Current-era usage prices at the promo card, post-list usage at list rates.
        assert_eq!(
            super::compactor_estimate(&tokens, at("2026-12-05T08:00:00Z")),
            DevinNativePricing::Swe21.estimate(&tokens, at("2026-12-05T08:00:00Z"))
        );
        assert_eq!(
            super::compactor_estimate(&tokens, at("2027-02-01T08:00:00Z")),
            Some(12.20)
        );
        // Usage predating the swe-2.1 card still estimates at the promo card rather than
        // staying unpriced — the compactor lane is undocumented, so its proxy does not
        // carve out a launch boundary.
        assert_eq!(
            super::compactor_estimate(&tokens, at("2026-11-15T08:00:00Z")),
            Some(3.05)
        );
    }

    #[test]
    fn call_predating_published_rates_is_unpriced() {
        let tokens = metered();
        assert_eq!(
            DevinNativePricing::Swe2.estimate(&tokens, at("2026-11-09T07:59:59Z")),
            None
        );
        assert_eq!(
            DevinNativePricing::Flash.estimate(&tokens, at("2026-11-04T07:59:59Z")),
            None
        );
        assert_eq!(
            DevinNativePricing::Ultrafast.estimate(&tokens, at("2026-11-24T07:59:59Z")),
            None
        );
    }

    #[test]
    fn effort_variants_map_to_one_model_with_unknown_model_fallback() {
        assert_eq!(
            DevinNativePricing::from_model("swe-2-max"),
            Some(DevinNativePricing::Swe2)
        );
        assert_eq!(
            DevinNativePricing::from_model("SWE-2.1 (Max)"),
            Some(DevinNativePricing::Swe21)
        );
        assert_eq!(
            DevinNativePricing::from_model("swe-2-1-ultrafast-high"),
            Some(DevinNativePricing::Ultrafast)
        );
        assert_eq!(
            DevinNativePricing::from_model("swe-2-flash-low"),
            Some(DevinNativePricing::Flash)
        );
        // Unknown and malformed names fall back to the shared catalogue in the fold.
        assert_eq!(DevinNativePricing::from_model("gpt-5"), None);
        assert_eq!(DevinNativePricing::from_model("swe-2-turbo"), None);
        assert_eq!(DevinNativePricing::from_model(""), None);
    }
}
