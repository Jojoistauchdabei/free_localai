# Phone agent

The phone agent uses other Android apps for you. It reads the screen through an
accessibility service, asks a model for one step, carries it out and repeats
until the task is done. Open it with the hand icon in the chat or under
**Settings → Phone agent**.

Android only. Store builds (`PRIVATELM_STORE=true`) leave it out.

## Set up

1. Load a model in **Models**. *Private Agent 1.5B* (986 MB) was trained for
   this and works offline. A cloud model can be chosen in the agent's settings;
   the text on your screen is then sent to that provider at every step.
2. Turn on **PrivateLM phone agent** in the accessibility settings. If Android
   blocks the switch, open the app info and choose "Allow restricted settings".
3. Type or speak a task.

A small control stays on top of other apps with Pause, Stop and questions.
Opening PrivateLM during a task pauses it.

## What to expect

The authors of the 1.5B model measured 68 % correct action types and 32 %
correct targets on 600 unseen steps. Expect mistakes, and watch it. Do not use
it for payments or anything you cannot undo.

By default the agent asks before buttons such as Send, Pay or Delete, before
buttons without a name, and before Enter outside of search fields. This is a
word list in English and German, not a guarantee. "Ask before every step" is
the safe choice. Password fields are never read or filled, also while the
password is shown.

The screen is read again right before each tap. If the chosen button is gone,
the step counts as failed instead of hitting whatever is there now.

Apps are found by the name on the phone and by their English name, so "Clock"
also opens "Uhr".

## Features

| Feature | Notes |
| --- | --- |
| Remembered tasks | After a task you can save its steps. The same wording then runs them without the model. |
| Telegram | Your own bot, paired with the code shown in the app. `/status`, `/screenshot`, `/stop`, `/allow`, `/deny`. Works while PrivateLM is running. |
| Planner | To-dos, notes and reminders on the phone. Reminders need the "Alarms & reminders" permission to be on time. |
| Training data | Optional. JSON lines in `Android/data/<package>/files/traces`. They contain everything that was on screen. |

## Model format

`PhoneAgent.systemPrompt` and `PhoneScreen.describe` produce exactly the text
the model was trained with, described in the original project's
[FORMAT.md](https://github.com/orailnoor/private-agent-offline/blob/main/FORMAT.md).
Changing them makes the model worse.

## Origin

Design, prompt and screen format come from
[private-agent-offline](https://github.com/orailnoor/private-agent-offline)
(repository license Apache 2.0). The model is a modified
Qwen2.5-1.5B-Instruct under Apache 2.0.
