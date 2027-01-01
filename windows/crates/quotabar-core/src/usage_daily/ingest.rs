use std::sync::LazyLock;

/// Prepare once per batch. Equal rescans produce no writes or change notifications.
pub(super) static UPSERT: LazyLock<String> = LazyLock::new(|| {
    // Merge contract: a projection measuring fewer token fields only fills gaps; it cannot
    // shrink or erase measured values. NULL means "not measured here", never a retraction,
    // so it never overwrites a stored value.
    //
    // A local log scan that counts fewer tokens for a day also only fills gaps: the logs were
    // rotated or deleted, and the usage still happened. An equal or larger count replaces the
    // row, so repricing may move cost down. Cursor billing is re-read from the server, so an
    // equally complete billing row is a correction and may move a day down.
    //
    // Cursor emits transcript estimates before it tries the dashboard export.
    // Both export kinds (and legacy exports whose provenance is unknown) survive a
    // transcript-only refresh. Equally complete new exports can correct a day.
    let replaces = "((excluded.total_tokens IS NOT NULL) + (excluded.input_tokens IS NOT NULL) + (excluded.output_tokens IS NOT NULL)
            >= (usage_daily.total_tokens IS NOT NULL) + (usage_daily.input_tokens IS NOT NULL) + (usage_daily.output_tokens IS NOT NULL)
        AND (excluded.source IN ('cursor_billing', 'cursor_billing_csv', 'cursor_events')
            OR COALESCE(excluded.total_tokens, 0) >= COALESCE(usage_daily.total_tokens, 0)))";
    let value = |column: &str| {
        format!(
            "CASE WHEN {replaces}
                THEN COALESCE(excluded.{column}, usage_daily.{column})
                ELSE COALESCE(usage_daily.{column}, excluded.{column}) END"
        )
    };
    let label = |column: &str| {
        format!(
            "CASE WHEN {replaces}
                AND (excluded.cost_usd IS NOT NULL) >= (usage_daily.cost_usd IS NOT NULL)
                THEN excluded.{column} ELSE usage_daily.{column} END"
        )
    };
    // The source must describe the cost which survives the merge, even if the
    // incoming projection is too partial to replace tokens but fills a cost gap.
    // Otherwise an estimated cost can inherit a stale confirmed-billing label.
    let cost_source = format!(
        "CASE
            WHEN excluded.cost_usd IS NOT NULL
                AND (usage_daily.cost_usd IS NULL OR {replaces})
                THEN excluded.source
            WHEN usage_daily.cost_usd IS NOT NULL THEN usage_daily.source
            WHEN {replaces} THEN excluded.source
            ELSE usage_daily.source END"
    );
    // Keep an existing breakdown when a client sends the same measurements
    // without model metadata. A different total or a billing correction invalidates it.
    let same_measurement = "excluded.total_tokens IS usage_daily.total_tokens
        AND excluded.source = usage_daily.source
        AND (excluded.cost_usd IS NULL OR excluded.cost_usd IS usage_daily.cost_usd)";
    let qualification = |column: &str| format!(
        "CASE WHEN {replaces} AND excluded.total_tokens IS NOT NULL
            THEN COALESCE(excluded.{column}, usage_daily.{column})
            ELSE usage_daily.{column} END"
    );
    let fields = [
        ("display_name", label("display_name")),
        ("total_tokens", value("total_tokens")),
        ("input_tokens", value("input_tokens")),
        ("output_tokens", value("output_tokens")),
        ("cost_usd", value("cost_usd")),
        ("source", cost_source),
        ("models_json", format!("CASE
            WHEN NOT {replaces} THEN usage_daily.models_json
            WHEN excluded.models_json IS NOT NULL THEN excluded.models_json
            WHEN {same_measurement} THEN usage_daily.models_json END")),
        // An explicit daily coverage flag also works without a model breakdown. Omission
        // preserves prior coverage on the same observation; false is a real correction.
        ("cost_incomplete", format!("CASE
            WHEN {replaces} AND ?12
                AND (excluded.cost_usd IS NOT NULL OR usage_daily.cost_usd IS NULL)
                THEN excluded.cost_incomplete
            WHEN {same_measurement} AND excluded.models_json IS NULL THEN usage_daily.cost_incomplete
            WHEN {replaces} AND excluded.cost_usd IS NOT NULL THEN usage_daily.cost_incomplete
            WHEN {replaces} AND excluded.total_tokens > usage_daily.total_tokens THEN 1
            WHEN NOT {replaces} AND usage_daily.cost_usd IS NULL
                AND excluded.cost_usd IS NOT NULL THEN 1
            ELSE usage_daily.cost_incomplete END")),
        ("token_count_saturated", qualification("token_count_saturated")),
        ("is_partial", qualification("is_partial")),
    ];
    // Compare the merged values, not the input: a smaller scan often changes nothing.
    let assignments = fields
        .iter()
        .map(|(key, expr)| format!("{key} = {expr}"))
        .collect::<Vec<_>>()
        .join(", ");
    let changes = fields
        .iter()
        .map(|(key, expr)| format!("usage_daily.{key} IS NOT ({expr})"))
        .collect::<Vec<_>>()
        .join(" OR ");
    format!(
        "INSERT INTO usage_daily (
            instance_id, day_key, display_name, total_tokens, input_tokens,
            output_tokens, cost_usd, source, ingested_at_ms, models_json, cost_incomplete,
            token_count_saturated, is_partial
        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?13, ?14)
        ON CONFLICT(instance_id, day_key) DO UPDATE SET
            {assignments}, ingested_at_ms = excluded.ingested_at_ms
        WHERE (usage_daily.source NOT IN ('cursor_billing', 'cursor_billing_csv', 'cursor_events')
                OR excluded.source != 'cursor_transcripts')
            AND ({changes})"
    )
});
