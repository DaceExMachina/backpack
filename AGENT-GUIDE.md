# Running coding agents in a Backpack session

Backpack ends the session and sleeps the Mac when it gets too hot or the battery runs low. An agent that knows this can slow down before that happens. When the Mac sleeps, it stops mid-task.

Copy the section below into your agent's instructions file (`CLAUDE.md`, `AGENTS.md`, or similar).

---

## Backpack sessions

The user may run this Mac with the lid closed in a bag, through Backpack. Backpack puts the Mac to sleep, interrupting whatever is running, when:
- the heat reaches `critical`, or stays at `serious` for 3 minutes
- the battery is at 10% or below and not charging

It only sleeps the Mac when the lid is shut and no external display is connected. With the lid open or a monitor plugged in, a session ending interrupts nothing, but easing off at high heat is still sensible.

**Checking the state**
- Session running: `pmset -g | grep SleepDisabled` shows `1`.
- Heat: `grep thermal ~/Library/Logs/backpack.log | tail -1` shows the latest level: `nominal`, `fair`, `serious` or `critical`.
- Battery: `pmset -g batt`.

**What to do during a session**
- Check the heat before starting heavy work (builds, test suites, installs).
- At `serious`, start no new heavy work and stop any you can stop safely. Wait for `fair` or `nominal` before going on.
- Below 20% battery and not charging, finish the current step and stop heavy work.
- Commit or save progress often, so a sudden sleep loses little.
