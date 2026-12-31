# DingTalk

`lua/dingtalk.lua` makes boggart a DingTalk robot through a running
`boggart serve` (BTEAM-85). DingTalk delivers what the robot is sent to
`POST /hooks/dingtalk`. It behaves as it does in [Slack](slack.md), with the
differences below.

Tested with deliveries signed the way DingTalk's documentation says, not with a
real robot.

## Setup

1. Make an internal app with a robot in DingTalk's developer console, set the
   robot to receive messages over HTTP, and give it the address
   `https://<your serve>/hooks/dingtalk`.
2. Put the app secret in a file under the serve's home:

   ```
   $BOGGART_HOME/serve/dingtalk/app_secret    (or BOGGART_DINGTALK_APP_SECRET)
   ```

3. Bind the people who may use it, as `<corp id>:<staff id>`. Someone who is not
   bound yet is told their id when they write to the robot.

   ```lua
   require("principals").bind("dingtalk", "ding0123:manager42", "human:ana")
   ```

## What it does

- **Verification.** Every delivery is checked against the app secret, and its
  timestamp must be within five minutes. The signature covers the time and not the
  text, so do not put plain http in between.
- **Sessions.** A conversation, private or a group, has one session. `/new` starts
  another. In a group DingTalk sends the robot only what mentions it.
- **Answers** go to the address that comes with each message, and only when it is
  DingTalk's own (`https://oapi.dingtalk.com/`). It stops working after a while. If
  a turn takes longer than that, its answer cannot be posted; it is in the session.
- **Progress.** "On it" and the answer. There is no line per tool call, since a
  robot may send 20 messages a minute.
- **Approvals and handoffs.** By typing `approve`, `reject`, `accept` or `decline`.
  There are no buttons: DingTalk does not send a press back to this kind of robot.

## Not yet

Only text is read.
