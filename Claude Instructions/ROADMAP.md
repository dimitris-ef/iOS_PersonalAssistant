# Roadmap

## Now (build 21)

- [x] Multiple chats — list, new, switch, delete.
- [x] Quick Task — one sentence to the action model; nothing kept as a chat.
- [x] Fit history to Apple's on-device window (P6).

## Decision — 2026-11-11: test the app with a cloud model first

Owner's plan: use a strong cloud (API) model so the app itself can be tested
without the on-device model's understanding getting in the way. Once the app
is shown to work, any remaining misunderstanding is the model's, and the focus
moves to the offline model (Metis Action training).

How it works since build 26: when the chosen AI model is the **Cloud model**
and it is set up (endpoint, key, model name), it handles actions itself with
the app's tools, in chat and in Quick Task
(`AssistantEngine.chatModelThatActs`). Any on-device chat model keeps the
Metis Action path. No new setting, no database change.

Considered and set aside: exposing the phone as an MCP server. An iPhone
cannot be reached from the internet and iOS suspends background apps, so it
would need a relay server; inside the app the model and the tools already
live together, so MCP would add nothing. Worth revisiting only for
controlling the phone from another device.

## Next

1. **Owner tests build 21**: speed of an action, whether the reminder fired,
   harder sentences ("add a task to call the bank tomorrow", "remember that my
   dentist is Dr. Papadopoulos", "move the dentist to 4pm and rename it
   check-up"), plain chat, and the rest of the build 17 problems.
2. **Feedback feature** (owner's design): opt-in, off by default, on for the
   owner. Per action record: corrected (strongest) > dislike > like > accepted
   without complaint (weakest). After a dislike, offer "fix it" so it becomes
   a correction. Stays on the phone until the owner exports it. Real data is
   weighted above synthetic in training; keep some real data out of training
   as the exam. Format drafted: `ML/MetisActionModel/Dataset/v1/feedback_record_schema.json`.
   Storing it needs schema **V11 — freeze before you change**.
3. **Metis Action v0.2 training**: more varied phrasing (misses are mostly
   unfamiliar wording defaulting to `calendar.update`), plus real sentences —
   include statements like "I have an appointment with X on … at …" labelled
   `calendar.create` (P9).
   Keep the bare-sentence format. Measure with `ML/MetisActionModel/Eval/`
   against `baseline-v0.1-golden.json`.

## Later — asked for, not started

- **Virtual profile: places, travel and smart departure** (owner, 2026-11-12).
  The assistant should know *where* things are and plan around it like a real
  assistant. Pieces:
  1. Places memory — home, work, "the barber is at …"; learned when mentioned,
     or asked once ("Which barber? Where is it?") and never again.
  2. Current location, with permission — is the owner at home?
  3. Live travel time with traffic from Apple Maps (`MKDirections` ETA, on
     device, no API key or cost).
  4. Smart departure — on the day, re-check travel time and move the "time to
     leave" reminder earlier when there is traffic, saying why.
  5. Ask instead of guessing when a place is unknown.
  6. **Trip card** (owner, 2026-12-01). Every appointment you have to go to
     gets a card: when, where (exact place), how (car / bus / walking),
     how long the appointment lasts, getting-ready time, travel time with the
     traffic expected at that hour, tolls on the route, and when to leave.
     Owner's example: "tomorrow I have to go to another city at 11:30" — the
     assistant gathers what it needs, asks questions to fill the gaps, and
     plans backwards from 11:30 (get dressed → leave → arrive early).
     Facts come from tools, never from the model's memory: Apple Maps
     `MKDirections` (travel time for a planned departure, route `hasTolls`,
     with/without-tolls comparison), live re-check on the day; weather
     possibly via WeatherKit. Toll *prices* have no Apple source — open
     question for the owner.
  **Owner's decisions (2026-12-01):**
  - Personally travels by car, but the assistant must learn the person *and*
    reason for itself: another country → assume a flight; an island → ferry
    or flight; then let the owner correct it on the card.
  - Questions: the *required* ones are asked first (in chat); then the
    *optional* ones all at once, kept inside the card, where the person
    answers as many as they like.
  - Location: yes, with proper permission requests.
  - Tolls: the price is wanted too, plus any other helpful information.
    Apple Maps gives tolls yes/no but no price, and nothing for flights or
    ferries → needs a web lookup through the cloud model, with the source
    and date shown on the card.
  - How early to arrive is **the app's job to find out**, not a setup
    question: start from a sensible default, learn from what actually
    happens (location shows when the owner really arrived; late or early),
    and ask inside a card only if it truly needs to. General rule from the
    owner: personal preferences are learned by the app, not asked up front.
  Already there to build on: events carry `travelDuration` and
  `preparationDuration`; reminder plans have preparation and leave stages; the
  profile has a default preparation time; memory stores facts.

- **Claude as a cloud model + saved connections** (owner, 2026-12-02; to be
  done BEFORE P17 and the dial, at the owner's request).
  - The owner has Claude Max, which includes **$100/month of Claude API
    credits** (support.claude.com article 17154008): claimed in claude.ai →
    Settings → Billing → API credits → "Link organization" (after 7 days on
    Max), then a normal API key from the Claude Console. Credits expire each
    billing cycle (no rollover); when used up, requests stop until next month
    unless the organization has paid credits/auto-reload; never charged to
    the plan. Direct Messages API use from our app counts.
  - Build: a native Anthropic Messages API adapter (`RemoteAPIAdapter`
    already supports several services) — `POST https://api.anthropic.com/
    v1/messages`, headers `x-api-key` + `anthropic-version`, native tool use
    (`tool_use` / `tool_result` blocks), not an OpenAI-compatible shim.
    Default model `claude-opus-5-5` (thinking always on, effort default
    medium; forced tool_choice not allowed → `auto`; no temperature). Check
    `stop_reason` incl. `refusal`. Prompt caching on the system prompt +
    tools to stretch the credits. Later, Anthropic's server-side web search
    tool can feed the trip card (tolls, ferries, flights).
  - Saved connections: a list of named cloud setups (service, endpoint,
    model, key — each key in the Keychain under its own entry), one active,
    switch with a tap, edit, delete. Settings live in UserDefaults/Keychain
    (`RemoteAIConfigurationStore`, `KeychainCredentialStore`) — no SwiftData
    schema change.

- **Persistence dial — "how annoying should I be?"** (owner, 2026-12-02).
  ADHD people need reminding until it is done, even when it gets annoying.
  One setting, four levels (proposed):
  1. Gentle — one notification.
  2. Normal — notification, then one follow-up if not marked done.
  3. Persistent — repeats every few minutes until marked done; breaks
     through Focus (time-sensitive notifications).
  4. Relentless — as 3, then becomes a real alarm (AlarmKit) that has to be
     dismissed, and keeps coming back until done.
  Plus a per-item override ("this one is important"). Per the owner's rule,
  the app also learns: if reminders at the current level are often ignored,
  it raises them for that kind of thing (and says so).
  Groundwork already in code: `EscalationLevel` (gentle/standard/insistent/
  alarm), `SupportPreferences.defaultEscalation`, follow-up and snooze
  policies (escalate after N snoozes), `flexibleNudgesPerDay`. Gap: plain
  "remind me" reminders go to Apple Reminders as a single alert and get none
  of this — they must be brought under the same ladder. Needs P17 (seeing
  and ticking reminders in the app) first: repeating until done requires a
  way to say "done".
  **Owner's direction (2026-12-02):** no fixed rules like "quiet at night".
  The app provides tools; the AI decides per situation, from what it knows
  about the person. The dial is the person's preference the AI reads, not a
  rulebook. There must be a mode that bypasses everything (silent switch,
  Focus, sleep) — on iOS that is an AlarmKit alarm (Apple's Critical Alerts
  entitlement is granted only for medical/safety apps). When something is
  important, the AI asks the person ("Should this one wake you up if
  needed?") rather than guessing.

- **"Did you do it?" follow-through** (owner, 2026-11-04). Not only create a
  reminder, but afterwards ask whether the task was done, and whether on time.
  Based on the answer, keep reminding with different notifications, or set an
  alarm, escalating as needed. This is the app's founding idea (a dismissed
  notification is not a completed task). Existing groundwork to build on:
  `Docs/FOLLOW-UP.md`, `Docs/EXECUTIVE-SUPPORT.md`, the "Proactive reminders",
  "Follow up if not confirmed" and "Require completion confirmation" settings.
- Voice input for Quick Task (on-device speech-to-text is stubbed in TestFlight:
  whisper.cpp `PPAI_WHISPER_RUNTIME=1` defect).
- Chat titles written by the model rather than taken from the first message.

## Waiting on the owner's decision

- Bring the curated v2 `train.jsonl` (in `dimitris-ef/0.8b-training-001`) into
  `ML/MetisActionModel/Dataset/v1/`. The model was most likely trained on it.
- Strip the stray `"Evaluation wording: "` prefix from `golden_eval.jsonl`.

## Older open items

Files-picker GGUF import (#123); no SHA-256 on the Hugging Face catalog entries
(Hugging Face is blocked from the cloud session); calendar event lookup not
wired (fixed in build 22, P7); no CI check that
`protocol_v1.json` still matches the Swift protocol. Full list:
`Docs/OPEN-ITEMS.md`.
