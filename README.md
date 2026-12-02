<p align="center">
  <img src="docs/hero.png" width="860" alt="yoko in the mac menu bar">
</p>

<p align="center">
  <img src="docs/icon.png" width="96" alt="yoko icon">
</p>

<h1 align="center">yoko</h1>

<p align="center">
  a tiny bag that lives in your mac menu bar and feels your <a href="https://fomo.family">fomo</a> bags.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-13%2B-111?style=flat-square&logo=apple" alt="macOS 13+">
  <img src="https://img.shields.io/badge/Swift-one%20file-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift, one file">
  <img src="https://img.shields.io/badge/read--only-no%20trading%20code-6FC3FF?style=flat-square" alt="read-only">
  <img src="https://img.shields.io/badge/license-MIT-555?style=flat-square" alt="MIT">
</p>

<p align="center">
  <img src="docs/demo.gif" width="760" alt="yoko demo">
</p>

## what she does

- lives in your menu bar and reacts to how your positions moved in the last 15 minutes
- click her for a compact strip: your total, 24h change and your coins
- tap a coin for a small card: value, pnl, what you put in, a button to open it on fomo
- pings you when your bags move more than 12% up or down
- shows your Hyperliquid perps from fomo too
- her eyes follow your cursor, and she squishes when you press her

## moods

<p align="center">
  <img src="docs/moods.png" width="860" alt="calm, happy, joy, moon, tense, sad, panic">
</p>

blue when you're up, raspberry when you're down, black and white when nothing happens.

## pings

<p align="center">
  <img src="docs/alerts.png" width="520" alt="bags up and bags down alerts">
</p>

## install

> **heads up:** yoko is my personal side project, not made by fomo. it's read-only and never trades, but it does use your fomo login. read `main.swift` before you build, and use it at your own risk.

you need macOS 13 or newer, Apple's command line tools and a fomo account. no account yet? [get one with my link](https://fomo.family/r/syanovee)

the safest way is your own fork:

1. hit **Fork** at the top of this page. now you have your own copy that only you control, I can't change it
2. read `main.swift` in your fork (or paste it into Claude or ChatGPT and ask if it's safe)
3. build from your fork:

```bash
xcode-select --install        # once, skip if you already have it
git clone https://github.com/<your-github-name>/yoko
cd yoko
bash install.sh
```

my updates never reach your fork unless you sync them yourself, so you only run code you've read.

`install.sh` builds yoko from `main.swift` on your own mac, puts the app into `~/.yoko` and makes it start when you log in. nothing is downloaded, there is no prebuilt binary in this repo.

first launch:

1. enter your fomo username (the name from `fomo.family/profile/<username>`)
2. right-click the bag > **Log in** and log in to fomo once, same as on the site

right-click the bag any time for: open fomo, log in, change username, log out, quit.

## uninstall

```bash
bash uninstall.sh
```

removes the app, the autostart, its settings and its saved fomo session.

## how it works, and what it can't do

yoko opens fomo.family in a hidden web view on your mac, the same way your browser does. you log in there once. then yoko reads the numbers the site itself loads for your profile and draws them in the menu bar.

- **read-only.** there is no trading, transfer, wallet or key code anywhere in it
- **your login stays on your mac.** it lives in the app's own web storage, like a browser tab, and yoko never sends it anywhere
- **no server, no analytics, no tracking.** besides the fomo page itself, yoko only talks to coin image hosts and `api.hyperliquid.xyz` (public Hyperliquid data for your perps)
- **one file.** all the code is in `main.swift`, read it before you build

not sure? paste this repo into Claude or ChatGPT and ask if it's safe.

## stay safe

- the only official yoko is this repo: `github.com/syanovee/yoko`
- there is no app to download, no .dmg, no token, no airdrop. anyone offering one is not me
- I will never DM you a "fixed version", a link to sign, or ask for your seed phrase or keys
- always build from source with `install.sh`, and read the diff before you pull updates

## notes

- unofficial, not affiliated with fomo. if fomo changes its site, yoko may need a fix
- made by [sya](https://x.com/syanovee)

## license

MIT
