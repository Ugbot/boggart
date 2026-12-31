# Slack

`lua/slack.lua` puts boggart in a Slack workspace through a running
`boggart serve` (BTEAM-33). [Telegram](telegram.md) and [DingTalk](dingtalk.md)
do the same; what all three share is `lua/chatsurface.lua`. Slack's Events API delivers to
`POST /hooks/slack`; boggart answers through the Web API's
`chat.postMessage`.

## Setup

1. Create a Slack app with a bot user. Subscribe it to the `app_mention` and
   `message.channels` bot events (add `message.groups` / `message.im` for
   private channels and DMs), and give it the `chat:write` scope.
2. Point the Event Subscriptions request URL at
   `https://<your serve>/hooks/slack`. Slack sends no bearer token. The
   delivery is let in because it is signed (below). For the buttons, turn on
   Interactivity and point its request URL at the same address.
3. Put the app's signing secret and bot token in files under the serve's
   home. Files keep them off command lines and out of unit files:

   ```
   $BOGGART_HOME/serve/slack/signing_secret   (or BOGGART_SLACK_SIGNING_SECRET)
   $BOGGART_HOME/serve/slack/bot_token        (or BOGGART_SLACK_BOT_TOKEN)
   ```

4. Bind the people who may use it. A Slack user acts as the principal bound
   to `<team id>:<user id>` on the `slack` surface
   ([principals](team.md#principals)):

   ```lua
   require("principals").bind("slack", "T024BE7LD:U0G9QF9C6", "human:ana")
   ```

## What it does

- **Verification.** Every delivery is checked against the signing secret
  (`v0=` HMAC-SHA256 of `v0:<timestamp>:<body>`), and its timestamp must be
  within five minutes. With no secret configured, every delivery is refused.
  A redelivered event (same `event_id`) is acted on only once.
- **Bot identity.** The bot is the principal bound to its own Slack user.
  An unbound bot is bound to `agent:boggart` on first contact, so you can
  always look up who the bot is in the bindings table. To give it another
  identity, rebind it.
- **Summoning.** Mention the bot and it starts work in that Slack thread.
  Each thread gets its own session, which belongs to the bot's principal.
  The prompt says which principal asked, and it is queued like any other
  serve job. Replies in a thread the bot was summoned into continue the
  same session without another mention. Chatter it was not summoned into,
  and its own posts, are ignored.
- **Unknown people.** A message from an unbound Slack user runs nothing. The
  thread is told how to get bound. Anyone in a workspace can type at a bot,
  so unknown users are never run as the serve's owner.
- **Progress.** The thread hears "on it" when the turn starts, a line per
  tool call naming the tool and what it works on (secrets redacted; at most
  15 a turn, then one "more" line; `BOGGART_SLACK_TOOL_PROGRESS=0` turns
  these lines off), then the answer (or the failure) when the turn ends. A
  handoff created on the thread's session is posted in the thread.
- **Approvals.** A Slack turn parks its gated calls instead of leaving them
  to the serve's headless policy, and asks in the thread with the tool, its
  argument, the reason and the request id, and Approve / Reject buttons.
  A button press, `approve [<id>]` or `reject [<id>] [reason]` (or `deny`)
  answers it. Only the person whose
  message started the turn can answer, since anyone in the channel can type
  in the thread, and a button press is held to the same rule. The id can be
  left out when one call is waiting. Once an ask is answered (anywhere),
  its buttons are taken off the message. An ask
  answered elsewhere (the serve's approval inbox) is closed in the thread,
  and one nobody answers expires on the serve's park deadline
  (`BOGGART_SERVE_PARK_TIMEOUT`).
- **Handoff accept.** The offer in the thread has an Accept button. It, or
  `accept [<id>] [note]`, and `decline [<id>] <reason>` answer a handoff
  ([handoff](team.md)) as the sender's principal. As everywhere else, only
  the addressee can take it.
- **Buttons.** Clicks arrive as signed interactivity deliveries (a form
  body, `payload=<json>`) on `/hooks/slack`, checked like any delivery. The
  clicker is the principal bound to their Slack user; an unbound clicker is
  refused.

## Not yet

Declining a
handoff takes a reason, so it is typed; there is no Decline button.
