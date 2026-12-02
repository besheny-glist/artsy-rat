---
name: artsy-studio
description: Read ARTsy RAT editorial data (places, exhibitions, events, drafts, translations) and suggest changes or prepare drafts through the agent API. Use when asked what is ending soon, which places need info or translations, to research exhibitions or events for venues, to fix place details or programmes, or to translate posts. Everything is reviewed by a person in Studio; the agent never publishes.
---

# ARTsy RAT editorial agent

The full instructions are served by the agent API, so they always match what is deployed. Load them first and follow them for the rest of the session:

Use the key and the address the user gave you in this conversation (the prompt from Studio → AI Agents). Without a prompt, take the address from supabaseUrl in config.js plus /functions/v1/agent, and load a saved key:

```sh
API="$(sed -n "s/.*supabaseUrl: *'\([^']*\)'.*/\1/p" config.js)/functions/v1/agent"
KEY=$(cat ~/.artsyrat-agent-rw 2>/dev/null || cat ~/.artsyrat-agent-ro 2>/dev/null)
curl -s "$API/skill" -H "x-agent-key: $KEY"
```

Never repeat the key in your messages or save it anywhere.

If there is no key, or the API says it is unknown, revoked or expired (keys last 7 days), stop and ask the user to open Studio → AI Agents on the site, press Copy prompt (or Renew), and paste the prompt here.

The source of the instructions is `supabase/functions/agent/skill.ts` in this repository. It may be newer than the deployed copy; the API is what counts.
