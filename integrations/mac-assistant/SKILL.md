---
name: mac-assistant
description: Hand work to Mac Assistant, the agent that runs on the user's Mac, or tell the user something out loud. Use it for anything that needs the user's own Mac outside this project (apps, the browser they are signed in to, files elsewhere, calendar or mail through the UI, notifications, voice), for long jobs you do not need to wait for, and to leave a memory every agent can read.
---

# Mac Assistant

Mac Assistant is an agent that lives on the user's Mac. It has its own voice, a memory of the user, and a window of bubbles that show each task it works on. You reach it through the `mac-assistant` MCP server. No interface is involved.

## Tools

- `ask(prompt, from, title?, wait_seconds?)` starts a task and returns a task number. With `wait_seconds` it waits for the result. Write `prompt` as a complete instruction, because the task cannot see this conversation. Always pass `from` with your own name ("codex" or "claude") so the user sees who asked.
- `tasks()` lists tasks and what each is doing. `task_result(number)` and `task_wait(number, seconds)` read the outcome.
- `task_steer(number, instruction)` changes a task that is running or finished. It continues from the new instruction and keeps what it learned.
- `task_stop(number)` stops one.
- `notify(title?, body)` shows a notification. `speak(text)` says something aloud. Use these rarely.
- `remember(text, tags?)` and `recall(query?)` use the shared memory about the user. Never store secrets.

## How to use it well

- Prefer `ask` without waiting for long jobs, then carry on and check `task_result` later.
- Anything that changes something on the Mac needs the user's approval on the Mac. You cannot approve it. If a task is waiting for approval, say so and carry on.
- Do not use it for work inside the current repository that you can do yourself.
- Mac Assistant can ask you things in return, through its own `agent_ask` tool. That arrives as an ordinary prompt.
