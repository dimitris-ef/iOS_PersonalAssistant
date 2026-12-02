# How we work

## The project in one paragraph

MetisAI is a native iPhone ADHD / executive-function assistant (SwiftUI, a
Swift package plus an XcodeGen app project). Founding idea: *dismissing a
notification is not the same as completing a task.* Chat models are
replaceable; the owner's conversations, tasks and memories belong to the app.
Actions (reminders, tasks, events) are interpreted by a separate small model,
**Metis Action**, which the owner trains (`ML/MetisActionModel/`, training
repo `dimitris-ef/0.8b-training-001`).

## Branch

- All work: **`claude/iphone-ai-assistant-arch-ww96mv`** — even if a session is
  started on another branch, the owner has asked for this one.
- **Never use branch `ChatGPT`.**

## Checking work

- The cloud session has **no Swift compiler. CI is the compiler.**
- Four lanes, path-filtered: Swift Tests (`Sources/**`, `Tests/**`), Apple SDK
  Check and iOS Simulator Preview (`iOS/**`, `Sources/**`), Local model runtime
  (local AI sources only). `Docs/**`, `ML/**` and this folder trigger none.
- **TestFlight**: run `testflight-deploy.yml` by hand on the branch. Build
  number = the workflow's run number. It succeeds only when App Store Connect
  reports the build VALID. Takes ~15–20 min: wait, then check once. A run that
  is cancelled still uses up its number (build 19).
- **"Build N never appeared in App Store Connect"** after a successful
  upload (build 29): Apple is slow or rejected the binary after upload. Ask
  the owner to look in TestFlight and in their email before uploading again;
  a re-upload uses a new build number.
- **A job "cancelled" after exactly 15 minutes** with no logs means GitHub never
  gave it a macOS machine (builds 19 and 22). It is not the code. Re-run it
  later; do not change code because of it.
- Be frugal: one well-timed check, not polling. Ask for one run, not lists.

## Working with the owner

- **Discuss first, code on "go"** (owner, 2026-11-12). When the owner reports
  problems or ideas, investigate (reading code is fine) and propose fixes with
  their trade-offs and any decisions needed. Do not change code, push, or start
  builds until the owner says to go ahead.

- Explain every problem **in plain terms as well as technically**.
- The owner tests on their own iPhone and reports what happened. When the cause
  is unclear, say exactly what to try and what to report back.
- Short commit messages. No model names in commits or code.
- When an action needs the owner (TestFlight install, App Store Connect,
  training runs), say so plainly.

## Swift traps that recur here

- `await` inside `??`, `&&`, `||`, `XCTAssert*` or `XCTUnwrap` does not compile
  (autoclosures). Bind to a `let` first.
- A ternary in `foregroundStyle` needs both branches the same type:
  `Color.secondary : Color.orange`, not `.secondary : Color.orange`.
- **Changing a SwiftData model**: freeze the current class into the current
  schema version *first* (`PersonalAssistantMigrationPlan`, "Adding V11").
  "Purely additive" is not an exemption — that is what crashed build 16.
- llama.cpp: `llama_sampler_sample` already accepts the token. Never call
  `llama_sampler_accept` after it (build 18/20 crash).

## "A required agreement is missing or has expired" (HTTP 403)

Seen 2026-11-19 in the "Confirm an App Store Connect record exists" step.
Apple periodically updates the Developer Program License Agreement; until the
Account Holder accepts it, the API refuses requests and uploaded builds are
not processed (build 29 "never appeared"). Only the owner can fix it: accept
the agreement at developer.apple.com/account or in App Store Connect →
Business. Then re-run the deploy. Do not retry before that — it fails the
same way.

## Product principle: tools + AI, not fixed behaviour (owner, 2026-12-02)

"We give an app with tools and an AI to control them based on the user."
Do not design fixed rules ("quiet at night", "always 15 minutes early") and
do not ask the owner to pick them — the honest answer is "it depends", and
the AI is what decides, per person and per situation, using tools and what
it has learned. Ask the owner only real product decisions; behaviour that
depends on the situation is the AI's job (and the AI may ask the user in the
app when something is important).
