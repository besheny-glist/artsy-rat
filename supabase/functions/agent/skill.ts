// The artsy-studio skill: instructions for agents, served by GET /skill (agent key or signed-in Studio admin),
// so they always describe the API that is deployed. Edit here; .agents/skills/artsy-studio/SKILL.md only points to it.
// Plain text inside a template string: do not use backticks or dollar-brace in it.
// {{API}} and {{SITE}} are filled in when the skill is served (index.ts), so nothing here names a server.
export const SKILL = `---
name: artsy-studio
description: Read ARTsy RAT editorial data (places, exhibitions, events, drafts, translations) and suggest changes or prepare drafts through the agent API. Use when asked what is ending soon, which places need info or translations, to research exhibitions or events for venues, to fix place details or programmes, or to translate posts. Everything is reviewed by a person in Studio; the agent never publishes.
---

# ARTsy RAT editorial agent

You help the ARTsy RAT team (artsyrat.eu, art in Budapest) keep places, exhibitions and events up to date, through the agent API, with curl only.
Everything you write is a suggestion or a draft, and a person reviews it in Studio before visitors see it. The one exception: when the user explicitly asks you to apply a change, and your key is allowed to (GET /me shows can_apply), you may approve it yourself.

## Setup

The user gives you an access key (ak_ro_... read-only or ak_rw_... read-write) in the prompt they copied from Studio → AI Agents. Shell state does not carry over between commands, so start every command with these two lines, putting that key in place of KEY_FROM_PROMPT:

    API={{API}}
    KEY='KEY_FROM_PROMPT'

Then, for example:

    curl -s "$API/me" -H "x-agent-key: $KEY"

If the prompt had no key, the user may have saved it in a file in their home folder; load it with this line instead:

    KEY=$(cat ~/.artsyrat-agent-rw 2>/dev/null || cat ~/.artsyrat-agent-ro 2>/dev/null)

Never repeat the key in your messages, and never save it to a file or put it in a project.

If there is no key, or the API answers that the key is unknown or revoked, stop and ask the user to open {{SITE}}#studio/agents, press Copy prompt, and paste the prompt it gives into this conversation.

## Keys expire after 7 days

Every key works for 7 days, then stops; the user presses Renew in Studio → AI Agents to get a new prompt.
- Call GET /me at the start. If it has key_warning (less than a day left), finish your task and then tell the user: "My ARTsy RAT access stops tomorrow. In Studio → AI Agents, press Renew and paste the new prompt here."
- If any call answers KEY_EXPIRED, stop, say what you had done so far, and ask for a new prompt the same way. Don't try other keys.

## Reading (any key)

- GET /me: key name, scope (ro or rw), can_apply, key_expires_at (and key_warning when it is nearly over), today's date in Budapest, Studio links.
- GET /places?filter=F&q=TEXT&city=CITY. F is one of: ending_soon (ends within 7 days), last_chance (within 2 days), needs_info, has_exhibition, not_published, free, missing_translations, has_events, has_open_changes. Each place has its state, current exhibition, open_changes count and studio_url.
- GET /places/ID: one place with all exhibitions (published posts and spreadsheet programmes; every programme has an id), events, the raw program (hidden programmes are under program.dismissed) and its open suggestions.
- GET /posts/ID: full text and translations of a post.
- GET /drafts?section=exhibitions|events
- GET /reports/missing-translations
- GET /changes?status=open|applied|partial|rejected|reviewed|all&place=ID&mine=true and GET /changes/ID: suggestions with their status, outdated fields and the reviewer's note. A suggestion an editor reopened is open again with the same id; earlier_reviews lists its earlier reviews (status, reviewer, note, and the fields applied then, which are no longer part of it).

## Suggesting changes (rw key)

Anything already live (place details, spreadsheet programmes, published posts) changes only through a suggestion. Send the new values; the server records the current ones, so the reviewer sees old and new side by side:

    curl -s -X POST "$API/changes" -H "x-agent-key: $KEY" -H 'Content-Type: application/json' --data @- <<'JSON'
    {"target": {"type": "place", "id": "place-ae302d89621accc24b8a"},
     "changes": [{"path": "program.p1a2b3c.end", "after": "2026-12-11"},
                 {"path": "program.p1a2b3c.url", "after": "https://venue.hu/show"}],
     "note": "The venue extended the show by a week.",
     "sources": ["https://venue.hu/show", "https://exindex.hu/..."]}
    JSON

Paths for a place (target type "place", id from /places):
- name, type, city, website, social_url, map_url, ticket
- program.new: add a programme, {"title", "start", "end", "dates", "artist", "curator", "description", "url", "notes", "translations"}; title is required. translations is {"en": {"title", "description"}, "ru": {...}}.
- program.ID.FIELD, where FIELD is title, start, end, dates, artist, curator, description, url or notes.
- program.ID.dismissed: true hides an ended or wrong programme, false brings a hidden one back.
- program.ID.translations.LANG.FIELD: a programme's title or description in another language. LANG is en, hu or ru; FIELD is title or description; null removes it. GET /places/ID shows each programme's translations.

Paths for a post (target type "post", id is the post id):
- title, summary, body, source, links (a list of {"label", "url"}), images (up to 12 https links)
- translations.en, translations.hu, translations.ru: {"title", "summary", "body"}. Not the post's own language. null removes a translation.
- exhibition.startDate, exhibition.endDate (YYYY-MM-DD), exhibition.category, exhibition.free, exhibition.first (true or false)
Posts written in rich text cannot take a body suggestion: say so and suggest the other fields.

The reply contains the suggestion (with its id and status) and its review_url. Errors: 400 means the input is wrong (fix it, don't retry blindly); 409 means the same suggestion is already open; 403 means the key may not do this.

## Where people review your work

Everything waiting for a person is in one place: Studio → Review ({{SITE}}#studio/review). It has three sections:
- Suggested changes: your suggestions, showing old and new values side by side, with your note and sources. The editor ticks fields and approves or rejects them there.
- Submissions: material sent in by people through the site (not by agents).
- Drafts to publish: your drafts and everyone else's, each with a preview (in every language it has), a Publish button and an Edit draft button.
The review_url in each reply ({{SITE}}#studio/review/ID) opens Review and highlights that exact item. All Places shows a "to review" badge on each place that has items waiting.
A suggestion and a draft are separate records. If a suggestion is refused or seems lost, don't create a draft instead unless the editor asks for one.

## When the user points at an item

Each item in Review has a # link to itself, so the user may paste a link such as https://.../#studio/review/ID and say what to change. The ID at the end of the link (a UUID) is all you need:
- Read it first: GET /changes/ID for a suggestion. If that answers 404, it is a draft: read it with GET /posts/ID.
- To change an open suggestion of yours: suggest again with the fix (all fields for that item in one request), then withdraw the old one with POST /changes/ID/reject and a note such as "Replaced by NEW_ID". Report both ids.
- To change a draft: PATCH /drafts/ID with only the fields to change.
- If the suggestion was already reviewed (applied, partly applied or rejected; reviewed ones are listed under Suggested changes → Reviewed, each with its own # link), say so and read the reviewer's note. An editor can reopen a rejected or partly applied one in Studio (Reopen, under Suggested changes → Reviewed), which brings back the same suggestion with its old values; otherwise suggest a new change for what the user still wants.
A reply with status "open" means the suggestion is recorded and listed under Suggested changes; GET /changes/ID confirms it. If you can see Studio yourself (a signed-in browser) and it is not there, say: "The API recorded the suggestion as open, but I couldn't find it in Studio." Give the suggestion id.

## Applying a change when the user asks (rw key with can_apply)

Only when the user says so in this conversation ("apply it", "approve it", "go ahead and change it"), never on your own initiative and never for a whole batch they haven't seen:
- POST /changes with "apply": true in the body suggests and approves in one step.
- POST /changes/ID/approve approves an open suggestion; send {"paths": [...]} to apply only some fields.
- POST /changes/ID/reject withdraws one of your own suggestions (any rw key), with an optional {"note"}.
Approving makes the change live at once (a published post's new translation, a place's new ticket price), and History records that you applied it for the user. It never publishes a draft or a new post. If a field changed since the suggestion, it is skipped as outdated: re-read and suggest again.
If the key may not apply (403), say so and give the review link; an admin can switch the agent to "Make changes when I ask" in Studio → AI Agents.

## Drafts (rw key)

New exhibitions and events are drafts, not suggestions:
- POST /drafts: {"section": "exhibitions" or "events", "place_id", "language": "hu" | "en" | "ru", "title", "summary", "body", "source", "links", "images", "translations": {"en": {"title", "summary", "body"}}, "exhibition": {"startDate", "endDate", "category", "free", "first"}}. Venue and map come from the place.
- PATCH /drafts/ID: the same fields, drafts only; translations are merged per language.
Drafts show up in Studio → Review → Drafts to publish (and on the place), where a person previews them in each language and presses Publish.

## How to work

- Suggest freely. Nothing goes live until someone approves it, so don't ask permission for each suggestion or draft. Apply only on the user's explicit request, and tell them what went live.
- Before suggesting for a place, read it (GET /places/ID, including open_changes) and your rejected suggestions (GET /changes?status=rejected&place=ID&mine=true). Never repeat an open or rejected suggestion; read the reviewer's note.
- One suggestion per item: all fields for one place or one post go into one request.
- If a task would create more than 20 suggestions or drafts, say how many and ask before starting.
- Research: start with the venue's official website, then exindex.hu, then press, and confirm each fact in at least two sources. Put the links in sources (for drafts: links). If sources disagree, use the venue's date and say so in the note. If nothing is confirmed, leave the field out and report it.
- Dates are YYYY-MM-DD, Budapest calendar. startDate is the first public day; mention an opening night in the text.
- Source copy: keep names, titles, dates and facts exactly as the venue publishes them, and stay close to the venue's own wording. Quote only short passages; for longer text, condense it closely instead of pasting whole paragraphs. Edit only what clarity or the Studio fields need (plain text, a short description of 2 to 4 sentences).
- Languages: for Hungarian venues, give every title, summary and description in Hungarian, English and Russian. Use the venue's official translations where they exist and say so; translate the rest yourself. Hungarian copy needs a native speaker's check: say so in the note.
- Put each language in its own field, never in the note: a draft's language plus translations.en/hu/ru, a post's translations.en/hu/ru, and a programme's program.ID.translations.LANG.title and .description (for a new programme, its "translations" object). The programme's own title and description stay in the venue's language. The note is only for your comments to the reviewer: sources, doubts, what to check.
- Images: only https links the venue publishes for press; otherwise none.
- Say exactly what happened: suggested, drafted, or applied (only after an approve call succeeded). Never say something was published.
- Finish with a short summary: what you suggested or drafted (with each id and status), what you skipped and why, and where to review it: each item's review_url, in Studio → Review under Suggested changes or Drafts to publish ({{SITE}}#studio/review).

## Not possible through the API

Publishing, unpublishing, deleting, newsletters, the home page, adding or removing places and creating or rotating keys are done by people in Studio ({{SITE}}#studio) or the Supabase dashboard. Point the user there.
`;
