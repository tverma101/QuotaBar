use super::*;

fn automatic_request(redeem: &str, owner: Option<&str>) -> ClaimRequest {
    let mut automatic = request(1_800_000_000.0, redeem);
    automatic.credit_id = Some("target".into());
    automatic.owner_identity = owner.map(str::to_string);
    automatic.automatic = true;
    automatic
}

#[test]
fn a_non_successful_credit_list_is_never_parsed_as_a_match() {
    for automatic in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let config = config(dir.path(), automatic.then_some("acct-456"));
        let mut claim = request(
            1_800_000_000.0,
            if automatic {
                "http-500-auto"
            } else {
                "http-500-manual"
            },
        );
        if automatic {
            claim = automatic_request("http-500-auto", None);
        }
        let http = MockClient::new(vec![MockClient::json(
            500,
            &list_body("target", 1_800_000_000.0),
        )]);
        let result = claim_with_http(&config, &claim, &context(1_799_999_700.0), http.clone());
        assert_eq!(result.outcome, ResetClaimOutcome::Failed);
        assert_eq!(result.credit_id, None);
        let requests = http.requests.lock().unwrap();
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].method, "GET");
    }
}

#[test]
fn an_automatic_request_for_another_verified_account_does_no_io() {
    let dir = tempfile::tempdir().unwrap();
    let config = config(dir.path(), None);
    let automatic = automatic_request("owner-mismatch-auto", Some("acct-other"));
    let http = MockClient::new(Vec::new());
    let result = claim_with_http(&config, &automatic, &context(1_799_999_700.0), http.clone());
    assert_eq!(result.outcome, ResetClaimOutcome::Failed);
    assert_eq!(result.credit_id, None);
    assert!(http.requests.lock().unwrap().is_empty());
}

#[test]
fn a_cancelled_first_automatic_attempt_does_not_become_a_replay() {
    let expiry = 1_800_000_000.0;
    let dir = tempfile::tempdir().unwrap();
    let config = config(dir.path(), Some("acct-456"));
    let automatic = automatic_request("cancelled-preflight-auto", Some("acct-456"));
    let first_http = MockClient::new(vec![MockClient::json(200, &list_body("target", expiry))]);
    let times = std::cell::RefCell::new([expiry - 30.0, expiry - 301.0].into_iter());
    let first = claim_with_clock(
        &config,
        &automatic,
        &context(expiry - 30.0),
        first_http.clone(),
        &|| times.borrow_mut().next().unwrap(),
    );
    assert_eq!(first.outcome, ResetClaimOutcome::Cancelled);
    {
        let requests = first_http.requests.lock().unwrap();
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].method, "GET");
    }

    let second_http = MockClient::new(vec![MockClient::json(200, r#"{"credits":[]}"#)]);
    let second = claim_with_http(
        &config,
        &automatic,
        &context(expiry - 30.0),
        second_http.clone(),
    );
    assert_eq!(second.outcome, ResetClaimOutcome::NoCredit);
    let requests = second_http.requests.lock().unwrap();
    assert_eq!(
        requests.len(),
        1,
        "the re-enabled first attempt must preflight again"
    );
    assert_eq!(requests[0].method, "GET");
}
