# Stingray for Pi

The adapter is off by default. It checks for an empty commitment, a promised step left undone, and replies in a language other than Traditional Chinese (Taiwan). It does not judge whether a background watch exists. It never interprets a missing job list as proof that a job was not started.

## Opt in

Obtain a TypeSafe API key from https://typesafe.ai/ . Store the `TYPESAFE_API_KEY` token alone on one line in `~/.config/typesafe/api_key`, owned by your account, mode `0600`. This adapter does not read the environment variable, Claude settings, or project settings. Without a usable key the original answer stands; an eligible check shows `Stingray: Jev unavailable` once until recovery in an interactive session.

Enabling the extension sends redacted final assistant prose (at most 2,400 UTF-8 bytes), generic tool counts and a fixed language target to TypeSafe over HTTPS for paid `jev-1.16.0` classification. The request does not include the raw user prompt, tool arguments or results. Prose may still quote private information or describe work. Processing may occur in the US; retention has not been established. A nudge may also incur a further Pi provider request. Do not enable it for conversations that cannot leave your machine.

To opt in for the current account, create a private `~/.pi/agent/extensions/stingray/` directory. Copy the repository's `questions.json` and `plugin-pi/` directory into it, preserving the layout. Changing the question file invalidates its pinned digest. Create `index.js` alongside `questions.json` with:

```js
import stingray from './plugin-pi/stingray.mjs';
export default pi => stingray(pi, { enabled: true });
```

Use `/reload` or start a new session. To turn it off, move the directory outside Pi's extension search path and reload. Setting `STINGRAY` in a shell does not turn this adapter on.

## Behavior

The adapter judges at `turn_end` while an abort signal is available. Only `agent_before_settle` can add the fixed advisory message, and only once for the same final assistant entry. A pending input, previous continuation, observed child, coordination tool, error or approval/wait notice suppresses the nudge. These checks are conservative, not a complete inventory of external jobs. A decision is not permission to act. The adapter stores no conversation logs.
