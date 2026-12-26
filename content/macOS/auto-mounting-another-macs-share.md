---
title: "Auto-mounting my other Mac's share whenever it's on the network"
tags:
  - macos
  - smb
  - launchd
  - automation
created: 2026-12-26
updated:
status: draft
---
## Why I wanted this

I work across two Macs: a MacBook Pro and a MacBook Air. Continuity already makes them feel like one machine for the clipboard, Handoff and AirDrop, but files are another story. Whenever I wanted something from the Air, I'd open Finder, find the Air under **Network**, connect, and then remember the path.

What I wanted was simple: **when the Air is around, its home folder should just be there**, at a fixed path I can `cd` into, from the terminal or from tools that don't know Finder exists.

Script and LaunchAgent: [gist.github.com/chankruze/65fab17d1f24084fd548b49db2716c9a](https://gist.github.com/chankruze/65fab17d1f24084fd548b49db2716c9a)

---
## What "when Continuity is available" really means

My first idea was to hook into Continuity itself. It turns out macOS doesn't publish a "Continuity is available" event a script can listen to. But Continuity works when both Macs are signed in to the same Apple ID and can see each other on the local network. That last part *is* something a script can check: the other Mac announces its file share over **Bonjour**.

```
$ dns-sd -B _smb._tcp local.
Timestamp     A/R  Flags  if Domain   Service Type   Instance Name
12:35:14.154  Add      2  11 local.   _smb._tcp.     Chandan’s MacBook Air (2)
```

So the rule becomes: **if the Air's SMB service is visible on Bonjour, mount it.**

---
## The interesting part: no password needed

Before writing anything, I looked at how Finder had mounted the share:

```
$ mount | grep smbfs
//com.apple.idms.appleid.prd.<…>@Chandan%E2%80%99s%20MacBook%20Air%20%282%29._smb._tcp.local/chankruze
  on /Volumes/chankruze (smbfs, nodev, nosuid, mounted by chankruze)
```

The user part is `com.apple.idms.appleid…`. That's **Apple ID authentication**: because both Macs use the same Apple ID, macOS signs in to the share for me. Nothing in the Keychain, no password anywhere.

That shaped the whole design:

| Option | Problem |
|---|---|
| `autofs` (`/etc/auto_master`) | Needs root, and wants credentials in the map or Keychain; doesn't do Apple ID auth |
| `mount_smbfs` to a custom path | Same credentials problem |
| **Mount through NetFS, like Finder does** | Gets Apple ID auth for free ✅ |

From a script, "mount like Finder" means AppleScript:

```sh
osascript -e 'mount volume "smb://Chandan%E2%80%99s%20MacBook%20Air%20%282%29._smb._tcp.local/chankruze"'
```

Using the **Bonjour service name** in the URL, not an IP address or hostname, is what lets macOS match it to the Apple ID identity. It also keeps working when DHCP gives the Air a new IP.

---
## How it fits together

```
 network changes / every 60 s
            │
            ▼
   LaunchAgent (launchd)
            │
            ▼
   automount-smb.sh
     ├─ already mounted?  ──yes──▶ refresh ~/MacBookAir symlink, exit
     ├─ Bonjour: is the service visible? ──no──▶ exit quietly
     ├─ osascript "mount volume smb://…"   (falls back to `open smb://…`)
     └─ point ~/MacBookAir ▶ /Volumes/<share>
```

### The script

The full script is in the [gist](https://gist.github.com/chankruze/65fab17d1f24084fd548b49db2716c9a). The important pieces:

**Configuration** is three lines:

```sh
SERVICE="My Other Mac"     # Bonjour SMB instance name, exactly as dns-sd shows it
SHARE="username"           # share name (usually your username for the home folder)
LINK="$HOME/OtherMac"      # stable symlink to the mount point
```

**Is it already mounted?** Look for the share in `mount` output. The service name is percent-encoded there (`’` becomes `%E2%80%99`, `(` becomes `%28`), so the script encodes it the same way before matching:

```sh
ENC_SERVICE=$(python3 -Ic 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "$SERVICE")
```

**Is the other Mac around?** Resolve the Bonjour service, and give up after 2 seconds:

```sh
out=$( { dns-sd -L "$SERVICE" _smb._tcp local. & p=$!; sleep 2; kill $p; } 2>/dev/null )
[[ "$out" == *"can be reached"* ]] || exit 0
```

`dns-sd` never exits on its own, which is why it's backgrounded and killed.

**Mount it**, and fall back to Finder if AppleScript refuses:

```sh
if ! err=$(osascript -e "mount volume \"$URL\"" 2>&1 >/dev/null); then
  log "osascript mount failed ($err); falling back to Finder"
  open "$URL"
fi
```

**Keep a stable path.** macOS mounts the share at `/Volumes/<share>`, but if that name is taken you get `/Volumes/<share>-1`. The script updates a symlink (`~/MacBookAir` for me) to wherever it actually landed.

### The LaunchAgent

```xml
<key>RunAtLoad</key><true/>
<key>StartInterval</key><integer>60</integer>
<key>WatchPaths</key>
<array><string>/Library/Preferences/SystemConfiguration</string></array>
<key>ThrottleInterval</key><integer>10</integer>
```

- `WatchPaths` on `/Library/Preferences/SystemConfiguration` fires when the network configuration changes, such as joining Wi-Fi or waking from sleep.
- `StartInterval` of 60 s catches the case where *my* network didn't change but the Air just woke up.
- `ThrottleInterval` stops a burst of network changes from launching the script ten times in a row.

When the Air isn't around, each run is one Bonjour lookup and an exit, so the cost is negligible.

---
## Things that went wrong along the way

**1. `nc` said "Operation not permitted".** My first reachability check was `nc -z host 445`. It failed instantly, even though the Air was online and mounted:

```
nc: connectx to 192.168.x.x port 445 (tcp) failed: Operation not permitted
```

That isn't the network refusing. It's macOS's **Local Network privacy** (or a sandbox around the process) blocking the socket. Bonjour lookups go through `mDNSResponder`, a system service, so `dns-sd` isn't affected. Neither is the SMB mount, because the kernel and NetFS make that connection, not my process.

**2. zsh treats `(` as a glob.** URL-encoding with `${url//(/%28}` fails in zsh with `bad pattern: (`. The parentheses need escaping: `${url//\(/%28}`. Switching to Python's `urllib.parse.quote` removed the problem entirely.

**3. `osascript mount volume` returned error -5014.** From my (restricted) terminal session, both the Bonjour URL and the plain hostname URL failed with `-5014`, while `open smb://…` mounted fine with Apple ID auth. I believe this is specific to the context the command ran in, and that it works under launchd. Either way, the script now falls back to `open`, which mounts reliably. The only downside is that it opens a Finder window.

**4. `launchctl bootstrap` failed with "Input/output error"** from the same restricted session. Running it from a normal Terminal is what you want anyway.

---
## Install

```sh
# 1. find your other Mac's service name
dns-sd -B _smb._tcp local.        # Ctrl-C after a second

# 2. install the script and set SERVICE / SHARE / LINK at the top
mkdir -p ~/.local/bin
curl -fsSL https://gist.githubusercontent.com/chankruze/65fab17d1f24084fd548b49db2716c9a/raw/automount-smb.sh \
  -o ~/.local/bin/automount-smb.sh
chmod +x ~/.local/bin/automount-smb.sh

# 3. install the LaunchAgent (replace YOUR_USER inside it)
curl -fsSL https://gist.githubusercontent.com/chankruze/65fab17d1f24084fd548b49db2716c9a/raw/in.geekofia.automount-smb.plist \
  -o ~/Library/LaunchAgents/in.geekofia.automount-smb.plist

# 4. load it
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/in.geekofia.automount-smb.plist

# logs
tail -f ~/Library/Logs/automount-smb.log
```

To turn it off:

```sh
launchctl bootout gui/$(id -u)/in.geekofia.automount-smb
```

The other Mac needs **System Settings → General → Sharing → File Sharing** turned on. Both Macs need to be signed in to the same Apple ID for the password-free part.

---
## Result

```
$ ls ~/MacBookAir
Desktop  Documents  Downloads  Library  Movies  Music  Pictures  Public
```

When the Air is on the network, its home folder is at `~/MacBookAir`. When it isn't, nothing happens: no error dialogs, no stuck mounts.
