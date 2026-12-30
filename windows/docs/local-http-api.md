# Local HTTP API

QuotaBar exposes a read-only HTTP API on the loopback interface so other local apps can consume the same usage data shown in the tray and panel.

**Base URL:** `http://127.0.0.1:6736`

The server starts with the tray app. If the port is already in use, the app logs the bind failure and starts without the API.

## Manual smoke test (curl)

With **QuotaBar running** (tray app started and at least one successful probe has cached data):

```bash
curl -sS http://127.0.0.1:6736/v1/usage
```

You should see **HTTP 200** and a JSON array (possibly empty `[]` before the first successful probe). For one provider:

```bash
curl -sS -i http://127.0.0.1:6736/v1/usage/cursor
```

If nothing listens, check logs for `failed to bind local HTTP API` (port **6736** in use) or confirm the app is actually running.

## Routes

### `GET /v1/usage`

Returns an array of cached usage snapshots for all **enabled** providers, ordered by your plugin settings.

- **200 OK** — JSON array (may be empty `[]` if no cached data exists yet).

### `GET /v1/usage/:providerId`

Returns a single cached usage snapshot for the given provider.

- **200 OK** — JSON object with cached snapshot.
- **204 No Content** — Provider is known but has no cached snapshot yet.
- **404 Not Found** — Provider ID is unknown.

Add `?scope=family` to receive an array of cached snapshots for every matching account, including an empty array when none have data.

### `GET /v1/limits`

Machine-readable limits envelope (`schema: "quotabar.limits.v1"`) derived from **cached** progress lines for enabled providers. Prefer this for automation; `/v1/usage` stays UI-shaped.

- **200 OK** — JSON object with `schema`, `providers`, `errors`.

### `GET /v1/limits/:providerId`

Same envelope scoped to the matching provider or account family.

- **200 OK** — limits document with every matching provider that has a cached snapshot. A known provider without cached data does not appear in `providers`. A failed refresh appears in `errors`.
- **404 Not Found** — Unknown provider.

The Windows CLI uses the same envelope. `quotabar-cli read <provider>` reuses fresh snapshots and refreshes stale or missing data. [CLI guide](../../docs/cli.md#windows)

### `GET /v1/history/quota`

Returns quota snapshot history from local SQLite when **Save usage snapshots after successful refreshes** is enabled in **Settings → Advanced**. A failed SQLite snapshot write does not consume the normal 32-second per-account debounce; the next successful refresh can retry.

- **200 OK** — JSON array (empty `[]` when persist is off or no rows).
- Query: `?limit=200` (default `80`, max `500`).

### `GET /v1/history/daily`

Returns daily token rows from local SQLite (`usage_daily`). Age retention for daily rows uses the local calendar day; quota snapshots still use elapsed 24-hour periods. A retention of zero disables age-based pruning.

- **200 OK** — JSON array (empty `[]` when persist is off or no rows).
- Query: `?limit=120` (default `120`, max `500`).

### `GET /v1/insights`

Returns a lightweight history-derived summary when **Settings → Save usage snapshots** is enabled.

- **200 OK** — JSON object with `generatedAtMs`, `retentionDays`, and `tightest` (instances sorted by highest usage %).
- Query: `?limit=5` (default `5`, max `20`).
- Empty `tightest: []` when persist is off or no rows.

### Unsupported methods

Any method other than `GET` or `OPTIONS` on the above routes returns **405 Method Not Allowed**.

Unknown routes return **404 Not Found**.

## Response Shape

```json
{
  "providerId": "claude",
  "displayName": "Claude",
  "plan": "Team 5x",
  "lines": [
    {
      "type": "progress",
      "label": "Session",
      "used": 42.0,
      "limit": 100.0,
      "format": { "kind": "percent" },
      "resetsAt": "2026-03-26T13:00:00.161Z",
      "periodDurationMs": 18000000,
      "color": null
    },
    {
      "type": "text",
      "label": "Today",
      "value": "$5.17 · 9.2M tokens",
      "color": null,
      "subtitle": null
    },
    {
      "type": "barChart",
      "label": "Usage Trend",
      "points": [
        { "label": "3/25", "value": 1200000.0, "valueLabel": "1.2M tokens" },
        { "label": "3/26", "value": 2400000.0, "valueLabel": "2.4M tokens" }
      ],
      "note": "Estimated from local logs",
      "color": null
    }
  ],
  "fetchedAt": "2026-03-26T11:16:29Z"
}
```

The `lines` array uses the same metric line types as the internal plugin output: `progress`, `text`, `badge`, and `barChart`.

`fetchedAt` is an ISO 8601 timestamp indicating when the snapshot was last successfully fetched.

`iconUrl` is intentionally omitted from the API response to keep payloads small.

## Filtering and Caching Behavior

- The collection endpoint (`/v1/usage`) returns **enabled providers only**, in the order defined by your plugin settings.
- Only **successful** probe results are cached. A failed probe never overwrites a previous successful snapshot.
- The single-provider endpoint (`/v1/usage/:providerId`) works for any known provider, including disabled ones.

## Browser vs CLI access

The API binds to **127.0.0.1 only** (not reachable from other machines). No bearer token — `curl` and scripts work with zero setup:

```bash
curl -sS http://127.0.0.1:6736/v1/usage
```

Cross-origin browser access is blocked: responses omit CORS headers, and requests with a
foreign `Origin`, `Sec-Fetch-Site: cross-site`, or a non-loopback HTTP `Host` are rejected
with **403** before data is returned. The literal Host check also defends against DNS
rebinding. Missing or duplicate security-relevant headers are rejected where applicable;
the server reads the complete bounded request head before checking it.

`OPTIONS` requests from a foreign origin fail too. Local native clients can still read
usage, account labels and history without authentication. Treat the response as private;
this API does not isolate other local processes.

## Error Responses

Error responses use this shape:

```json
{
  "error": "provider_not_found"
}
```

Possible error codes: `provider_not_found`, `not_found`, `method_not_allowed`, `server_busy`, `browser_request_not_allowed`.

`server_busy` returns **503 Service Unavailable** when the local API is already handling the maximum number of concurrent connections. Clients should back off and retry later.
