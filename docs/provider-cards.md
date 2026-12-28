# Provider Cards

Add a service QuotaBar doesn't support yet with one command, on macOS, without rebuilding the app.

## Add a card from a URL

```sh
quotabar provider card new https://api.example.com/v1/usage
```

QuotaBar asks for the API key without showing it, checks the service live, and picks rows from field names it
recognizes: amounts beside a limit, percentages, money, tokens, requests, and credits. It prints each row
with its live value, then adds the card. If a check fails, nothing is saved.

To choose the rows yourself, look at the fields first:

```sh
quotabar provider card fields https://api.example.com/v1/usage
quotabar provider card new "https://api.example.com/v1/usage?from={start}" --name "My Service" --icon bolt.fill \
  --period today,month --value "Spend=totals.cost:dollars,totals.tokens:tokens"
```

| Option | Example |
|---|---|
| `--value` | `"Spend=totals.cost:dollars"`. Join fields with `+`, and add more numbers with `,` |
| `--meter` | `"Requests=used/limit:requests@resetsAt"`, or `"Weekly=percent"` |
| `--left` | `"Credits=remaining/limit:credits"`, for a service that reports what is left |
| `--period` | `today`, `month`, or `30-days`. Several, separated by commas, make a row for each |
| `--on-demand`, `--optional` | Behind the caret, or hidden when the service has nothing to report |
| `--name`, `--id`, `--icon`, `--link`, `--header` | Name, ID, SF Symbol, up to two `label=url` buttons, and key header |
| `--key-stdin` | Read the key from a pipe. A key typed as an option is refused, because other apps could see it |
| `--dry-run` | Check the card and print its JSON without saving |

## Change a card

```sh
quotabar provider card row my-service /v1/balance --left "Credits=remaining/total:credits"
quotabar provider card row my-service remove "Credits"
quotabar provider card edit my-service --name "My Lab" --icon cloud.fill
quotabar provider card key my-service      # replace the key
quotabar provider card test my-service     # read every row now
quotabar provider card show my-service     # print the JSON
```

A row with the same title replaces the old one. Order rows, pin them, and hide them with `quotabar customize`.

## Add a card from a file

```sh
quotabar provider card add my-service.json
quotabar provider card list
quotabar provider card remove my-service
```

QuotaBar checks the file and keeps its own copy, so the card survives app updates. A running app picks up
the change by itself. Then open the card in **Customize** and paste your API key.

A new card starts turned on, with nothing in the menu bar. It takes its alphabetical place among the
providers, or goes last if you already have a saved order. Adding a file with the same `id` replaces
the card and keeps its key, unless the `host` changed. Removing a card also deletes its key.

## Write your own

A card can use a service with an HTTPS API that accepts an API key and returns usage as JSON. Start from
[`example.json`](provider-cards/example.json), which describes a made-up service.

| Field | Meaning |
|---|---|
| `version` | Always `1` |
| `id`, `name` | A short lowercase ID and the name on the card. Built-in provider names are taken. |
| `host` | The API's domain, such as `api.example.com` |
| `apiKeyHeader` | Optional `X-` header for the key. Without it, the key is sent as `Authorization: Bearer`. |
| `icon` | Optional SF Symbol name, such as `bolt.fill` |
| `links` | Up to two buttons, each with a `label` and an `https` `url` |
| `metrics` | 1 to 12 rows |

Each metric has an `id`, a `title`, a `request`, and either `values` or `meter`:

- **`request`**: a `path` and optional `query`. `{start}` and `{end}` become the times for the metric's
  `period`: `today`, `month`, or `last30Days`. Rows with the same request share one call.
- **`values`**: up to three numbers. Each adds up its `fields` and shows them in a `unit`: `dollars`, or
  any word, such as `tokens`. `cents` are converted to dollars. Use dots for nested fields, such as
  `totals.billedDollars`, and numbers for list items, such as `data.0.cost`.
- **`meter`**: a bar. `used` alone is a percentage from 0 to 100. Add `limit` and `unit` for an amount, and
  `resetsAt` for a reset time. Set `remaining` to `true` when `used` names what is left.
- **`word`**: a word after a lone dollar amount, such as `left`.
- **`onDemand`**: `true` puts the row behind the card's caret.
- **`optional`**: `true` hides the row when the service answers that this account doesn't have it.

## What a card can and can't do

- It only sends read-only `GET` requests, over HTTPS, to its one host. Redirects are refused.
- It can't run code, read other apps' sign-ins, or use another provider's key.
- The key never goes in the JSON file. QuotaBar saves it separately and ties it to the host.
- The card shows live numbers. For Token Speed, send [local timing receipts](cli.md#custom-provider-usage-on-macos) using the card's ID. Card metrics do not add to Total Spend or History.

Cards are saved in `~/.quotabar/provider-cards/`, with keys in its `keys` folder. Windows doesn't support
provider cards yet.
