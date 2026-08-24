# Customer Messaging Automation (n8n, self-hosted)

Reads a customer list, personalizes a message per customer, and routes it out over
their preferred channel — **Gmail or WhatsApp** — with validation, dry-run preview,
idempotency, throttling, and retry handling built in.

**Status: Stage 2.** Gmail sends live. WhatsApp is routed but not yet built (Stage 3).

> **Scope change:** iMessage has been dropped from this project. Rows with
> `channel=imessage` are now **rejected** with the reason `imessage no longer supported`
> rather than silently ignored, so an older customer list makes the cause obvious. No
> bridge is built and none is planned.

## Read this before you start: lead-time items

- **Gmail OAuth (Stage 2, needed now).** The `gmail.send` scope is a Google "restricted"
  scope. Sending from your own account with yourself as a test user needs **no Google
  verification** — that's the setup below. Verification only applies if you ever publish
  the OAuth client for other users. No lead time for your use case.
- **WhatsApp Cloud API (Stage 3).** Template messages — required outside a 24h
  customer-reply window — need a Meta Business Account, a verified phone number, and
  **Meta's approval of each message template** (hours to a few days). Raising your
  messaging tier or using a custom display name additionally needs **Meta Business
  Verification**, which can take 1-2+ weeks. Start at
  [business.facebook.com](https://business.facebook.com) now if Stage 3 is on a deadline.

## Architecture

```
Google Sheet (primary) ─┐
                        ├─→ Merge → Validate → Idempotency/Batch-cap → [valid?]
CSV fallback (on error) ─┘                                                │
   ↑ logs a loud WARNING                                          ┌───────┴───────┐
     + flags every row                                          valid          rejected /
                                                                  │            skipped / opted-out
                                                     Test-recipient override        │
                                                                  │                 ▼
                                                     Personalize (template | AI)  rejects-log.csv
                                                     + unsubscribe footer
                                                                  │
                                                       Build Send Payload
                                                                  │
                                                          [DRY_RUN?] ── true → preview-output.csv
                                                                  │
                                                                false
                                                                  ▼
                                                     Switch on channel
                                                       ├── gmail → daily cap → Loop (batch 1)
                                                       │              → Gmail send
                                                       │                 ├ ok   → sent-log.csv → Wait(jitter) ↺
                                                       │                 └ err  → classify → retry(2/8/30s) ↺
                                                       │                                   └ give up → sent-log.csv
                                                       └── whatsapp → Stage 3 placeholder
                                                                  │
                                                            Run Summary → Slack (optional)
```

Every row carries a status and reason end to end — nothing is silently dropped.

## What changed in Stage 2

Three bugs from Stage 1 are fixed:

1. **AI personalization was broken.** The `Render Personalization` node called
   `$helpers.httpRequest`, which does not exist — verified against the installed n8n
   source: the Code sandbox exposes a bare `helpers` global (and `this.helpers`, which
   resolves to the same object), and `$helpers` appears nowhere in the codebase. It now
   uses `this.helpers.httpRequest`. AI mode has still only been tested for *shape*, not
   against a live API key — see [What I could not test](#what-i-could-not-test).
2. **The idempotency ledger was never written.** Stage 1 read `data/sent-log.csv` but
   nothing appended to it, so duplicate protection did nothing. Stage 2 appends one row
   **immediately after each confirmed send** (not batched at the end), so a crash
   halfway through leaves an accurate record and a re-run cannot double-send.
3. **The Sheets → CSV fallback was silent.** It now prints a boxed
   `WARNING: Google Sheets read failed, falling back to CSV` block to the execution log,
   sets `source_fallback_used` on every row, and the Run Summary prints a
   `!!! WARNING: CSV FALLBACK WAS USED !!!` section. The fallback itself is unchanged.

## Prerequisites

- Self-hosted n8n. **Built and verified against n8n 2.35.3** (node versions used: Gmail
  2.2, Switch 3.4, SplitInBatches 3, Wait 1.1, Code 2, If 2.2, Merge 3).
- A Google account to send from, plus a Google Cloud project for the OAuth client.
- Google Sheets API enabled, only if using Sheets as the source (you can test entirely
  with the bundled CSV first).

## 1. Install and configure n8n

The Code nodes need filesystem and env access from n8n's own process environment:

```yaml
# docker-compose.yml
services:
  n8n:
    image: n8nio/n8n:2.35.3
    restart: unless-stopped
    ports:
      - "5678:5678"
    environment:
      - NODE_FUNCTION_ALLOW_BUILTIN=fs,path
      - N8N_BLOCK_ENV_ACCESS_IN_NODE=false
    env_file:
      - ./.env
    volumes:
      - n8n_data:/home/node/.n8n
      - ./templates:/home/node/templates
      - ./data:/home/node/data
      - ./customers.sample.csv:/home/node/customers.sample.csv
    working_dir: /home/node

volumes:
  n8n_data:
```

`NODE_FUNCTION_ALLOW_BUILTIN=fs,path` widens what *any* Code node on this instance can
do — that's the price of keeping the ledger and logs as plain local CSVs. **Mount
`./data` on a real volume**: lose `sent-log.csv` and you lose duplicate protection.

```bash
docker compose up -d
```

Or run it directly with the bundled helper, which sources `.env` for you:

```bash
bash scripts/start-n8n.sh
```

Then open `http://localhost:5678` and finish the owner setup.

## 2. Configure `.env`

```bash
cp .env.example .env
```

Every variable is documented inline in [.env.example](.env.example). For a first dry run
the defaults are enough — set `INPUT_SOURCE=csv` to skip Google credentials entirely.

**n8n reads `.env` only at startup. Restart n8n after every change.**

## 3. Gmail OAuth2 setup

The credential must be named exactly **`Gmail account`** — the workflow references it by
that name, and a mismatch shows as a credential error on the Gmail node after import.

1. In [Google Cloud Console](https://console.cloud.google.com), create (or pick) a
   project.
2. **APIs & Services → Library →** enable **Gmail API**. (Also enable **Google Sheets
   API** if you'll use Sheets as the source.)
3. **APIs & Services → OAuth consent screen →** choose **External**, fill in the app
   name and your email. Leave it in **Testing** status and add your own Google account
   under **Test users**. Testing mode is what avoids Google verification — tokens expire
   every 7 days in this mode, so you'll re-authorize weekly. To stop that, publish the
   app (which for a restricted scope means going through verification).
4. Add the scope `https://www.googleapis.com/auth/gmail.send`. (Add
   `https://www.googleapis.com/auth/spreadsheets` too if using Sheets.)
5. **Credentials → Create Credentials → OAuth client ID → Web application.**
6. In n8n: **Credentials → New → Gmail OAuth2 API**. Copy the **OAuth Redirect URL** n8n
   shows you, and paste it into your Google client's **Authorized redirect URIs**. Then
   paste the Client ID and Client Secret into n8n.
7. Click **Sign in with Google**, approve, and **name the credential `Gmail account`**.
8. Open the **Gmail: Send Message** node in the workflow and confirm the credential is
   selected.

## 4. Import the workflow

**Workflows → Import from File →** select [workflow.json](workflow.json).

After import:

- **Gmail: Send Message** — select your `Gmail account` credential (the import carries a
  placeholder ID, not your actual credential).
- **Fetch Google Sheet** — select your Google Sheets credential and re-pick the
  spreadsheet/tab from the dropdowns. Skip entirely if using `INPUT_SOURCE=csv`.

### Google Sheet schema

| column | notes |
|---|---|
| `customer_id` | unique, used as the idempotency key |
| `first_name`, `last_name` | |
| `email` | required if `channel` is `gmail` |
| `phone_e164` | required for `whatsapp`, format `+<country><number>` |
| `channel` | `gmail` or `whatsapp` |
| `template_id` | matches a filename in `templates/` |
| `merge_fields` | JSON object string, e.g. `{"company_name":"Acme Co"}` |
| `opted_out` | `true`/`false` — hard skip, never reaches a send node |
| `last_contacted_at` | ISO timestamp |
| `status`, `sent_at`, `error` | written back by the workflow (Stage 5) |

[customers.sample.csv](customers.sample.csv) matches this schema: 5 valid Gmail rows
(enough for the checklist below), 1 valid WhatsApp row, and 6 rows that each trigger a
different rejection — opted out, retired iMessage channel, bad phone, malformed
`merge_fields` JSON, a missing merge field, and a missing `customer_id`.

## 5. Templates

Each `templates/<template_id>.json` holds both channel variants:

```json
{
  "id": "welcome_v1",
  "gmail": { "subject": "...", "text": "...", "html": "..." },
  "whatsapp": {
    "session_text": "...",
    "template_name": "welcome_v1_wa",
    "language_code": "en_US",
    "body_params": ["first_name", "company_name"]
  }
}
```

`{{variable}}` placeholders resolve from the row's own fields plus its `merge_fields`
JSON. In `template` mode a row is **rejected** if a placeholder has no value.

The unsubscribe line is appended automatically at render time — don't put it in the
template yourself.

## 6. Go-live checklist

Run these **in order**. Each step is designed to fail cheaply if something is wrong.
Restart n8n after each `.env` change.

**Step 1 — Dry run, unchanged.** Confirm Stage 1 behaviour didn't regress.

```
DRY_RUN=true
INPUT_SOURCE=csv
```
Execute. Expect **6 previewed** (5 gmail + 1 whatsapp), **1 skipped** (`opted_out`),
**5 rejected**. Check `data/preview-output.csv` and confirm every Gmail body ends with
the unsubscribe line. **No email should arrive.**

**Step 2 — Two real emails, both to you.**

```
DRY_RUN=false
TEST_RECIPIENT_MODE=true
TEST_RECIPIENT_EMAIL=you@example.com
MAX_BATCH_SIZE=2
```
Expect exactly **2 emails in your own inbox**, both addressed to you. Check
`data/sent-log.csv` now has 2 rows with `status=sent` and a real `message_id`. Confirm
neither email carries an "This email was sent automatically with n8n" footer.

**Step 3 — Five emails, verify the spacing is real.**

```
MAX_BATCH_SIZE=5
```
Expect **5 emails**, still all to you. Watch the execution: the `Wait: Throttle` node
should pause between each send, and total runtime should be roughly 12-20 seconds
(4 gaps × 2-4s), not instant. Compare the `sent_at` timestamps in `data/sent-log.csv` —
consecutive rows should differ by 2-4 seconds, and the gaps should vary rather than all
being exactly 3.0s.

**Step 4 — Re-run step 3 immediately. This is the duplicate-protection proof.**

Change nothing. Execute again. **Zero emails must send.** All 5 rows must come back
`skipped` with reason `already_sent_this_campaign`, and `data/sent-log.csv` must gain
no new `sent` rows. If any email arrives, stop and check that `./data` is actually
persisted (in Docker: is the volume mounted?).

**Step 5 — Real recipients.**

```
TEST_RECIPIENT_MODE=false
MAX_BATCH_SIZE=5
```
Set `CAMPAIGN_ID` to something new first, or every row will be skipped by step 4's
ledger entries. Now the messages go to the real addresses in your list.

## Design decisions and trade-offs

- **Unsubscribe footer is appended at render time, not in the Gmail branch.** That way
  the dry-run preview shows the exact bytes that will be sent, footer included, and the
  character count is honest. Applied to Gmail only — WhatsApp template mode can't carry
  arbitrary appended text.
- **`UNSUBSCRIBE_URL` empty: warns on dry run, aborts on live.** A dry run delivers
  nothing, so it still runs — but it prints a boxed warning at `Load Config` telling you
  the preview will be missing its footer and therefore won't match a live send. A live
  run (`DRY_RUN=false`) throws before a single message goes out. All four
  `DRY_RUN` × `UNSUBSCRIBE_URL` combinations are verified.
- **Threading is not implemented.** The `thread_id` plumbing has been removed entirely —
  no merge-field lookup, no payload field, no Gmail node parameter. The native node's
  `message:send` operation can't thread anyway (see below), so carrying the value around
  would have been dead weight.
- **Retry attempts are tracked in workflow static data, not on the item.** The item
  makes a round trip through the Gmail node's error output, and depending on how the
  error surfaces, custom fields on it are not guaranteed to survive. Static data is
  keyed by `customer_id` and reset at the start of every run in `Load Config`.
- **Only `status=sent` blocks a resend.** A row logged as `failed` stays eligible on the
  next run — otherwise one transient failure would permanently exclude a customer.
- **The daily cap counts by the n8n host's local calendar date**, while Google enforces
  a rolling 24-hour window. Deliberately more conservative; you may hit the local cap
  slightly before Google would.
- **Both success and failure route through the same throttle Wait.** Slightly slower on
  failures, but it means an exhausted-retry rate-limit case can't immediately hammer the
  next send.
- **`Build Preview Rows` was renamed `Build Send Payload`** — it now produces one shape
  consumed by both the preview and the live branch, so the preview can't drift from what
  actually sends.
- **Rejected and skipped rows share one log file**, distinguished by `status`/`reason`.
- **AI-mode cache is a local JSON file**, not a database — fine at manual-trigger scale,
  not safe for concurrent overlapping runs. Delete `data/ai-cache.json` to regenerate.

## Where I had to work around n8n's actual behaviour

These are verified against the installed n8n 2.35.3 source, not assumed:

- **Threading was dropped, and the native Gmail node couldn't have done it anyway.**
  The `message:send` operation has **no `threadId` parameter** — the handler builds only
  a `raw` payload. Only `draft:create` and `message:reply` support threading (`reply`
  needs a Gmail *message* ID, not a thread ID). If you ever want threading back, it needs
  either a second node using `operation: reply`, or an HTTP Request to
  `POST /gmail/v1/users/me/messages/send` carrying a `threadId` field.
- **`emailType` is text *or* html, never both.** The node has no
  multipart/alternative mode. The workflow sends HTML when the template supplies an
  `html` block, plain text otherwise. A true text+HTML multipart message needs an HTTP
  Request node building the MIME body directly.
- **`appendAttribution` is explicitly set to `false`.** n8n ≥ 2.1 appends
  *"This email was sent automatically with n8n"* to every message unless you disable it.
  Almost certainly not what you want on customer mail — worth knowing it's opt-out, not
  opt-in.
- **Built-in node retry was not used.** n8n's `retryOnFail` uses a *fixed* interval and
  retries on *any* error, so it can't do exponential backoff or skip 4xx. The retry is
  therefore an explicit cycle: `Classify Gmail Error → Route: Retry? → Wait: Retry
  Backoff → Gmail: Send Message`.

## What I could not test

I built and verified everything I could without your credentials. Specifically:

**Verified by running it:**
- All 15 Code nodes parse under n8n's exact `vm2` wrapper.
- The `helpers` / `this.helpers` / `$helpers` question — tested all three inside a real
  `vm2` NodeVM with n8n's sandbox shape. `$helpers` throws; the other two work.
- Validation and rendering against the real sample CSV and templates: 5 gmail ready,
  1 whatsapp ready, 1 opted-out skip, 5 rejects each with the right reason, unsubscribe
  footer present on every Gmail body, iMessage rejected with the exact required wording.
- **Idempotency round-trip** with a simulated ledger: `sent` rows skip as
  `already_sent_this_campaign`, `failed` rows stay retryable, a different `campaign_id`
  doesn't block.
- **Retry classification** across 9 error shapes: 400/401/403 terminal, 429 and 5xx
  retried with 2s→8s→30s escalation, bounded at 3 attempts, transport errors retried.
- Graph integrity: no orphan nodes, no dangling connections, Merge input arity correct.

**Not tested, needs live credentials:**
- **Any actual Gmail send.** The OAuth flow, the credential binding, the real response
  shape (`id`), and whether the send parameters are accepted are all
  unverified. Step 2 of the checklist is the first real test.
- **The retry cycle end to end.** The classification logic is unit-tested, but the graph
  cycle (error output → Wait → back into the Gmail node) has never executed. To force
  it: temporarily revoke the OAuth token mid-run, or point `GMAIL_DAILY_CAP` high and
  send to an address that hard-bounces. Watch that it stops after 3 attempts.
- **AI personalization against a live API key.** The `$helpers` bug is fixed and the
  call shape is correct, but no real Anthropic request has been made through it. Also
  double-check `ANTHROPIC_MODEL` against the
  [current model list](https://docs.anthropic.com/en/docs/about-claude/models) — model
  IDs change and this file doesn't auto-update.
- **The Slack summary post.** Code path is written; no webhook was exercised.
- **Google Sheets ingestion and the fallback warning firing for real.** The warning
  logic is verified by construction (it keys off `INPUT_SOURCE=sheets` reaching the CSV
  node), but no failing Sheets credential was actually exercised.
- **The Wait node's jitter expression.** The arithmetic is right, but n8n evaluating an
  expression into the Wait node's `amount` field is unverified. Step 3 checks this.

## Repo layout

```
workflow.json           n8n workflow, Stages 1-2 (import this)
.env.example            Every config value, documented
customers.sample.csv    Sample input covering every validation path
templates/              One JSON file per template_id (gmail + whatsapp)
data/                   Local ledger + logs — MOUNT THIS, gitignored
scripts/start-n8n.sh    Starts n8n with .env sourced and the required flags
README.md               This file
```

## Build order

1. ✅ Data ingestion + validation + dry-run rendering.
2. ✅ **Gmail branch live** — channel Switch, throttling with jitter, daily cap,
   retry/backoff, and the sent-log idempotency ledger.
3. ⏭️ WhatsApp branch, template mode — Meta Cloud API, rate limiting, `wamid` logging.
4. ~~iMessage bridge~~ — **dropped from the project.**
5. ⏭️ Logging, summary write-back to the source sheet, and the delivery-status webhook
   workflow (WhatsApp callbacks + auto opt-out on STOP replies).
