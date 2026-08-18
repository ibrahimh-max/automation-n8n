# Customer Messaging Automation (n8n, self-hosted)

Reads a customer list, personalizes a message per customer, and routes it out over
their preferred channel — Gmail, WhatsApp, or iMessage — with validation, dry-run
preview, idempotency, and rate limiting built in.

**Status: Stage 1 only.** This first drop covers ingestion, validation, personalization,
and dry-run preview — **no channel actually sends yet.** That's intentional: the build
order below is designed so you can test each stage before the next one is wired in.
See [Build order & what's next](#build-order--whats-next).

## Read this before you start: lead-time items

Two things in later stages have external approval lead time. Start them now if you want
Stage 3 / Stage 4 ready when you get there:

- **WhatsApp Cloud API (Stage 3).** Sending template messages (the default, required
  outside a 24h customer-reply window) requires a Meta Business Account, a verified
  phone number, and **Meta's review/approval of each message template** — typically
  hours to a couple of days, but can be longer. If you want to raise your messaging
  tier or use a custom display name, **Meta Business Verification** is a separate
  process that can take 1-2+ weeks. Start the Meta Business + WhatsApp Business
  Platform setup at [business.facebook.com](https://business.facebook.com) now if
  Stage 3 matters on a deadline.
- **iMessage bridge (Stage 4).** The Mac running the bridge needs **Full Disk Access**
  and **Automation** permission granted (System Settings → Privacy & Security) to
  whatever process runs the Node/Python server and to Terminal/`osascript`, plus the
  machine needs to stay awake and signed into iMessage continuously. This is a local
  permission grant (minutes, not days) but it's easy to forget you need a dedicated
  always-on Mac for this — plan for the hardware, not just the permission.
- **Gmail (Stage 2), minor note.** The `gmail.send` OAuth scope is a "restricted"
  scope. For sending from your own account with yourself as a test user, no Google
  verification is needed. If you ever want this OAuth client published for other
  users, Google's verification process applies — not a concern for a personal/internal
  tool, flagging it so it doesn't surprise you later.

## Architecture

```
Google Sheet (primary) ─┐
                         ├─→ Merge → Validate → Idempotency/Batch-cap → [valid?]
CSV fallback (on error) ─┘                                                 │
                                                                    ┌───────┴───────┐
                                                                  valid          rejected/
                                                                    │            skipped/opted-out
                                                          Test-recipient override    │
                                                                    │                ▼
                                                          Personalize (template/AI)  rejects-log.csv
                                                                    │
                                                          [dry run?] ── true → preview-output.csv
                                                                    └── false → Gmail / WhatsApp /
                                                                                 iMessage (Stages 2-4)
```

Every row carries a `_status` (`valid` / `rejected` / `skipped` / `ready`) and `_reason`
through the whole graph — nothing is ever silently dropped, it either becomes a
dry-run preview row or a logged rejection with a specific reason.

## Prerequisites

- A self-hosted n8n instance you control (Docker recommended). Version 1.6x+ works;
  this workflow was built against the current 1.x node schema.
- Node.js is **not** required on the machine running n8n itself — the workflow uses
  n8n's built-in Code node, which ships its own JS runtime.
- A Google Cloud project with the Sheets API enabled, if you're using Google Sheets
  as the source (you can skip this for now and test with the bundled CSV — see
  `INPUT_SOURCE=csv` below).

## 1. Install and configure n8n

The workflow's Code nodes need two things from n8n's own environment (not your `.env`
file, n8n's actual process environment) to do their job — read local template files,
write local CSV logs, and read your `.env` config:

```yaml
# docker-compose.yml
services:
  n8n:
    image: n8nio/n8n:latest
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

`NODE_FUNCTION_ALLOW_BUILTIN=fs,path` widens what Code nodes can do (any workflow
you build can now touch the filesystem) — that's the trade-off for keeping the
idempotency ledger, dry-run preview, and rejects log as plain local CSV files instead
of routing every write through Google Sheets. If that's not acceptable in your
environment, the fs-based nodes (`Check Idempotency & Batch Cap`, `Format & Append
Rejects Log`, `Append Preview Output`, `Render Personalization`'s template loader) are
the only places touching the filesystem, and can be swapped for a database/Sheets
credential later.

Start it:

```bash
docker compose up -d
```

Open `http://localhost:5678` and finish the first-run owner setup.

## 2. Configure `.env`

```bash
cp .env.example .env
```

Every variable is documented inline in [.env.example](.env.example). For a first dry
run you only need the defaults — `DRY_RUN=true` and `INPUT_SOURCE=csv` let you test
the whole pipeline against `customers.sample.csv` with zero external credentials.

## 3. Import the workflow

In n8n: **Workflows → Import from File** → select [workflow.json](workflow.json).

After import, two things need manual attention (n8n workflow JSON can't carry your
account's credentials or file pickers):

- Open the **Fetch Google Sheet** node and select your Google Sheets OAuth2 credential,
  then re-pick your spreadsheet/tab from the dropdowns (this re-attaches the
  account-specific metadata n8n needs). Skip this if you're testing with
  `INPUT_SOURCE=csv` for now.
- If you see a node with a small warning triangle, click it — it's almost always
  "select a credential" or a node-version update prompt, not a broken import.

### Google Sheet schema

If/when you use Sheets as the source, the tab needs these columns (header row exact
match, order doesn't matter):

| column | notes |
|---|---|
| `customer_id` | unique, used as the idempotency key |
| `first_name`, `last_name` | |
| `email` | required if `channel` is `gmail` |
| `phone_e164` | required for `whatsapp`/`imessage`, format `+<country><number>` |
| `channel` | one of `gmail`, `whatsapp`, `imessage` |
| `template_id` | matches a filename in `templates/` |
| `merge_fields` | JSON object string, e.g. `{"company_name":"Acme Co"}` |
| `opted_out` | `true`/`false` |
| `last_contacted_at` | ISO timestamp |
| `status`, `sent_at`, `error` | written back by the workflow (Stage 5) |

`customers.sample.csv` matches this schema and is what `INPUT_SOURCE=csv` reads by
default — open it to see the exact format, including a deliberately-broken row or two
so you can watch the rejects path work.

## 4. Templates

Each `templates/<template_id>.json` holds all three channel variants for one message,
so you can edit copy without touching the workflow:

```json
{
  "id": "welcome_v1",
  "gmail": { "subject": "...", "text": "...", "html": "..." },
  "whatsapp": {
    "session_text": "...",
    "template_name": "welcome_v1_wa",
    "language_code": "en_US",
    "body_params": ["first_name", "company_name"]
  },
  "imessage": { "text": "..." }
}
```

`{{variable}}` placeholders are filled from the row's `first_name`/`last_name`/`email`/
`phone_e164` plus everything in its `merge_fields` JSON. In `template` personalization
mode, **a row is rejected (not sent with a blank) if a placeholder has no value.**
`whatsapp.body_params` lists which merge fields fill the Meta template's positional
`{{1}}`, `{{2}}`... slots when `WHATSAPP_MODE=template` (see Stage 3).

Two samples are included: `welcome_v1.json` and `order_followup_v1.json`.

## 5. Run a dry run

1. Open the imported workflow, click **Execute Workflow** (the Manual Trigger node,
   `Start (Manual Test Trigger)`).
2. Watch the execution. Click through nodes to see how each row is tagged.
3. Check the output files (relative to n8n's working directory, `./data/` by default):
   - `data/preview-output.csv` — every message that *would* have been sent: channel,
     recipient, subject, body, character count, over-limit flag.
   - `data/rejects-log.csv` — every row that didn't make it, with a specific reason
     (`invalid channel`, `missing merge fields: order_id`, `opted_out`,
     `batch_cap_exceeded`, `already_sent_this_campaign`, etc).
   - The **Run Summary** node's output shows counts by status and channel for the run.
4. Also check the n8n execution log (or your terminal, if running `n8n start`
   directly) — `Append Preview Output` prints every rendered message there too,
   which matters most for `PERSONALIZATION_MODE=ai`: you get the generated text in
   front of you before any live-sending code exists at all.

With the bundled sample CSV, you should see: 3 rows rendered to preview (gmail,
whatsapp, imessage), 1 skipped as `opted_out`, and 2 rejected (`invalid/missing
phone_e164`, `missing customer_id`) — plus whatever the malformed-JSON row does
(rejected with `merge_fields is not valid JSON` or, if it fails template rendering,
a missing-field reason).

To try AI personalization: set `PERSONALIZATION_MODE=ai` and `ANTHROPIC_API_KEY` in
`.env`, re-run, and check `data/ai-cache.json` — re-running the same customer_id +
template_id again reuses the cached text instead of re-calling the API.

## Trade-offs made in this stage

- **Filesystem-backed logs via Code nodes, not native Sheets/DB writes.** Simpler to
  get an append-with-header CSV ledger working, but it does mean the log files live on
  whatever machine runs n8n — mount `./data` as a volume (as in the compose file above)
  or you'll lose idempotency state on container recreate.
- **Google Sheets → CSV fallback is automatic on error, not just on request.** If your
  Sheets credential or sheet ID is wrong, the workflow silently proceeds using
  `customers.sample.csv` instead of failing loudly. Every row's `_source` field
  (`google_sheets` vs `csv_fallback`) records which one actually ran — check it in the
  preview/rejects output if a run's data looks stale or wrong.
- **Rejected and skipped rows share one log file**, distinguished by `status` +
  `reason` columns, rather than separate files per failure type. Fewer files to check,
  slightly less separation of concerns.
- **IF nodes for binary routing, reserving Switch for the real multi-way channel
  router** added in Stage 2. Keeps each decision in this stage inspectable on its own
  rather than one large rules block.
- **AI-mode caching is a local JSON file**, not a database — fine at this batch/manual
  -trigger scale, not safe for concurrent overlapping runs. Delete
  `data/ai-cache.json` to force regeneration.
- **`ANTHROPIC_MODEL` defaults to `claude-sonnet-4-6`** as given — double-check that
  string against [the current model list](https://docs.anthropic.com/en/docs/about-claude/models)
  before your first AI-mode run; model IDs change over time and this file won't
  auto-update.

## Repo layout

```
workflow.json              Stage 1 n8n workflow (import this)
.env.example                Every config value, documented
customers.sample.csv        Sample input matching the expected schema
templates/                  One JSON file per template_id, all channels
data/                       Local logs (sent-log, rejects, preview, AI cache) — gitignore this
imessage-bridge/            Stage 4 — not built yet
README.md                   This file
```

## Build order & what's next

Built in this order so each stage is testable before the next lands:

1. ✅ **Data ingestion + validation + dry-run rendering.** No sending at all. *(this drop)*
2. ⏭️ **Gmail branch live.** Adds a Switch node on `channel`, wires the native Gmail
   node (OAuth2), quota/rate limiting, threading headers, unsubscribe footer.
3. ⏭️ **WhatsApp branch, template mode.** HTTP Request nodes to the Meta Cloud API,
   rate limiting, `wamid` logging.
4. ⏭️ **iMessage bridge + branch.** The `imessage-bridge/` local service plus the n8n
   HTTP branch that calls it, with retry on connection failure.
5. ⏭️ **Logging, summary, delivery-status webhook.** Write-back to the source sheet,
   run summary with optional Slack post, separate webhook workflow for WhatsApp
   delivery-status callbacks and auto opt-out on STOP replies.

Test Stage 1 (steps above), then say the word and Stage 2 gets added to this same
`workflow.json`.
