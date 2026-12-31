# Web Push: a notification with the page closed

`boggart serve` can tell a browser that an approval or a question has waited
ten seconds without an answer, even when the page is closed. The notification
opens the inbox. It carries no decision and no way to make one.

It is standard Web Push (RFC 8030, 8291 and 8292), so any web client can use
it. The code is `lua/webpush.lua` and `src/lwebpush.c`; the tests are
`tests/webpush.lua` and `tests/c/webpush.c`.

**It is off until a browser subscribes.** Until then no key is made and nothing
is sent.

**Messages go through the browser vendor's push service**: Google's for Chrome,
Mozilla's for Firefox, Apple's for Safari, Microsoft's for Edge. The message is
encrypted, so the service cannot read it. It does see this machine's address,
which browser is told, and when. If that is not acceptable, do not subscribe a
browser; the notices on the desktop and in an open page go nowhere outside.

## What is sent

```json
{ "v": 1, "count": 2, "what": "approval", "open": "inbox" }
```

`count` is how many asks wait. `what` is `approval` or `answer`, and is left out
when both kinds wait. A test message is `{"v":1,"test":true}`. There is no
command, path, name, id or text from the conversation in it, and every message
has the same length.

- Each ask is announced once, and once more if it still waits after the serve
  has restarted. A later message replaces an earlier one that the
  browser has not collected (`Topic: boggart-inbox`).
- One browser gets a message every twenty seconds at most. Asks that come
  sooner are counted in the next one.
- What waits is looked up when the message is sent, and again before a retry.
  Once everything is answered, nothing more is sent. A notification that is
  already on a screen stays there.
- The push service keeps a message for a browser that is away for five minutes
  at most, and never past the ask's own deadline.
- 404 or 410 from the push service removes the subscription. 429, 5xx and a
  failed connection are tried again, four times in all, waiting for as long as
  `Retry-After` says up to two minutes. Any other answer is not retried.

## Routes

The caller needs the serve's own token or a `write` token
([serve-threads-api.md](serve-threads-api.md#transport-and-auth)). A `read`
token and a token bound to an agent get `403`.

| route | body | answer |
|---|---|---|
| `POST /push/key` | | `{key}`: the `applicationServerKey`, made on first use |
| `POST /push/subscriptions` | the browser's `PushSubscription`, as JSON, and `label?` | 201 `{id, label?, service, created, renewed}`; the same endpoint again renews it |
| `GET /push/subscriptions` | | `{subscriptions}`: the caller's own, with how the `last` message went |
| `POST /push/subscriptions/:id/test` | | 200 once the push service has taken a test message, 502 with the reason if it did not |
| `DELETE /push/subscriptions/:id` | | 200 `{deleted}` |

In the page:

```js
const { key } = await post('/push/key');
const reg = await navigator.serviceWorker.register('sw.js');
const sub = await reg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: key });
await post('/push/subscriptions', sub.toJSON());
```

and in the service worker, `push` shows a notification and `notificationclick`
opens the page's inbox. Do not put a token in the address it opens.

Browsers allow this only in a secure context: `https`, or `http://localhost`
and `http://127.0.0.1`. A page served over plain `http` from another machine
cannot subscribe. Forward the port (`ssh -L`) and open it on `localhost`.

## Who is told

A subscription belongs to the token that made it. Before every message the
serve asks again whether that token may still read the inbox, and sends nothing
if it may not or if it cannot tell.

- `boggart serve tokens rm <id>` ends what that token subscribed. While the
  person it belongs to is suspended, nothing is sent.
- The token a serve generates is new at every start, so what was subscribed
  with it ends when the serve stops. A page that is opened again renews its
  subscription. With a token kept in a file (`boggart service`) or a paired
  one, subscriptions outlive a restart.
- A subscription is told only about the inbox at the port where it was made.
- A token may have 8 subscriptions and a home 64. One that its page has not
  renewed for 90 days is dropped.

They are kept in `$BOGGART_HOME/serve/webpush.json` (0600). The key pair is in
the credential store with the others, under `webpush.vapid`.

## Where the serve will send

The endpoint is an address a client supplies, so it is held to more than an
ordinary request: `https` on the default port, a DNS name, and a public address
checked when the connection is made ([egress.md](egress.md)). Redirects are not
followed, a request ends after ten seconds, and only the status of the answer
is used. A refused address and a failed connection read the same to the client.

A machine that reaches the internet only through a proxy cannot send: the
address check would be checking the proxy.

`BOGGART_PUSH_CONTACT` (a `mailto:` or `https:` address) is what a push service
is told to contact about this sender; the default is the project's page.
`BOGGART_NOTIFY=off` is for the desktop's notices and does not affect this.
Windows builds have no Web Push.
