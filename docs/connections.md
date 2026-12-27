# Data connections

The Mac app offers connection buttons in the conversation when a relevant tool needs access. Connections are optional; an unused service does not need setup. The Connections panel also lists them. All new readers return retrieval timestamps and keep pagination or truncation explicit.

| Connection | Available data | Setup |
| --- | --- | --- |
| Weather | Current estimates and forecasts | Automatic; Open-Meteo |
| Sunday | Today, nutrition, meals, pantry, workouts, running, goals, sleep, daily weight and DXA summaries | [Read-only connection](#sunday) |
| Google Calendar and Gmail | Calendar events, email search and message text; create, edit and delete events and recurring series, manage guests and reminders | Google sign-in |
| Google Tasks | Read, create, update, complete and reopen tasks | Separate read/edit Google permissions |
| Drive, Docs and Sheets | File search, document creation and revision-checked text edits, spreadsheet creation and bounded cell edits | Separate read/edit Google permissions |
| Google Contacts | Names, contact details, organizations, birthdays | Separate Google read permission |
| Todoist | Read, create, update, complete and reopen tasks | Token from Integrations → Developer |
| Notion | Search/read pages, create child pages, append and replace paragraphs | Notion sign-in and page picker |
| GitHub | Repositories, source files, issues, PR changes, commits and comments | Browser sign-in |
| Supabase | Account projects, project status, schema types and deployed functions | Browser sign-in and organization approval |
| Spotify | Find music and podcast episodes; play, pause, resume, skip and seek in Spotify | Spotify sign-in; installed app for local playback |

A failed connection does not replace an existing credential. The secure setup field sends credentials only to the private desktop bridge and OS Keychain, never to Session.send, chat history, tool arguments or the memory worker. Test and production credentials occupy separate Keychain entries. Disconnect removes the local credential; revoke at the provider to invalidate it on every device. Optional Google grants use separate entries so they cannot replace Calendar/Gmail access.

Calendar and event mutations use the Calendar changes grant. Creating, renaming or deleting a secondary calendar additionally requests calendar.calendars; existing event-only connections can upgrade in chat. Event edits and deletions require a current etag; recurrence scope is explicit so a single occurrence cannot silently become a whole-series change. Guest notifications default to all; suppression must be explicitly requested.

Google read scopes are `tasks.readonly`, `drive.readonly` and `contacts.readonly`. Drive read access includes spreadsheet reads. The developer Google Cloud project must enable Tasks, Drive, Docs, Sheets and People APIs; users only approve the requested Google permission. OAuth consent remains subject to the project's testing/verification settings.

Todoist still uses guided token setup. Notion uses OAuth with a page picker. GitHub and Supabase use OAuth with PKCE, expiring credentials and automatic refresh. Tokens can have wider privileges at the provider; ordinary account tools expose only their implemented operations. Workspace editing has a separate operation journal; owner-development tools have separate gates. Notion uses POST for its search endpoint, which does not modify pages. No additional paid inference service is involved.

## Sunday

On iPhone, ask Bunny Man to plan around a Sunday workout or open **… → Connections → Sunday → Connect**. Sign in if prompted and approve read-only access in the Sunday sheet. You return to Bunny Man automatically. Approval resumes the pending request once.

The hosted gateway uses the public `bunny-man` client with S256 PKCE and the single scope `sunday.read`. Register the exact HTTPS callback at `<public gateway>/functions/v1/assistant/sunday/callback` in Sunday. Only the gateway exchanges the code, checks the report schema and encrypts the credential. The phone receives a completion status. Existing keys remain supported. Standalone Macs use a separate Keychain connection.

Sunday owns the records. `sunday_today` reads a fresh snapshot with the account date, time zone and units. `sunday_schema` describes the available fields. `sunday_query` runs a bounded SQLite SELECT on Sunday's isolated report. Sunday excludes private notes, chats, photos, original reports, routes and account credentials. Results can enter model context and replies can remain in chat history. There is no background mirror or write access.

Sunday handles tracking, coaching and program changes. Bunny Man can plan around a workout or a meal when asked, including as part of a saved morning routine. Opening a morning review alone fetches no fitness data. The tool log records the lookup and its status without the query or results. Replies using Sunday remain in chat and are excluded from the memory worker’s reply excerpts and history searches.

After a successful Sunday read, Bunny Man blocks direct record saves for the rest of that turn. Your own statements still go through normal memory processing. Disconnect in Bunny Man to remove the saved key. Revoke or replace it in Sunday to stop access everywhere.

Apply the Sunday credential migration before updating the gateway, worker and app catalog. Run `ASSISTANT_ENV=test SUNDAY_TEST_SOURCE=/path/to/Sunday python -m pytest tst/sunday*_test.py` with OpenSSL installed for the local HTTPS contract test. It uses a temporary database, a local certificate and an in-memory credential store.

## Connection architecture

`shared/integrations.json` is the central definition of supported account connections: names, domains, setup methods and copy, API roots, verification endpoints, headers, OAuth endpoints, developer secret names, Google grants and declared capabilities. It contains no credentials. Python, the edge gateway, both apps and the registration script read it directly. Both app builds bundle the same file.

| Component | Responsibility |
| --- | --- |
| `engine/integrations/catalog.py` | Loads the shared definitions |
| `accounts.py` and `oauth.py` | Credential validation, storage, refresh and authenticated HTTP |
| `github.py`, `supabase.py`, `notion.py`, `todoist.py`, `spotify.py` | Explicit service operations and input schemas |
| `google.py`, `calendar.py`, `workspace.py` | Google authorization and service operations |
| `supabase/functions/assistant/connections.ts` | Owned sign-in intents, callbacks and encrypted cloud credentials |
| `shared/IntegrationCatalog.swift` | Shared app setup labels and authentication methods |

Implemented capabilities, configured sign-in and connected account state are separate. The gateway reports configuration from installed developer registrations; the Mac checks its Keychain. An existing credential can remain usable even when a new sign-in registration is unavailable. Capability labels describe implemented operations, not permission grants. Tools still enforce account access and scope. The separately gated owner-development tools are not ordinary connection capabilities.

To add an integration, add its public definition, implement its tool module, register it in `services.specs()`, and test input validation, missing access, denied permissions and failed reconnection. Add the credential slot to the database allowlist through a migration. Provision any developer OAuth registration outside git. A different authorization protocol needs explicit support and tests; a catalog entry alone does not implement it. The catalog supports the current Google/account OAuth and secure-token flows, not arbitrary authentication protocols.

## Limits

Spotify audio plays in Spotify. The iPhone uses Spotify's official App Remote SDK; the Mac uses Spotify's installed scripting interface. An explicit device ID can target another Spotify Connect player. The assistant checks player state before claiming success. Phone commands belong to the requesting device and active turn, expire after 100 seconds, and can be claimed once. Reconnects never replay them. Account tokens stay in the existing encrypted credential store; native iPhone authorization stays in Keychain. Starting playback ends voice capture. Spotify's account, Premium and developer-mode restrictions still apply; opening the app alone does not prove playback started.

GitHub and Supabase are on-demand readers; Notion and Todoist also support explicit workspace edits. Gmail is polled every two minutes and classified by a separate subscription worker, even during conversation. Failed items retry independently; classification decisions are retained, and a prolonged backlog produces one monitoring warning per incident. Reading a source does not import its entire account into memory. A cached excerpt is not current truth: tools must read again when a decision depends on current state. Search indexes can lag; pagination and nested blocks can contain more information. Google Tasks due dates are dates rather than appointment times. Notion searches titles only. Drive's text reader does not parse PDFs, images or binary attachments. GitHub comments, commits and code diffs use separate paginated reads.

On the phone, open Connections from the conversation menu. Google, GitHub, Supabase and Notion use the system sign-in sheet; Todoist uses a secure token form. Cloud credentials are encrypted with AES-GCM in private Supabase tables, bound to the owner and service, and decrypted only by the hosted worker. OAuth intents expire after ten minutes and can be redeemed once. Disconnect invalidates pending sign-ins and removes the stored credential. Mac Keychain connections remain local.

Start morning is available in the day panel and conversation menu. It starts a fresh morning session, loads the knowledge map, and fetches current calendar and email data before planning. Follow-up messages continue that session. Weather is fetched for the location in memory when relevant.

## Provider references

- [Google Tasks authorization](https://developers.google.com/workspace/tasks/auth)
- [Google Sheets read permissions](https://developers.google.com/workspace/sheets/api/reference/rest/v4/spreadsheets.values/get)
- [Google Contacts search](https://developers.google.com/people/api/rest/v1/people/searchContacts)
- [Todoist API](https://developer.todoist.com/api/v1/)
- [Notion page content](https://developers.notion.com/guides/data-apis/working-with-page-content)
- [GitHub fine-grained token permissions](https://docs.github.com/en/rest/authentication/permissions-required-for-fine-grained-personal-access-tokens)


## Developer registration

For Spotify, register a Web API/iOS app with bundle ID `com.carterwatts.assistant` and these exact redirects:

- `personal-assistant://spotify`
- `https://<project>.supabase.co/functions/v1/assistant/spotify/callback`
- `http://127.0.0.1:8766/spotify/callback`

Run `python scripts/cloud.py account spotify /private/path/client.json` with `{"client_id":"..."}` from that registration. Spotify uses PKCE and requires no client secret here. Add the testing account to Spotify's developer allowlist. The shared catalog defines scopes. The iPhone's first playback request also authorizes App Remote through the installed Spotify app.

Register an OAuth app for each OAuth-based provider. End users then press Sign in. Token-based providers retain their guided secure setup.
Configure the hosted callback as `https://<project>.supabase.co/functions/v1/assistant/github/callback`
or `/supabase/callback`. The local Mac deployment also uses `http://127.0.0.1:8766/github/callback`
or `/supabase/callback`; add that explicit URI to the provider registration. Do not enable wildcard redirects.

GitHub uses `read:user repo` because OAuth apps do not offer a read-only scope for private repository contents.
The ordinary connection tools only read. Supabase needs Organizations, Projects, Database and Edge Functions **read** scopes;
it does not need Secrets or SQL execution. This connection is separate from the assistant’s own database credentials.

Run `python scripts/cloud.py account github /private/path/client.json` (or `supabase`) with a file containing
`client_id` and `client_secret`. The command stores hosted secrets in Supabase and local registration details in the
Mac Keychain. Registration secrets are not bundled into either app or committed. Additional Mac installations need
the developer registration provisioned separately in this personal deployment. Hosted phone sign-in needs no such
local configuration. Refresh tokens are encrypted on the host, and never returned to the phone or model.


## Planned per-user customization

Recorded September 8, 2026. This is upcoming architecture work, not implemented multi-user support.

The deployment currently serves one owner. Before onboarding other users, isolate memory, conversations, model sessions, credentials, background jobs, and notification delivery by authenticated account. Test that one account cannot retrieve or act on another account’s data. Shared infrastructure must not imply shared assistant context.

Separate service capabilities from user choices:

- Calendar adapters expose supported operations through a common interface. Google is the first implementation; other providers must not require rewriting the assistant’s planning behavior. Unsupported capabilities stay explicit.
- Each account selects its connected calendars and where new events or commitments belong. Multiple calendars can coexist; each external record retains its provider, account, and native ID so updates reach the correct source.
- Conversational preferences determine whether a commitment belongs in a calendar, a task service, or internal reminders. Store those choices as per-user rules and validated routing settings. Ask when the destination is ambiguous; connecting an account alone does not authorize moving existing records.
- Keep one authority for each record. Cached views and memory references point to that source rather than creating independently editable copies. Changing providers needs an explicit migration or relinking step.
- Learn morning content, reminder behavior, and other assistant preferences per user. Once resolved, code enforces routing and delivery settings; the model interprets intent within them. Credentials, access boundaries, and validation remain structural.

The current owner’s Google Calendar and separate-reminder setup is one configuration to preserve during this work, not a default to impose on everyone.

## Sign-in and discovery

On iPhone, authorization first tries the provider's verified universal link, then the system authentication sheet. The host verifies the original, single-use connection intent before accepting success. Opening an app is not proof of account access or completion of an action such as playback.

`service_discover` researches public documentation for unfamiliar services. `service_connect` offers only an implemented connection from the catalog. Discovery never registers a new integration or grants capabilities by itself. A service without an adapter needs implementation before its sign-in can be offered.

The screenshot browser experiment has been removed from the apps, gateway and worker, along with Playwright and Chromium. Applied migration history is preserved. Its old private database tables are unused and can be retired separately; no existing account credentials or memory records are migrated by this refactor.

## Email drafts

Google email sending is a separate `google_mail_send` grant. Asking for an email offers the normal connection card, then `google_mail_draft` creates a reviewable draft. The phone and Mac show From, To, Cc, Bcc, subject, and body. Changes go through a new draft revision.

The model only has prepare/read tools. The client approves through a separate authenticated endpoint with the displayed version and content hash. The database rejects stale reviews and changes to an approved draft. A deterministic sender claims each approved draft once, checks the sending account, and calls Gmail. Uncertain delivery is never automatically retried. Drafts remain assigned to the Mac or cloud host whose account prepared them.

## LinkedIn access

`linkedin_read` reads public pages when LinkedIn serves them; `linkedin_notifications` searches LinkedIn emails through connected Gmail. Shared text, exports, and screenshots can also provide context. These do not constitute live access to the personal feed, inbox, or saved posts. Standard LinkedIn sign-in only grants identity data. Its broader member portability API is restricted to eligible EU/EEA and Swiss members. See [LinkedIn API access](https://learn.microsoft.com/en-us/linkedin/shared/authentication/getting-access) and [member portability eligibility](https://www.linkedin.com/help/linkedin/answer/a6214075).

## Notion registration

Create an OAuth connection in the Notion developer portal with Read content, Insert content and Update content and these exact redirects:

- `https://koauvyfxewczcajnlrfp.supabase.co/functions/v1/assistant/notion/callback`
- `http://127.0.0.1:8766/notion/callback`

Install its client ID and secret with `python scripts/cloud.py account notion /private/path/client.json`.
The registration belongs to a workspace where the developer can create connections.
Users then sign in and choose pages; they never create an internal connection or copy tokens.
Existing saved internal tokens continue working until disconnected. Notion uses HTTP Basic
client authentication and JSON token requests; its documented flow does not use PKCE.
Single-use state still binds callbacks to the owner, device and Notion intent.
Refresh tokens stay encrypted and are rotated under the existing credential lock.

[Notion OAuth authorization](https://developers.notion.com/guides/get-started/authorization)

## Bank accounts

Plaid Link connects banks and credit cards through the system sign-in sheet on iPhone or the browser on Mac. Both save to the same owned cloud ledger. The assistant offers this connection when asked about money; Connections also has an add-bank button. Connecting grants read access only. No tool can make payments, move money or trade.

`engine/finance/plaid.py` is the replaceable provider adapter. `sync.py` fetches incremental transaction pages without invoking a model, then commits the whole batch and cursor together. A pagination mutation restarts from the original cursor. Pending charges are retired when their posted replacements arrive; edits and removals replay safely. Failed syncs retain the last successful data and report an error. Ingestion normally checks every four hours, more often while the initial history is still loading. This fetches Plaid's available data, not a forced bank refresh; bank reporting can lag.

Private `assistant.bank_items`, `bank_accounts` and `bank_transactions` hold encrypted access tokens and source records, scoped to the owner. Tokens are bound to the owner, provider environment and Item by authenticated encryption. Anonymous and ordinary authenticated database roles cannot read these tables or call the gateway-only functions. Disconnect immediately stops reads and cancels pending sign-ins; the worker retries provider revocation before deleting the disconnected ledger. Reauthorization repairs an existing unhealthy Item instead of consuming a new connection.

`money_connect` opens the chat's sign-in prompt even when banks are already connected. Reading accounts does not open sign-in. The iPhone Money panel also has a direct add-bank action. `money_accounts`, `money_transactions` and `money_summary` return bounded reads with sync status and bank freshness. Money uses Postgres numeric and decimal strings; totals are computed in SQL, grouped by currency and pending status. Transfer and debt-payment categories are separate from spending to avoid counting card payments as purchases. Bank categorization is evidence, not certainty: unclassified transactions stay unclassified. Duplicate bank connections can still represent the same real account; do not link an already healthy account twice. Budgets, goals and personal explanations belong in ordinary structured memory. Transactions are not automatically copied into the knowledge graph or injected into every conversation.

The small Money sheet shows balances, payment due dates when provided, and freshness. Conversation remains the main interface. It does not claim a balance is a safe spending budget. Investment holdings and money movement are outside this integration.

Provision with `python scripts/cloud.py bank /private/path/plaid.json`, containing `client_id`, `secret` and an explicit `environment` (`sandbox` or `production`). It installs secrets into the gateway, Railway worker and Mac Keychain; secrets never enter Git or model tools. Add `https://secure.plaid.com/oauth/redirect` to Plaid's allowed redirect URIs. The gateway verifies the owned Hosted Link session, never a browser's success claim. Native clients receive only connection state, not access tokens.

Run the optional live Sandbox regression with `BANK_SANDBOX_CONFIG=/private/path/plaid-sandbox.json scripts/test.sh`; it uses the disposable local test database, creates only a fake bank Item and removes it afterward. Real bank connections are exclusively user-controlled. The personal Trial has ten lifetime Production connections; deleting an Item does not restore a slot. Sandbox tests use none of them.

Supabase database connections require certificate-verified TLS, including older Mac connection URLs. Bank tokens are encrypted separately from account and transaction records. Financial tool results are sent to the selected model and retained in conversation history; token encryption does not make those results local-only. The owner development tools and production database role remain administrative access, not a security boundary against the owner or a compromised host.

## Everyday tools

Maps run through the same native MapKit implementation on iPhone and Mac. Place search, driving/walking estimates and map links need no extra service account. Current location requires OS permission and is requested separately from named-place search. Results carry freshness; routes are estimates, not continuous tracking, business hours or reservation availability. The requesting app must be open to return a device command. Phone commands are owned by that device and active turn, expire, and are claimed once.

Location reminders add an arrival/departure condition to an existing contextual reminder on iPhone. They need Always location access and notification permission. Native notifications can fire while the app is closed. Editing the task invalidates the old location trigger at the next sync; a receipt never completes the task. Removing or delivering the OS notification restores ordinary follow-up on reconnect. An explicit task deadline still allows follow-up even without arrival. Changes made elsewhere cannot retract an offline phone's already scheduled notification until it reconnects. Real-device background delivery still needs verification.

`workspace_write.py` and `workspace_services.py` share a durable operation journal. Confirmed results replay without repeating the write. A lost response is marked uncertain and must be inspected, not blindly retried. Google Docs edits require the revision just read. Sheets checks a range fingerprint; Sheets and Notion do not offer an atomic compare-and-swap for these operations, so simultaneous external edits remain a limitation. New Google edit grants leave existing Calendar/Gmail credentials intact. Notion writes require insert/update permission in the developer registration and the user's shared pages.

Foreground model sessions can use native web search with the existing subscription runtime. Source-page reading remains bounded and SSRF-protected. Background memory workers keep web search disabled. `travel_sources` collects calendar entries and booking email excerpts for a bounded trip window; it neither confirms a booking nor supplies live flight status.

Product price watches read explicit structured offers from public HTTPS pages. They check hourly, alert once when a numeric threshold is met, and expire after 90 days. A missing/ambiguous offer is unknown, never a guessed price. Watches cannot read signed-in pricing, complete checkout or guarantee tax/shipping totals. Arithmetic, unit conversions and time-zone conversions are deterministic; currency conversion uses dated Frankfurter reference rates, not executable exchange quotes.

Bunny Man can work on ordinary websites through the foreground iPhone or Mac app. A user request opens the site in WebKit. Reading, following ordinary links and searching proceed directly. A reply to a selected reminder can authorize its task. The device can turn off renewal on the named site or save settings whose fields and values match the request. Other submissions show the actual controls for review. Scheduled events cannot start a browser task. A completed click needs a subsequent read to verify the site's result.

The chat shows the current site with **Take control**. For sign-in, verification or an unsupported control, Bunny Man can bring up the same tab with a short explanation. The owner interacts directly with the website and taps **Hand back** to continue. Taking control invalidates previously read controls. Cookies stay in the app's website data store on that device. The agent cannot inspect the page during handoff or use DOM controls from another origin. Session access expires after fifteen minutes. Some identity providers require an external browser and may decline embedded sign-in. Website interaction currently requires the iPhone or Mac chat to be open.
