# Guest Mode validation

## Approved scope

An owner or current bot administrator may invoke the bot by mentioning it in a message replying to an existing voice, audio, or audio document, without bot membership in that chat. Preserve ordinary automatic transcription. Use the existing local transcriber and persisted global FIFO with existing limits/retries/cleanup. Answer with `Transcribiendo…`, persist the inline message identifier, and edit it to the transcript or final error. Safely truncate long guest transcripts with an explicit incomplete-text notice; never summarize. Guest responses must not use ordinary chat sends or reactions.

Deploy the reviewed feature branch to the user-confirmed GPU server `exame` for a real-client test. Keep the PR open until the user confirms the guest download/edit smoke test. An administrator-request approval workflow is a separate future PR, not this change.

## RED/GREEN record

1. Baseline reported by Test Writer: 134 existing Elixir tests passed.
2. Initial feature tests: 33 failures of 176 tests. Parent independently reproduced 21 failures in 28 selected routing/adapter/worker tests. Missing routing, persistence fields, formatting, and inline delivery were the failure causes.
3. Initial implementation: 176 Elixir tests and 9 Rust tests passed, but two independent reviewers found production defects hidden by incorrect fixtures: nested ExGram structs could not be JSON-encoded by Req, and incoming invocation authorization used outgoing-response metadata. Review also exposed enqueue compensation and idempotent edit recovery defects. This state was not deployed.
4. Test Writer corrected the contract from provider semantics: authorize incoming `guest_message.from`, reject missing/bot senders and `sender_chat`, and do not trust referenced-message senders or `guest_bot_caller_user`. Adapter assertions now require cleaned map payloads and exercise real Req JSON encoding. Added queue/persistence failure compensation, secret-safe logging, old-schema migration, duplicate/capacity, and idempotent-edit recovery tests. Full RED: 24 failures of 194 tests. Parent independently reproduced 6 failures of 19 selected adapter/worker tests.
5. Production fixes use generated ExGram APIs, compensate enqueue failures, handle `message is not modified` as success, and migrate the SQLite schema transactionally. Implementer reported 194 Elixir tests and 9 Rust tests passed, formatting and compilation checks passed, and test/support checksums unchanged.
6. Parent fresh verification: `mix test` returned `Result: 194 passed`; `mix format --check-formatted` and `git diff --check` passed.

Commands use the installed Erlang 29.1.1 and Elixir 1.20.4-otp-29 toolchain. The development environment's mise executable was unavailable; explicit toolchain PATH was used. No test result implies a CUDA or real Telegram guest round trip.

## Remaining acceptance

- Both independent scoped re-reviews passed: spec/security reviewer verified real Req HTTP serialization and caller authorization; reliability reviewer verified enqueue compensation, idempotent restart delivery, and transactional migration. They independently reran all 194 Elixir tests and all 9 Rust tests without failures.
- Publish the reviewed commit and open a PR without merging.
- Verify authorized access, existing checkout/state/revision, and queue on `exame` before deployment. An earlier Coco target was corrected by the user; Coco is not the GPU deployment host.
- Verify `getMe.supports_guest_queries` using the actual deployed token; an accessible configuration may refer to a different bot/token and is not proof of the deployed identity.
- Deploy the reviewed revision, verify service health and installed revision, and notify the user to test an actual reply-to-audio guest mention.
- User confirms guest audio can be downloaded and the placeholder edits into the transcript in a real Telegram chat without bot membership.

## Known limitation

Posting a Telegram placeholder and persisting a local queue job are not a distributed transaction. Enqueue errors and process-call failures are compensated, but an abrupt kill between remote success and local persistence can leave an orphan placeholder. No arbitrary guest query expiry duration is assumed.
