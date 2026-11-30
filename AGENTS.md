# AGENTS.md

Guide for AI coding and editorial agents working in this repository (Claude, Codex, Cursor and others).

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
[`.agents/skills/artsy-studio/SKILL.md`](.agents/skills/artsy-studio/SKILL.md). It talks to the `agent` Edge Function with a scoped key (`ak_ro_…` read-only or `ak_rw_…` read-write) using `curl` only. Agents never publish, send newsletters or delete; a human publishes in Studio.
