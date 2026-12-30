# Talk: speak, and hear the answer

Studio's chat can be spoken. You say something and pause, it is sent, and the
reply is read aloud. In a book, what you agreed on is then put forward as
proposals for you to accept.

It is off until you turn it on, and it is never remembered: the next window
starts with it off.

It needs a Studio built with voice (`-DBOGGART_VOICE=ON`) and a whisper model
(`/voice download`). Without them there is no Talk button, and `/voice talk`
says what is missing.

## Using it

Click **Talk** under the composer, or Tools, Talk, or type
`/voice talk`. Click it again to end.

While it is on:

- **What you say is typed at the caret** as you say it, the way dictation does
  it. When you pause for a little over a second it is sent, exactly as Enter
  would send it.
- **The reply is read aloud** as it is written, whatever the Read aloud setting
  says, and that setting is not changed. The voice, engine and speed are the
  ones in Settings (`/speak`).
- **A key, a click or speaking stops the reading at once.** Any key and any
  click in the window count, except Shift, Ctrl and the like by themselves. The
  reply is still written in full in the chat.
- **What you type waits for Enter.** You can mix the two. A message with typed
  words in it, or a dictated one you have edited, is never sent by itself, and
  the button says "Enter sends".
- **You can speak while a reply is being written.** What you say waits in the
  composer and goes when the reply is finished. To stop the reply itself, use
  Stop, as always.

Nothing else about the chat changes. Two things are never done by voice:

- An approval. Saying "yes" while a tool waits to be allowed only puts "yes" in
  the composer.
- A command. A sentence that starts with `/` or `!` is left in the composer and
  not sent.

If the agent stops to ask you to choose, what you say after the question
appears is your answer to it.

The length of the pause is `BOGGART_VOICE_SILENCE_MS` (1200 by default). The
microphone and the language are the ones dictation uses (`/voice device`,
`/voice language`). Talk always listens to a microphone, also when dictation is
set to the system's sound.

## The microphone

The microphone stays open while Talk is on, also while a reply is read, because
that is how speaking can stop the reading. Anything it hears that sounds like
speech is sent as if you had typed it, so somebody else in the room can talk to
the agent too. The usual approvals still stand between a message and anything it
would do.

It is closed when the window is not in front, and opened again when it is. It
is closed for good when you end the talk, close the chat or start another one.

Audio is turned into text on this machine and is not kept.

**Loudspeakers and headphones.** Through loudspeakers the microphone hears the
reply being read. Boggart lays what it heard along the text it is reading, and
only words that do not fit are taken for yours (`lua/talk.lua`). Because the
recogniser mishears, it takes three words of your own to stop a reading, or one
that means it: stop, wait, no, yes, okay, sorry. With headphones the same rule
holds. A key always works. Those single words are English; in another language,
use three words or a key. In languages written without spaces, use a key.

## What was agreed, in a book

When the open project is a book (it has `.boggart/story.json`), ending the talk
does two more things:

1. The conversation is written to `.boggart/story/talk/T1.md` in the book, and
   T2 for the next one.
2. One model call (more for a very long talk) reads it and lists what you
   decided: a new person, place or thing, a fact, a line of the plot still to
   be written, or how the book is to be told.

These become proposals in the group `talk-T1`, like every other suggestion the
model makes. **Nothing is canon until you accept it**, in Story, Proposals, or
with `/story proposal accept group=talk-T1`.

An item is only put forward when it quotes your own words exactly, and code
checks that. So an idea the agent had, and you did not take up, is left out.
Prompts that an automation or another program sent into the chat do not count
as your words either. Each proposal shows the line of the talk it came from.

`/voice keep` does the same without ending the talk. It also tries again after a
model call that failed. Only what was said since the last time is read.

If you quit Studio while Talk is on, nothing is put forward. The conversation is
still in the chat.

## Not built

- Talk in the terminal. Dictation (Ctrl-V) and `/speak` both work there, each by
  itself.
- Cancelling the loudspeaker out of the microphone's sound. The comparison above
  works on text, so it takes the recogniser about half a second to a second to
  notice that you are speaking.
