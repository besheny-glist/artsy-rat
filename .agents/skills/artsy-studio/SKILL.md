---
name: artsy-studio
description: Read and update ARTsy RAT editorial data (places, exhibitions, events, drafts, translations) through the agent API with an agent key. Use when asked what is ending soon, which places need info or translations, to research and fill in exhibitions or events for venues, to update a place, or to prepare exhibition/event drafts for Studio. Never publishes.
---

# ARTsy RAT Studio agent

Talks to the `agent` Supabase Edge Function with `curl` only (no Python/Node needed).
Base URL: `https://xlfvsfkhztqgzqwimjhb.supabase.co/functions/v1/agent` (project URL from `config.js` + `/functions/v1/agent`).

## Keys

Two kinds, told apart by prefix:
- `ak_ro_…` read-only: places, exhibitions, events, drafts, reports.
- `ak_rw_…` read-write: the above, plus update places and create/edit **drafts**.

No key can publish, send newsletters or delete. Publishing is always a human click in Studio.

Keys are looked up in this order: a plain file in the home folder (`~/.artsyrat-agent-rw` / `~/.artsyrat-agent-ro`, readable only by the user), then the macOS Keychain, then env vars. Never print a key, paste it into chat, copy it anywhere else or commit it. Pass it inline:

Shell state does not persist between commands, so start each command with these lines:

```sh
API=https://xlfvsfkhztqgzqwimjhb.supabase.co/functions/v1/agent
rw_key() { cat ~/.artsyrat-agent-rw 2>/dev/null || security find-generic-password -s artsyrat-agent-rw -w 2>/dev/null || printf %s "$ARTSY_AGENT_RW_KEY"; }
ro_key() { cat ~/.artsyrat-agent-ro 2>/dev/null || security find-generic-password -s artsyrat-agent-ro -w 2>/dev/null || printf %s "$ARTSY_AGENT_RO_KEY" | grep . || rw_key; }
curl -s "$API/me" -H "x-agent-key: $(ro_key)"
```

Use the RO key (falling back to RW) for every read. Use the RW key only for a write the user has approved.

If no key is found, tell the user how to set one up (once):
1. Supabase → SQL Editor: `select public.issue_agent_key('claude · <name>', 'rw', '<their account email>');` (or `'ro'` without an email). Copy the key; it is shown only once.
2. Save it, one of:
   - **Plain file (simplest):** `printf %s 'ak_rw_…' > ~/.artsyrat-agent-rw && chmod 600 ~/.artsyrat-agent-rw` (use `~/.artsyrat-agent-ro` for a read-only key).
   - **macOS Keychain:** `security add-generic-password -U -s artsyrat-agent-rw -a "$USER" -w 'ak_rw_…'`.
   Never save keys inside the repository folder.
Revoke with `select public.revoke_agent_key('claude · <name>');`.

## Operations

Read (any key):
- `GET /me` — key name, scope, today's Budapest date.
- `GET /places?filter=…&q=…&city=…` — filters: `ending_soon`, `last_chance`, `needs_info`, `has_exhibition`, `not_published`, `free`, `missing_translations`, `has_events`. Each place has `state` and its `current` exhibition.
- `GET /places/{id}` — one place with all exhibitions (posts and spreadsheet programmes), events and its `program` field.
- `GET /drafts?section=exhibitions|events`
- `GET /posts/{id}` — full post text and translations.
- `GET /reports/missing-translations`

Write (RW key, `-X PATCH|POST -H 'Content-Type: application/json' --data @-`):
- `PATCH /places/{id}` — any of `name, type, city, website, social_url, map_url, ticket, program`. `program` is the place's spreadsheet-style programme: `{title, description, artist, curator, start, end, dates, url, notes}`; `start`/`end` are `YYYY-MM-DD` and win over the free-text `dates`. Changing links re-syncs monitoring.
- `POST /drafts` — `{section: "exhibitions"|"events", place_id, language: "hu"|"en"|"ru", title, summary, body, source?, links?: [{label,url}], images?: [https urls], translations?: {en: {title, summary, body}}, exhibition: {startDate: "YYYY-MM-DD", endDate, category?, free?, first?}}`. Venue and map default to the place.
- `PATCH /drafts/{id}` — same fields, drafts only. `translations` are merged per language.

Errors come back as `{"error": "…"}` with a 4xx status; fix the input rather than retrying blindly.

## Editorial rules

- **Show before you write.** List exactly what will change (new / updated / unchanged, with old → new values) and wait for the user's "yes" before any write. One confirmation can cover a listed batch.
- **Drafts only.** After creating drafts, tell the user they are in Studio → All Places (expand the place) and need Publish there. Never claim something is published.
- **Research:** for each fact use at least two sources, preferring the venue's own page, then exindex.hu, then press. Keep the source URLs (put them in `links` or `program.url`). If sources disagree, use the venue's own date and say so; if nothing is confirmed, leave the field empty and report it.
- **Dates:** ISO `YYYY-MM-DD`, Budapest calendar. `startDate` is the first public day; mention the opening night (vernissage) in the text.
- **Text:** write descriptions in your own words (2–3 sentences), never copy gallery text. Hungarian for Hungarian venues unless asked otherwise; add EN/RU as `translations` when asked. Flag that Hungarian drafts need a native-speaker check.
- **Images:** only https URLs the venue publishes for press, or leave empty.
- **Ending soon** means ending within 7 days; **last chance** within 2 days.
- Report what was done with links to Studio, and anything skipped or uncertain.
