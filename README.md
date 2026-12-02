# Backpack

A menu bar 🎒 that keeps the Mac awake with the lid closed for 1 or 2 hours, then hands sleep back.
It ends the session early and sleeps the Mac (if the lid is shut) when:
- macOS reports thermal state `critical`, or `serious` for 3 minutes straight
- the battery is at 10% or below and not charging

## Setup (once)
```
sudo install -m 440 sudoers /etc/sudoers.d/backpack && sudo visudo -c
./build
```
`./build` compiles, runs the self-check, and installs a login item.

If the app crashes mid-session, sleep stays disabled until it relaunches (it resets on launch),
or run `sudo pmset -a disablesleep 0`.
