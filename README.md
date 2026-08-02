# Omise for Crystal

A minimal, dependency-free Crystal client for Omise Payment Links+ hosted checkout and core-API PromptPay charges. The core API is pinned to `2019-05-29`; Payment Links+ uses its separately documented API. Supports Crystal `~> 1.19.2`.

## Installation

Add the shard to your application's `shard.yml`:

```yaml
dependencies:
  omise:
    path: ../omise-crystal
```

Adjust the path to the local checkout relative to your application's `shard.yml`.

Then run `shards install` and require it:

```crystal
require "omise"
```

## Create a hosted Checkout Session

Hosted checkout uses Omise **Payment Links+**, not the legacy core API's `/links` endpoint. Payment Links+ has its own dashboard, API key, hostname, team ID, and template ID. Retrieve these from the [Payment Links+ dashboard](https://linksplus.omise.co/) and its **Settings > API Keys** and **Team Settings** pages.

```crystal
checkout = Omise::PaymentLinksClient.new(
  api_key: ENV["OMISE_PAYMENT_LINKS_API_KEY"]
)

session = checkout.create_checkout_session(
  template_id: ENV["OMISE_PAYMENT_LINKS_TEMPLATE_ID"].to_i64,
  team_id: ENV["OMISE_PAYMENT_LINKS_TEAM_ID"].to_i64,
  amount: 10_000_i64, # THB 100.00 in minor units
  name: "Order #42",
  currency: "THB",
  multiple_usage: false,
  features: {"Type" => "Game server"}, # only when required by the template
  custom_webhook: "https://merchant.example/omise-webhook",
  return_url: "https://merchant.example/payment-status"
)

# In your framework's authenticated, CSRF-protected POST action:
response.redirect session.url
```

The client sends the Payment Links+ API key directly in `Authorization` to `POST https://linksplus-api.omise.co/external/links`, as required by Omise's documentation. Do **not** use `OMISE_PUBLIC_KEY`, `OMISE_SECRET_KEY`, or a webhook secret here; those are different credentials.

The returned `Omise::CheckoutSession` exposes the documented Link fields, including `id`, `team_id`, `name`, `amount`, `currency`, `multiple_usage`, `transaction_id`, and `transaction_url`. `session.url` aliases `transaction_url`. The client checks the request-correlated response fields and only accepts an active HTTPS checkout URL on the exact `linksplus.omise.co` host with no userinfo or nonstandard port.

Payment Links+ creation requires an existing template. Any feature fields configured on that template are conditionally required and must be supplied through `features`. If `currency` or `multiple_usage` is omitted, Omise uses the template's setting. `custom_webhook` and `return_url` are optional; as an intentional client-side security policy, this shard requires both to use HTTPS without userinfo or a nonstandard port. Omise does not document an idempotency-key parameter for this endpoint, so applications should persist the resulting Link ID against their order and avoid retrying an ambiguous request blindly.

The shard's included `Omise::Event` and `Omise::Verifier` handle **core Omise PromptPay charge completion only**. Payment Links+ webhooks use a separate integration surface. Authenticate and reconcile those events according to your Payment Links+ dashboard configuration before fulfillment.

## Create a PromptPay charge

Amounts are integers in minor currency units (satang). PromptPay charges use THB.

```crystal
client = Omise::Client.new(
  public_key: ENV["OMISE_PUBLIC_KEY"],
  secret_key: ENV["OMISE_SECRET_KEY"]
)

charge = client.create_promptpay_charge(
  10_000_i64,                         # THB 100.00
  description: "Order #42",
  metadata: {"order_id" => "42"}
)

puts charge.id
puts charge.promptpay_qr_uri
```

The client first creates a source with the public key, then creates its charge with the secret key. `promptpay_qr_uri` reads `charge.source.scannable_code.image.download_uri` and raises `Omise::ResponseError` if Omise does not return that path.

Use a different HTTPS API origin for testing if needed. A base path is preserved and API paths are joined beneath it:

```crystal
client = Omise::Client.new("pkey", "skey", api_base: "https://example.test/v1")
```

The client rejects bases without a host and bases containing userinfo, a query, or a fragment. HTTPS is mandatory by default. Plain HTTP can only be enabled explicitly for loopback test servers:

```crystal
client = Omise::Client.new(
  "pkey",
  "skey",
  api_base: "http://127.0.0.1:3000",
  allow_insecure_api_base: true
)
```

### Transport limits

The default `Omise::HTTPTransport` uses finite connect, read, and write timeouts of 5, 30, and 30 seconds. It caps response bodies at 1 MiB and raises `Omise::TransportError` if that cap is exceeded. Applications can tune these limits while retaining the production transport:

```crystal
transport = Omise::HTTPTransport.new(
  connect_timeout: 3.seconds,
  read_timeout: 15.seconds,
  write_timeout: 15.seconds,
  max_response_body_bytes: 512_i64 * 1024
)
client = Omise::Client.new("pkey", "skey", transport: transport)
```

A custom `Omise::Transport` can still be injected for tests or specialized networking. The response cap protects API responses; it does **not** limit incoming webhook request bodies. Configure a request-body limit in your HTTP server or reverse proxy before reading webhook JSON.

## Verify a webhook

Parse the raw webhook body, then retrieve and verify the charge through Omise:

```crystal
event = Omise::Event.parse(request.body.not_nil!.gets_to_end)
verified_charge = Omise::Verifier.new(client).verify(event)

# Only now transition your expected order, idempotently.
```

Omise sends the affected charge directly in the event's `data` field. Both `event.data` and the convenience method `event.charge` return that charge.

The verifier requires `charge.complete`, requires PromptPay, retrieves `GET /charges/:id` with the secret key, compares charge ID, amount, currency, and source ID with the webhook, then requires the retrieved charge to have `paid == true` and `status == "successful"`.

### Webhook security and idempotency

**Omise webhooks do not carry a cryptographic signature. Never trust the webhook body by itself.** Always retrieve the charge from Omise before trusting `paid` or `status`; `Omise::Verifier` does this. Retrieval proves what Omise currently reports, but does not prove that the charge belongs to the order named by your route or session.

Your application must additionally:

- reconcile the verified charge ID, source ID, exact amount, and `THB` currency against values stored for the expected order when the charge was created;
- reject an otherwise valid charge that belongs to another customer or order;
- store processed event and/or charge IDs under a unique constraint;
- make fulfillment transactional and idempotent because webhook deliveries can be duplicated or reordered;
- return a successful webhook response only after the durable transition is complete (or safely queued).

## Errors

- `Omise::APIError` retains the HTTP status, raw body, and Omise `code`, `location`, and `message` fields when available.
- `Omise::TransportError` reports transport safety failures such as an oversized API response.
- `Omise::ResponseError` reports malformed or semantically inconsistent API/webhook JSON or a missing QR URI.
- `Omise::VerificationError` reports rejected webhook verification.

## Development

```sh
mise x crystal@1.19.2 -- crystal spec
```

No runtime or test shards are required.

## License

MIT © Xavier Luis Ablaza. See [LICENSE](LICENSE).
