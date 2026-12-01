# security

yoko is read-only. it has no trading, transfer, wallet or key code, no server and no analytics.

what it does touch on your mac:

- `~/.yoko`: the built app, a log file and a cache of coin pictures
- `~/Library/LaunchAgents/com.syanovee.yoko.plist`: starts yoko when you log in
- the app's own web storage (`com.syanovee.yoko`): your fomo login, same as a browser tab
- its settings (`defaults read com.syanovee.yoko`): your fomo username and alert state

network:

- the hidden page can only open `fomo.family`, anything else is blocked
- the bar only accepts data from `fomo.family` pages
- coin pictures load over https only
- perps prices come from the public `api.hyperliquid.xyz` endpoint

`bash uninstall.sh` removes all of the above.

## reporting a problem

found something unsafe? please don't open a public issue. use **Security > Report a vulnerability** on this repo, or DM [@syanovee](https://x.com/syanovee) on X.
