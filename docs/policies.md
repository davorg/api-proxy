# API policy schema 2

This is a breaking configuration change for application version 3. The proxy
remains generic: definitions in `APIProxy/apis.yml` select approved operations;
the Perl implementation contains no Last.fm-specific validation branches.
No release tag, deployment, cloud resource, or secret is created by this change.

## Configuration

The root accepts exactly `schema_version: 2`, optional `defaults`, and a nonempty
`apis` mapping. Unknown settings at every level fail startup. Old unversioned
files are rejected rather than interpreted with weaker validation. Override the
file path with `APIPROXY_APIS_FILE` as before.

Each API entry requires:

- `url`: a fixed HTTPS URL with exactly one query value equal to `KEY_HERE`.
  Userinfo, fragments, duplicate URL query parameters, and placeholders in other
  URL components are rejected. Request parameters cannot override URL parameters.
- `key`: the name of the environment variable containing its API key.
- `params`: a mapping of caller-controlled parameter names to validation rules.
  An empty mapping is valid for operations with only fixed parameters.

Optional `fixed_params` are supplied by the server. A caller may omit them or
send exactly the configured value. Conflicts, duplicate request parameters and,
by default, unknown parameters receive HTTP 400 before any cache/Redis/upstream
access. Client-supplied `api_key` is therefore rejected on the Last.fm route.
The raw query string also has an 8192-byte application limit.

### Parameter rules

| Setting | Meaning |
| --- | --- |
| `type` | Required: `string` or `integer` |
| `required` | Boolean, default false |
| `trim` | Boolean, default false; remove surrounding whitespace before validation |
| `max_length` | Positive maximum length of the normalised input |
| `min`, `max` | Integer bounds; valid only for integer parameters |
| `enum` | Nonempty list of permitted values, validated against the other rules |
| `default` | Validated value to supply when the parameter is absent |

Present values cannot be blank. Integers use decimal digits with an optional
minus sign, not fractional/exponent notation, and must fit JavaScript's safe
integer range. Leading zeroes are canonicalised; trimming and defaults are
applied before URL/cache-key construction. A string such as a map search keeps
its original characters unless its definition explicitly enables trimming.
Booleans are `true`/`false` or `1`/`0`; misspellings are errors.

### Shared defaults and API overrides

`defaults` and individual entries accept `timeout`, `reject_unknown_params`,
`cache`, `rate_limits`, and `cors`. Nested cache settings and rate scopes merge
with defaults; an origins list replaces the inherited list. Parameter definitions
are specific to each API. If omitted entirely, built-in defaults are a 30-second
timeout, strict query parameters, a 300-second/1000-entry enabled cache, no rate
policies, and no cross-origin permissions.

Cache options are `enabled`, `ttl_seconds`, and `max_entries`. Rate scopes are
`per_ip` and `upstream`, each with positive `requests` and `window_seconds`.
Set an individual scope to `false` to disable it. The checked-in policy enables
both scopes; the example numbers are starting points to review, not documented
provider allowances. Validation rejects inconsistent upstream policies for API
entries sharing the same key environment variable.

## Request flow and limits

1. Look up the configured API and check its Origin policy.
2. Validate/normalise parameters and find the server-side API key.
3. Consume the per-IP allowance, including for cache hits.
4. Return a cached response if present.
5. Consume the upstream allowance, grouped by key environment-variable name.
6. Make the upstream fetch and cache successful HTTP responses if enabled.

Rate counters use Redis and are shared across workers and Cloud Run instances.
One Lua script atomically checks the counter, increments admitted requests, and
sets expiry. The window starts on its first admitted request; blocked requests
do not extend it. Limits return HTTP 429, `Retry-After` and `Cache-Control:
no-store`. Upstream fetch attempts count even when the provider fails; internal
HTTP redirects within a fetch are not separately counted.

If Redis is missing, unreachable or returns an invalid reply, a protected
request returns HTTP 503 without making an upstream fetch. There is no automatic
per-process fallback. The index page and invalid requests need no Redis or key.
Counters reset on backend data loss; use an appropriately operated Redis service.

### Runtime environment

| Variable | Purpose |
| --- | --- |
| `APIPROXY_RATE_REDIS_SERVER` | Required for enabled limits; Redis `host:port` |
| `APIPROXY_RATE_REDIS_PASSWORD` | Optional password; inject as a secret |
| `APIPROXY_RATE_REDIS_TLS` | Set to `1` for TLS with peer certificate verification |
| `APIPROXY_RATE_NAMESPACE` | Stable namespace, default `api-proxy`; separate staging from production |
| `APIPROXY_TRUSTED_PROXY_HOPS` | Default `0`; see client identity below |

Redis connections are lazy and recreated after fork, so Starman's preloaded app
does not share a parent connection between workers. Connection/read/write
timeouts are each one second; automatic reconnect/replay is disabled to avoid
counting a command twice. All instances serving a deployment must use the same
Redis database/namespace. Do not put the revision ID in the namespace.

### Client identity behind a proxy

The default per-IP identity uses PSGI `REMOTE_ADDR`, ignoring forwarded headers
even with Dancer's `behind_proxy` enabled. This prevents arbitrary
`X-Forwarded-For` values from selecting a different bucket, but behind Cloud Run
it may group users by an ingress address.

After verifying the actual trusted ingress path, set
`APIPROXY_TRUSTED_PROXY_HOPS` to its exact hop count (1–10). The application
appends the socket peer to `X-Forwarded-For`, counts from the right, and uses the
selected address only if it is a valid IP. Invalid/short chains fall back to the
socket peer. Never trust a hop count unless all paths to the app go through that
many trusted proxies which append the observed client address. Referer and Origin
are not used as client identity or authentication.

## CORS

`cors.allowed_origins` is a list of exact origins such as `https://davorg.dev`
(no path or trailing slash), or the single value `"*"`. An empty list allows no
cross-origin browser reads. Requests with no Origin remain allowed and subject
to the same validation/rate rules. A supplied, unapproved Origin receives 403.
Restricted responses include `Vary: Origin`, including cache hits and errors.
Upstream CORS headers cannot override the proxy's policy or leak through its cache.

OPTIONS supports preflights for GET with the Accept header; preflights consume
no rate budget and perform no upstream fetch. Credentials are not enabled.
`Retry-After` is exposed to permitted browser clients. This discourages browser
reuse; non-browser clients can omit or forge these headers.

The Last.fm entry allows `https://davorg.dev`, covering both Last 10 and Last
Live. Maps keeps wildcard CORS until its existing consumers have been inventoried.

## Caching on Cloud Run

Response caching still uses CHI's private Memory driver. Each Starman worker
has its own cache: two workers in each of three instances can hold six different
caches. Restarts, scale-down and new revisions discard them. A five-minute TTL
does not guarantee a response survives for five minutes.

`max_entries` bounds entries **per API per worker**, evicting the oldest insertion
when necessary. It bounds cardinality, not total response bytes; large responses
can require a smaller limit for the container's memory budget. Expired entries
are cleaned on insertion. Redis counters do not turn response caching into a
shared cache. There is no shared response cache or concurrent-miss coalescing in
this change, so separate workers may fetch the same chart and consume multiple
upstream allowances. Correctness does not depend on a cache hit.

HTTP failures are not cached. The existing generic policy still caches an API
error returned inside HTTP 200; response-body-specific cache predicates are a
separate extension. CORS is applied per caller outside the cached representation.

## Migration and rollout

1. Convert every custom API file to schema 2. Check unknown fields, parameter
   bounds, fixed values and the origins needed by existing consumers.
2. Provision a shared Redis service reachable from Cloud Run. Configure network
   connectivity, optional TLS/password, and the runtime variables above using
   Secret Manager for passwords. These are operator tasks, not part of this PR.
3. Verify the trusted ingress path before enabling forwarded-IP selection.
   Otherwise the safe socket-peer default can impose a coarse shared bucket.
4. Test both apps in staging, including 429/retry, Redis outage, cache expiry,
   and cold instances. Review the illustrative limits against real traffic and
   provider allowances. Rotate any previously exposed API key separately.
5. Only then publish a version-3 release tag using the existing release process.

`bin/deploy_container` uses `--update-env-vars`, so separately configured runtime
variables survive its normal deployment. The existing workflow does not provision
Redis or set these new variables. Releasing without that preparation will make
valid protected API requests return 503, even though the index health check works.
Do not enable Cloud Run IAM for these public browser clients without redesigning
their authentication flow.

## Verification

`prove -IAPIProxy/lib -lr APIProxy/t t` runs offline policy, route, cache, and
deployment-script tests. HTTP and limiter interactions are mocked; no real API
keys are used. CI additionally starts an isolated Redis container and runs
`APIProxy/t/007_redis_limits.t` with `APIPROXY_TEST_REDIS_SERVER`. That test checks
shared clients, atomic admission across forked processes, and window expiry.
It skips locally unless explicitly configured. No cloud resources are needed.
