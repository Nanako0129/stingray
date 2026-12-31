# stingray-toast

An optional companion to stingray for Claude Code. It shows a toast when stingray sends a turn back, with the reason, and when stingray could not judge a turn, such as after a rejected API key or a timeout.

Without it nothing is lost: stingray reports the same problems as a line in the session. With it they appear as a toast instead, once per session and cause.

```bash
claude plugin marketplace add Nanako0129/stingray
claude plugin install stingray-toast@stingray
```

It needs a Claude Code build that loads function hooks (written and tested on 2.1.358). It changes nothing about what stingray decides, sends nothing, and does nothing while every `STINGRAY` switch is off. While a turn ends it keeps one small file, `toast-<session>`, in stingray's state directory, and removes it afterwards.

Tests: `claude plugin test plugin-toast`
