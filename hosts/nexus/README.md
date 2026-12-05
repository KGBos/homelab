# Nexus host files

## Storage dropout watcher

Watches external volumes on Nexus for disconnects, remaps, I/O hangs and
related events, and posts signed webhooks. It runs from a copy installed by
[uv](https://docs.astral.sh/uv/) from a commit of this repository, never from a
git checkout.

| Item | Value |
| --- | --- |
| Source | [`storage-dropout-watch/`](storage-dropout-watch/) |
| LaunchAgent | `~/Library/LaunchAgents/com.leon.storage-dropout-watch.plist`, rendered from [`com.leon.storage-dropout-watch.plist.template`](com.leon.storage-dropout-watch.plist.template) |
| Installed copy | `~/.local/share/uv/tools/storage-dropout-watch/` |
| Python | uv-managed 3.13.18 |
| State | `~/.state/storage-dropout-watch/` |
| Webhook secret | `webhook.secret` in the state directory (mode `0600`, untracked) |
| launchd logs | `~/Library/Logs/storage-dropout-watch/` (keep on the internal disk) |

### Install

On Nexus, with `C` set to the full SHA of a commit on `master`:

```bash
C=<commit>
uv tool install --force --reinstall --managed-python --python 3.13.18 \
  "git+https://github.com/KGBos/homelab@$C#subdirectory=hosts/nexus/storage-dropout-watch"
```

Then render and load the LaunchAgent. The first run saves the plist in use
before it as `.pre-install`; later runs never overwrite that copy. The webhook
URL is taken from the current plist without printing it:

```bash
L=com.leon.storage-dropout-watch
P=~/Library/LaunchAgents/$L.plist
[ -e "$P.pre-install" ] || cp -p "$P" "$P.pre-install"
URL=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$P" | awk 'f{print $1; exit} $1=="--webhook-url"{f=1}')
T=$(mktemp)
curl -fsSL "https://raw.githubusercontent.com/KGBos/homelab/$C/hosts/nexus/$L.plist.template" -o "$T" \
  && [ -n "$URL" ] \
  && sed -e "s|__HOME__|$HOME|g" -e "s|__OPENBOT_WEBHOOK_URL__|${URL//&/\\&amp;}|" "$T" > "$P" \
  && plutil -lint "$P" \
  && { launchctl bootout "gui/$(id -u)/$L"; sleep 2; launchctl bootstrap "gui/$(id -u)" "$P"; }
rm -f "$T"
```

Check that `latest.json` in the state directory keeps updating and that
`launchd.err.log` has no new errors. The interpreter is new to macOS, so also
check that it can still read the external volumes (a privacy permission may be
needed).

### Heartbeat

About once a minute, after a complete poll, the watcher requests the Uptime Kuma
push URL in `heartbeat.url` in the state directory (mode `0600`, holds a token).
Kuma pages through ntfy after 3 minutes of silence. After `scripts/seed-kuma`
has created the monitor, install the file from a machine that reaches both
hosts, without printing the token (no restart needed):

```bash
ssh core '. /srv/homelab/site/site.env && sudo sqlite3 /srv/homelab/appdata/uptime-kuma/kuma.db \
  "SELECT '\''https://uptime-kuma.$HL_TAILNET_DNS/api/push/'\'' || push_token FROM monitor WHERE name = '\''Nexus storage watcher'\''"' \
  | ssh nexus 'umask 077; cat > ~/.state/storage-dropout-watch/heartbeat.url'
```

### Which commit is installed

```bash
cat ~/.local/share/uv/tools/storage-dropout-watch/lib/python3.13/site-packages/storage_dropout_watch-*.dist-info/direct_url.json
```

`commit_id` in the output is the running source (after a restart).

### Upgrade

Note the installed commit, run the `uv tool install` command above with the new
`C`, then restart:

```bash
launchctl kickstart -k "gui/$(id -u)/com.leon.storage-dropout-watch"
```

If the plist template changed, run the render-and-load block instead.

### Roll back

To an earlier installed commit: run the upgrade with that commit.

To the LaunchAgent saved before the first install:

```bash
L=com.leon.storage-dropout-watch
P=~/Library/LaunchAgents/$L.plist
cp -p "$P.pre-install" "$P"
launchctl bootout "gui/$(id -u)/$L"; sleep 2; launchctl bootstrap "gui/$(id -u)" "$P"
```

That saved plist runs the program Nexus used before, so leave that program in
place until the installed copy is accepted.

### Logs

Events are appended to `events.jsonl` in the state directory. Before it would
pass 50 MiB (`--rotate-bytes`), it is moved into `archive/` and gzipped. Nothing
is deleted. If compression fails, for example on a full disk, the closed
`.jsonl` stays in `archive/` and is retried at the next rotation. An oversized
file left by an older version is archived at the first new event, which pauses
polling while it compresses.

`events.md` is no longer written, because it repeated `events.jsonl`. Render
Markdown when needed:

```bash
B=~/.local/share/uv/tools/storage-dropout-watch/bin/python
S=~/.state/storage-dropout-watch
"$B" -I -m storage_dropout_watch --render-markdown "$S"/archive/events-*.jsonl.gz "$S/events.jsonl"
```

(Leave out the archive pattern while `archive/` has no `.gz` file.)

An existing `events.md` is left alone. To keep it compressed, once the new
version is running:

```bash
S=~/.state/storage-dropout-watch
mkdir -p "$S/archive" && gzip -c "$S/events.md" > "$S/archive/events-before-rotation.md.gz" \
  && gzip -t "$S/archive/events-before-rotation.md.gz" && rm "$S/events.md"
```
