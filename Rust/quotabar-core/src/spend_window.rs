//! Numeric rollup of a provider's retained daily spend for a dashboard period.

const TOKEN_SATURATED: u8 = 1;
const COST_INCOMPLETE: u8 = 2;
const COST_UNEXPLAINED: u8 = 4;
const COST_ESTIMATED: u8 = 8;

#[repr(C)]
pub struct SpendDay {
    tokens: i64,
    dollars: f64,
    flags: u8,
}

#[repr(C)]
#[derive(Default)]
pub struct SpendTotal {
    tokens: i64,
    dollars: f64,
    has_dollars: u8,
    token_saturated: u8,
    estimated: u8,
    incomplete_cost: u8,
}

fn rollup(days: &[SpendDay], partial: bool) -> SpendTotal {
    let mut total = SpendTotal {
        incomplete_cost: u8::from(partial),
        ..Default::default()
    };
    let mut unexplained = false;
    let mut dollar_overflow = false;
    for day in days {
        let tokens = day.tokens.max(0);
        total.token_saturated |= u8::from(
            day.flags & TOKEN_SATURATED != 0 || total.tokens.checked_add(tokens).is_none(),
        );
        total.tokens = total.tokens.saturating_add(tokens);

        if day.flags & COST_UNEXPLAINED != 0 {
            unexplained = true;
            total.incomplete_cost = 1;
            continue;
        }
        if !day.dollars.is_finite() || day.dollars < 0.0 {
            total.incomplete_cost |= u8::from(tokens > 0);
            continue;
        }
        if dollar_overflow {
            continue;
        }
        let next = total.dollars + day.dollars;
        if next.is_finite() {
            total.dollars = next;
            total.has_dollars = 1;
        } else {
            dollar_overflow = true;
            total.incomplete_cost = 1;
        }
        total.incomplete_cost |= u8::from(day.flags & COST_INCOMPLETE != 0);
        total.estimated |= u8::from(day.flags & COST_ESTIMATED != 0);
    }

    if unexplained {
        total.dollars = 0.0;
        total.has_dollars = 0;
        total.estimated = 0;
    }
    total.incomplete_cost |= u8::from(total.tokens > 0 && total.has_dollars == 0);
    total
}

/// # Safety
///
/// If `count` is nonzero, `days` points to `count` initialized, readable records for this call.
#[no_mangle]
pub unsafe extern "C" fn qb_spend_window(
    days: *const SpendDay,
    count: usize,
    partial: u8,
) -> SpendTotal {
    let days = if count == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(days, count) }
    };
    rollup(days, partial != 0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn overflow_keeps_measured_lower_bound_but_an_unexplained_gap_hides_dollars() {
        let mut days = [
            SpendDay {
                tokens: i64::MAX,
                dollars: f64::MAX,
                flags: COST_ESTIMATED,
            },
            SpendDay {
                tokens: 1,
                dollars: f64::MAX,
                flags: 0,
            },
        ];
        let total = rollup(&days, false);
        assert_eq!(total.tokens, i64::MAX);
        assert_eq!(total.dollars, f64::MAX);
        assert_eq!((total.token_saturated, total.incomplete_cost), (1, 1));
        assert_eq!((total.has_dollars, total.estimated), (1, 1));

        days[1].flags = COST_UNEXPLAINED;
        let total = rollup(&days, false);
        assert_eq!(total.tokens, i64::MAX);
        assert_eq!(total.dollars, 0.0);
        assert_eq!((total.has_dollars, total.estimated), (0, 0));
    }
}
