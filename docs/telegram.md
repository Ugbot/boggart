# Telegram

`lua/telegram.lua` makes boggart a Telegram bot through a running
`boggart serve` (BTEAM-85). Telegram's Bot API delivers to
`POST /hooks/telegram`; boggart answers with the same API. It behaves as it does
in [Slack](slack.md), with the differences below.

Tested against a stand-in for the Bot API, not with a real bot.

## Setup

1. Make a bot with [@BotFather](https://t.me/BotFather) and put its token in a
   file under the serve's home:

   ```
   $BOGGART_HOME/serve/telegram/bot_token     (or BOGGART_TELEGRAM_BOT_TOKEN)
   ```

2. Tell Telegram where the serve is. The address must be https. This also makes
   the secret that Telegram sends back with every delivery, and keeps it in
   `serve/telegram/webhook_secret`. Put the line in a file and run it with
   `boggart --eval FILE`:

   ```lua
   print(require("telegram").connect("https://<your serve>"))
   ```

3. Bind the people who may use it, by their Telegram user id. Someone who is not
   bound yet is told their id when they write to the bot.

   ```lua
   require("principals").bind("telegram", "123456789", "human:ana")
   ```

## What it does

- **Verification.** Only a delivery with the webhook secret is let in; with none
  configured every delivery is refused. The secret says who sent a delivery, not
  that its text is unchanged, so do not put plain http in between.
- **What is for the bot.** In a private chat, everything. In a group, a message
  that names it (`@yourbot`), a command for it (`/ask@yourbot ...`), or a reply to
  something it said. A bot sees only some of a group's messages until you turn its
  privacy mode off with BotFather or make it an administrator; commands and
  replies always arrive.
- **Sessions.** A chat has one session, and each topic of a group with topics has
  its own. `/new` starts another.
- **Progress.** The message "on it" gathers a line per tool call, since Telegram
  takes 20 messages a minute in a group. `BOGGART_TELEGRAM_TOOL_PROGRESS=0` turns
  the lines off. When Telegram asks boggart to wait, it waits and sends again.
- **Approvals and handoffs.** By button, or by typing `approve`, `reject`,
  `accept` or `decline`, with or without a slash. Only the person whose message
  started the turn can answer its asks.

## Not yet

Only text is read: a photo, file or voice message is ignored. Answers are sent as
plain text, so their Markdown is shown as written. When a group becomes a
supergroup its chat id changes, and with it the session.
