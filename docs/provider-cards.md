# Provider Cards

Add a service QuotaBar doesn't support yet from a small JSON file, on macOS, without rebuilding the app.

## Add a card

```sh
quotabar provider card add docs/provider-cards/capy.json
quotabar provider card list
quotabar provider card remove capy
```

QuotaBar checks the file and keeps its own copy, so the card survives app updates. A running app picks up
the change by itself. Then open the card in **Customize** and paste your API key.

A new card starts turned on, with nothing in the menu bar. It takes its alphabetical place among the
providers, or goes last if you already have a saved order. Adding a file with the same `id` replaces
the card and keeps its key, unless the `host` changed. Removing a card also deletes its key.

## Capy

[`capy.json`](provider-cards/capy.json) shows [Capy](https://capy.ai) usage. Create a key in Capy under
**Settings → API**.

| Row | Shows |
|---|---|
| Today, This Month | Billed dollars, and input plus output tokens |
| Last 30 Days (On Demand) | The same, including today |
| Balance (On Demand) | Remaining Capy credit, hidden when your account or key has none to report |

Days follow your Mac's time zone. Totals cover everything the key can see, which can be your whole
organization. Tokens include every model route; dollars include only what Capy billed.

## Write your own

A card can use a service with an HTTPS API that accepts an API key and returns usage as JSON. Start from
`capy.json`.

| Field | Meaning |
|---|---|
| `version` | Always `1` |
| `id`, `name` | A short lowercase ID and the name on the card. Built-in provider names are taken. |
| `host` | The API's domain, such as `api.example.com` |
| `apiKeyHeader` | Optional `X-` header for the key. Without it, the key is sent as `Authorization: Bearer`. |
| `links` | Up to two buttons, each with a `label` and an `https` `url` |
| `metrics` | 1 to 12 rows |

Each metric has an `id`, a `title`, a `request`, and either `values` or `meter`:

- **`request`**: a `path` and optional `query`. `{start}` and `{end}` become the times for the metric's
  `period`: `today`, `month`, or `last30Days`. Rows with the same request share one call.
- **`values`**: up to three numbers. Each adds up its `fields` and shows them in a `unit`: `dollars`, or
  any word, such as `tokens`. Use dots for nested fields, such as `totals.billedDollars`.
- **`meter`**: a bar. `used` alone is a percentage from 0 to 100. Add `limit` and `unit` for an amount, and
  `resetsAt` for a reset time.
- **`word`**: a word after a lone dollar amount, such as `left`.
- **`onDemand`**: `true` puts the row behind the card's caret.
- **`optional`**: `true` hides the row when the service answers that this account doesn't have it.

## What a card can and can't do

- It only sends read-only `GET` requests, over HTTPS, to its one host. Redirects are refused.
- It can't run code, read other apps' sign-ins, or use another provider's key.
- The key never goes in the JSON file. QuotaBar saves it separately and ties it to the host.
- Cards show live numbers only. They don't add to Total Spend, History, or Token Speed.

Cards are saved in `~/.quotabar/provider-cards/`, with keys in its `keys` folder. Windows doesn't support
provider cards yet.
