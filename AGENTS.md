# AGENTS.md

Guide for any AI coding or editorial agent working in this repository.

## Project

ARTsy RAT: art discovery in Budapest. A static site with no build step (plain HTML, CSS and JavaScript) plus a Supabase backend. English, Hungarian and Russian.

- Frontend: `index.html`, `app.js` (public site and editor), `platform.js` (Studio: All Places, review, newsletter), `monitor.js`, `social.js`, `editor.js`, `api.js` (Supabase REST wrapper), `i18n.js`, `style.css`.
- Data shipped with the site: `exhibitions.json`, `places.json`, `monitor-sources.json`, `monitor-feed.json` (refreshed twice daily by `.github/workflows/monitor.yml`). `content.json` is local seed data; the deploy replaces it with `[]`.
- Backend: `supabase/migrations/*.sql` (tables, RLS, RPCs) and `supabase/functions/*` (Deno Edge Functions: `deliver`, `unsubscribe`, `agent`).

## Run and test

```sh
python3 -m http.server 4173          # then open http://localhost:4173
node --test tests/*.test.cjs         # frontend / contract tests (also run in CI)
python3 -m unittest discover -s tests -p 'test_monitor.py'
```

## Deploy

- Pushing to `main` runs `.github/workflows/pages.yml`: tests, then publishes an explicit list of public files to GitHub Pages. Files not in that list (docs, tests, `supabase/`, `.agents/`) are never published.
- Supabase changes are applied by hand: run new migrations in the SQL Editor, deploy functions from the dashboard or CLI. Merging does not touch Supabase.

## Conventions

- When changing a script or `style.css`, bump its `?v=` tag in `index.html` so browsers fetch the new file.
- Every new UI string needs EN, HU and RU (`i18n.js`, or the `words` table in `platform.js` for Studio).
- Keep changes small and in the existing style; there is no bundler or framework.
- Never commit secrets: no service-role keys, Resend keys or agent keys. `config.js` holds only the public URL and publishable key.
- Branch from `main` and open a pull request; do not push to `main` directly.

## Editorial data (Studio)

To read or prepare places, exhibitions, events, drafts and translations, use the skill in
[`.agents/skills/artsy-studio/SKILL.md`](.agents/skills/artsy-studio/SKILL.md). It loads its instructions from the `agent` Edge Function (`GET /skill`) and talks to it with a scoped key (`ak_ro_…` read-only or `ak_rw_…` read-write) using `curl` only. Agents read, suggest changes to live places and posts, and create drafts; a person approves suggestions and publishes in Studio. Agents never publish, send newsletters or delete.

- The instructions live in `supabase/functions/agent/skill.ts` and are deployed with the function. Keep them in step with `index.ts`.
- Suggestions are the `changes` table (`supabase/migrations/016_changes.sql`): `suggest_change`, `review_change`, `save_change`, `revert_change`, and `reopen_change` (migration 019: a rejected or partly applied suggestion goes back to open with its old values; earlier reviews are kept in `reviews`; checks in `tests/reopen.sql`). People review them in Studio → Review (`#studio/review`, `platform.js`), the one inbox for suggestions, submissions and drafts; `#studio/review/ID` opens one item.
- Translations of programmes live in the `translations` table (`supabase/migrations/018_translations.sql`), one row per place, programme, language and field. They change only through suggestions (`program.ID.translations.LANG.FIELD`, or `translations` inside `program.new`); the programme itself stays in the venue's language. Rollback-only checks: `tests/translations.sql`. Field paths and validation are defined there, once, for Studio and agents alike. An agent may approve a change itself only when its user asks and an admin allowed the key (`set_agent_key_apply`).
- Keys are created, renewed and disconnected in Studio → AI Agents (`create_agent_key`, `renew_agent_key`, `disconnect_agent_key`, `set_agent_key_access`; migrations 016 and 017). Names are per person; connecting again with the same name gives that agent a fresh key. The key travels in the prompt the user pastes into the agent, so every key expires after 7 days (`agent_key_life`). Never commit a key.
