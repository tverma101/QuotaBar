use super::*;

fn reading(at: f64, used: f64) -> Reading {
    Reading {
        at,
        used,
        reset: Some(50_000.0),
        plan: Some("pro".into()),
        window: "Session".into(),
        source: Source::Live,
        clock_epoch: Some("awake-a".into()),
        period_seconds: Some(18_000.0),
    }
}

fn series(advances: &[f64]) -> (Vec<Reading>, Vec<Activity>) {
    let mut readings = vec![reading(1_000.0, 3.0)];
    let mut events = Vec::new();
    for (index, advance) in advances.iter().enumerate() {
        let previous = readings.last().unwrap();
        let tokens = Tokens {
            input: 80_000,
            output: 8_000,
            cache_read: 600_000,
            cache_write: 15_000,
            reasoning: 4_000,
        };
        events.push(Activity {
            at: previous.at + 540.0,
            uncovered_since: None,
            tokens,
            workload: Some(Workload {
                mix: "model-a:high:standard".into(),
                weight: 1.0,
            }),
        });
        readings.push(reading(
            1_600.0 + index as f64 * 600.0,
            previous.used + advance,
        ));
    }
    (readings, events)
}

fn result(readings: &[Reading], events: &[Activity]) -> Option<Finding> {
    evaluate(readings, events, readings.last().unwrap().at)
}

#[test]
fn steady_and_insufficient_evidence_stay_quiet() {
    let (readings, activity) = series(&[6.0; 10]);
    assert_eq!(result(&readings, &activity), None);
    let (readings, activity) = series(&[5.0, 5.0, 5.0, 10.0, 10.0, 10.0]);
    assert_eq!(result(&readings, &activity), None);
}

#[test]
fn sustained_1_5x_and_2x_changes_report_the_estimated_ratio() {
    for ratio in [1.5, 2.0] {
        let (readings, activity) = series(&[
            5.0,
            5.0,
            5.0,
            5.0,
            5.0,
            5.0,
            5.0 * ratio,
            5.0 * ratio,
            5.0 * ratio,
        ]);
        let finding = result(&readings, &activity).unwrap();
        assert_eq!(finding.direction, Direction::Faster);
        assert!((finding.ratio - ratio).abs() < 0.0001);
        assert!(finding.detail().contains("Other usage may contribute"));
    }
}

#[test]
fn identifies_slower_and_then_return_to_normal() {
    let (readings, activity) = series(&[10., 10., 10., 10., 10., 10., 5., 5., 5.]);
    assert_eq!(
        result(&readings, &activity).unwrap().direction,
        Direction::Slower
    );
    let (readings, activity) = series(&[5., 5., 5., 5., 5., 5., 10., 10., 10., 5., 5., 5.]);
    let at_peak = evaluate(&readings, &activity, readings[9].at).unwrap();
    assert_eq!(at_peak.direction, Direction::Faster);
    assert_eq!(
        result(&readings, &activity).unwrap().direction,
        Direction::Normal
    );
}

#[test]
fn rounding_and_variable_workload_do_not_become_a_rate_change() {
    let (readings, mut activity) = series(&[5., 6., 5., 6., 5., 6., 8., 8., 7.]);
    for event in &mut activity[6..] {
        event.workload.as_mut().unwrap().weight = 1.5;
    }
    assert_eq!(result(&readings, &activity), None);

    let (mut readings, activity) = series(&[0.55; 70]);
    for reading in &mut readings {
        reading.used = reading.used.round();
        reading.reset = Some(100_000.0);
    }
    assert_eq!(result(&readings, &activity), None);
}

#[test]
fn falls_quiet_across_reset_plan_stale_clock_and_sleep_changes() {
    type Change = fn(&mut [Reading], &mut [Activity]);
    let checks: [Change; 7] = [
        |readings, _| {
            readings[7..]
                .iter_mut()
                .for_each(|r| r.reset = Some(51_000.0))
        },
        |readings, _| {
            readings[7..]
                .iter_mut()
                .for_each(|r| r.plan = Some("plus".into()))
        },
        |readings, _| readings[7].source = Source::Cached,
        |readings, _| {
            readings[7..]
                .iter_mut()
                .for_each(|r| r.clock_epoch = Some("awake-b".into()))
        },
        |readings, activity| {
            readings[7..].iter_mut().for_each(|r| r.at += 3600.0);
            activity[6..].iter_mut().for_each(|a| a.at += 3600.0);
        },
        |readings, _| readings[7].at = readings[6].at - 1.0,
        |readings, _| readings[7].used = 0.0,
    ];
    for (index, change) in checks.into_iter().enumerate() {
        let (mut readings, mut activity) = series(&[5., 5., 5., 5., 5., 5., 10., 10., 10.]);
        change(&mut readings, &mut activity);
        assert_eq!(result(&readings, &activity), None, "variant {index}");
    }
}

#[test]
fn changes_to_model_effort_tier_and_incomplete_coverage_stay_quiet() {
    for mix in [
        "model-b:high:standard",
        "model-a:low:standard",
        "model-a:high:fast",
    ] {
        let (readings, mut activity) = series(&[5., 5., 5., 5., 5., 5., 10., 10., 10.]);
        for event in &mut activity[6..] {
            event.workload.as_mut().unwrap().mix = mix.into();
        }
        assert_eq!(result(&readings, &activity), None);
    }
    let (readings, mut activity) = series(&[5., 5., 5., 5., 5., 5., 10., 10., 10.]);
    activity[7].workload = None;
    assert_eq!(result(&readings, &activity), None);
    activity.remove(7);
    assert_eq!(
        result(&readings, &activity),
        None,
        "movement without any local workload"
    );
}

#[test]
fn holds_back_unsettled_readings_and_can_retract_after_late_arrivals() {
    let (readings, mut activity) = series(&[5., 5., 5., 5., 5., 5., 10., 10., 10.]);
    assert_eq!(
        evaluate(&readings, &activity, readings[9].at - SETTLE),
        None
    );
    assert!(result(&readings, &activity).is_some());
    for late in activity[6..].to_vec() {
        activity.push(late);
    }
    activity.sort_by(|a, b| a.at.total_cmp(&b.at));
    assert_eq!(result(&readings, &activity), None);
}

#[test]
fn persists_across_instances_isolates_accounts_and_recovers_corruption() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::new(dir.path().to_path_buf());
    let exposed = reading(1_000.0, 5.0);
    store
        .update("codex", "account-one", |state| {
            state.record(exposed.clone())
        })
        .unwrap();
    let restarted = Store::new(dir.path().to_path_buf());
    assert_eq!(
        restarted.update("codex", "account-one", |state| state.readings.clone()),
        Some(vec![exposed.clone()])
    );
    assert_eq!(
        restarted.update("codex", "account-two", |state| state.readings.len()),
        Some(0)
    );
    assert_eq!(
        restarted.update("other", "account-one", |state| state.readings.len()),
        Some(0)
    );
    let file = dir.path().join("samples-v1.json");
    let bytes = std::fs::read_to_string(&file).unwrap();
    assert!(!bytes.contains("account-one"));
    std::fs::write(&file, b"{broken").unwrap();
    restarted
        .update("codex", "account-one", |state| {
            assert!(state.readings.is_empty());
            state.record(exposed.clone());
        })
        .unwrap();
    assert_eq!(
        store.update("codex", "account-one", |state| state.readings.len()),
        Some(1)
    );
}

#[test]
fn keeps_account_windows_separate_and_expires_old_findings() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::new(dir.path().to_path_buf());
    store
        .update("codex", "account-a", |state| {
            let session = reading(1_700.0, 20.0);
            let finding = Finding {
                direction: Direction::Faster,
                ratio: 1.5,
                at: 1_200.0,
            };
            state.record(session.clone());
            state.reports.insert(
                "Session".into(),
                super::Report {
                    reset: session.reset.unwrap(),
                    plan: session.plan.clone().unwrap(),
                    clock_epoch: session.clock_epoch.clone(),
                    finding,
                },
            );
            assert_eq!(state.report_for(&session), Some(finding));
            let weekly = Reading {
                window: "Weekly".into(),
                ..session.clone()
            };
            assert_eq!(state.report_for(&weekly), None);
            let reset = Reading {
                reset: Some(60_000.0),
                ..session.clone()
            };
            assert_eq!(state.report_for(&reset), None);
            let expired = Reading {
                at: 10_000.0,
                ..session
            };
            assert_eq!(state.report_for(&expired), None);
        })
        .unwrap();
}

#[test]
fn reset_times_that_drift_by_seconds_are_the_same_window() {
    let (mut readings, activity) = series(&[5.0, 5.0, 5.0, 5.0, 5.0, 5.0, 7.5, 7.5, 7.5]);
    for (index, reading) in readings.iter_mut().enumerate() {
        reading.reset = Some(50_000.0 + [0.0, 1.0, 15.0][index % 3]);
    }
    assert_eq!(
        result(&readings, &activity).unwrap().direction,
        Direction::Faster
    );
}
