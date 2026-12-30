<p align="center"><img src="Assets/icon.png" width="128" alt="Quota Bar icon"></p>

# Quota Bar

A small Mac bar that shows what is left of each AI subscription you pay for. One ring per service. Hover a ring to see what you used, what remains, the price and the reset date.

![Quota Bar with seven rings and the details for Claude. The numbers are examples.](Assets/quota-bar.png)

Claude, ChatGPT, Higgsfield, Polar, ElevenLabs, Midjourney and Magnific are built in. Switch off the ones you do not have. For anything else, tell Claude or ChatGPT what you pay for and it adds it for you.

Made with ❤️ by [Kyle Kesterson](https://www.demystified.ai). MIT licensed: use it, change it, make your own.

Want to learn how to build apps like this, or AI agents? Join the [Demystified AI Build Lab](https://www.skool.com/demystified-ai-build-room-5414) on Skool. Free live builds every week.

## Set it up with your AI chat

Paste this into Claude Code or Codex on your Mac, with your own list:

```text
Set up Quota Bar on this Mac: https://github.com/freakngenius/quota-bar
I pay for: Claude, ChatGPT, Cursor, Suno.
Follow skills/quota-bar/SKILL.md in that repo. Run what you can, and give me numbered steps for the rest.
```

It installs the app, switches off the services you did not name, and adds the others. You do the sign-ins and paste any keys into the app. Never paste a key into a chat.

A web chat cannot run commands on your Mac. It gives you a short definition instead, and you paste that into **Settings > Add a subscription**.

## Install it yourself

You need macOS 14 or later and Swift 6, which comes with Xcode 16 or its Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/freakngenius/quota-bar.git
cd quota-bar
./install.sh
```

The script builds the app and puts it in /Applications. Settings opens on the first start. To start the app at login, add it in System Settings > General > Login Items.

## Connect the built-in services

| Service | How it is read | What you do |
| --- | --- | --- |
| Claude | Claude Code's own usage command, every 5 minutes | Install [Claude Code](https://code.claude.com/docs) and run `claude auth login` |
| ChatGPT | Codex's own limits, every 5 minutes. It covers Codex, not regular chat messages | Install [Codex](https://developers.openai.com/codex) and run `codex login` |
| Higgsfield | Its connector, every 5 minutes | Settings > Higgsfield > **Connect** |
| Polar | Its billing page, once a day by a Polar task | Settings > Polar > **Connect** |
| ElevenLabs | Its API, every 5 minutes | Create a key with only User read access and paste it into Settings |
| Midjourney | Hours you type, or a daily check | See the warning below |
| Magnific | Tokens you type, or a daily check. It covers accounts on magnific.ai, not magnific.com | Type your plan's tokens, because the page shows only what is left. See the warning below |

**Polar checks cost Polar credits.** The first one measured cost 16.7 credits.

**Midjourney's terms ban automated tools, and Magnific's limit them.** A daily check could get your account blocked. It is off until you turn it on.

## Use it

- **Hover** a ring for the details.
- **Double-click** a ring to open its app or website.
- **Drag** the bar anywhere.
- **Shift-click** the bar to pin it to its spot on one desktop. Shift-click again to release it.
- **Right-click** the bar for Refresh, Settings and Quit.
- Settings has the direction, the order, and a switch for each service.

A ring turns amber under 25% and red under 10%. A gray ring means there is no current number, and the hover text says why.

## Add a subscription

A definition is a small JSON file. It names one of three sources:

| Source | When to use it |
| --- | --- |
| `api` | The service's official API has an address that returns your balance |
| `page` | There is no such address, and you have the [Polar](https://polarbrowser.com) browser. Polar reads the page once a day |
| `report` | A daily task in Claude or ChatGPT reads the page, or you paste the numbers yourself |

The fields are in [SKILL.md](skills/quota-bar/SKILL.md#definition), and there are three examples in [examples](examples). The OpenRouter example follows its official documentation. None of the three has been tested with a real account.

For a daily check in another app, Settings has **Copy for Claude**, **Copy for ChatGPT** and **Copy for Polar**. Paste the text into that app and it creates the daily task. If the task runs on your Mac it saves the numbers itself. If not, it shows you one line to paste into Settings.

## Commands

```bash
QB="/Applications/Quota Bar.app/Contents/MacOS/QuotaBar"
"$QB" list
"$QB" off midjourney
"$QB" add examples/openrouter.json
"$QB" status
"$QB" help
```

## Privacy

- The app talks only to the services you connect. It has no server of its own and collects nothing about you.
- Keys and sign-ins are kept in the Mac Keychain. Each added key works only for the host in its definition, and the app follows no redirects.
- The app does not read browser cookies or other apps' login tokens.
- A definition cannot run commands.

## Limits

- Claude and ChatGPT report percentages, not tokens.
- Prices for Claude and ChatGPT are US list prices for your plan. You can type your own.
- After a restart, a pinned bar appears on the desktop you are on, because macOS has no way to name a desktop.
- If you build it without an Apple signing certificate, macOS may ask for Keychain access again after each new build.
- Services change their pages and answers without notice, so a reader can stop working.

## Build and test

```bash
swift test
scripts/build-app.sh
```

The code is Swift with no dependencies. `Sources/QuotaCore` has the readers and rules, and `Sources/QuotaBar` has the windows.

## License

MIT. See [LICENSE](LICENSE). The license covers the code and the Quota Bar icon. Service names and logos belong to their owners. Quota Bar is not affiliated with any of them.
