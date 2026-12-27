# Remote monitoring

See live readings, history, processes and warnings from other Macs on your local
network, in Explorer. Every Mac needs Mac Performance Monitor, and a user must be
logged in to it.

## Set it up

**On the Mac you want to see:**

1. Open **Settings > Sharing** and turn on **Share this Mac's performance data**.
2. Check **Allowed Addresses**. It starts with the networks this Mac is on. You
   can use single addresses or ranges instead.
3. Choose **Pair a Viewer** and copy the code. It works once, for ten minutes.
   Anyone who has the code can pair until it is used, so send it privately.

**On the Mac you are using:** open **Explorer**, choose **Add a Mac** and paste
the code. The first time, macOS asks about devices on your local network. Choose
**Allow**.

### A Mac without a screen

Connect over SSH as the user who is logged in to that Mac:

```sh
MPM="/Applications/Mac Performance Monitor.app/Contents/MacOS/mpm"
"$MPM" share on       # or: share on --allow 192.168.1.0/24
"$MPM" share pair     # prints a code
"$MPM" share status   # addresses, viewers, who is connected
"$MPM" share remove "Office MacBook"   # or the key in brackets from status
"$MPM" share off
```

The app must be running. `mpm` passes the request to it.

## Use it

- **One Mac.** Choose it under **Macs** in Explorer's sidebar. Its name stays above
  the charts.
- **Several Macs.** Choose **Compare** and tick up to eight. Each chart draws one
  line for each Mac. Processes belong to one Mac, so only machine charts are
  compared.
- **Average for each Mac** lists every chart's average for the visible time, and the
  gap between the highest and lowest. With three or more Macs, it points out any
  that stand well apart from most. GPU use is a share of that Mac's own GPU, so the
  same figure on a larger GPU is more work. Click a Mac to see it alone at the same
  time.
- **Warnings** appear beside the Mac's name. To be told about them, and when a Mac
  goes offline, turn on **Notifications** for that Mac in Settings > Sharing.

## What a paired Mac can see

Performance readings, recorded history, active warnings, and the names, paths and
short command labels of processes. It cannot see files, open files, connections
or full command arguments, and it cannot change anything.

History stays on the Mac that recorded it. The viewing Mac asks for the part it
needs and does not save it.

## How it is protected

- Off by default. Nothing listens until you turn sharing on.
- Local network only. Internet addresses are always refused.
- Only allowed addresses can connect, and only paired Macs are answered.
- Connections use TLS 1.3, and each Mac checks the other's certificate.
- The menu bar panel shows who is viewing. Each new pairing sends a notification,
  and stays marked **New** in Settings > Sharing until you have seen it.
- How often an address may connect and a viewer may ask is limited, and each viewer
  reads history one request at a time, so a viewer cannot slow the shared Mac down.
- The helper that runs as root contains none of this code.

A VPN counts as local if its addresses fall inside a range you allowed. The app never
suggests VPN networks, so check any range you add yourself. A device on it still has
to be paired.

Any program running under your account on the shared Mac could use `mpm share`, as
it could already read the history file. Check **Paired Viewers** if you get a
pairing notification you did not expect.

## If it does not work

| What you see | What to check |
|---|---|
| The Mac did not answer | It is awake, logged in, on this network, and sharing. If its firewall is on, allow incoming connections for the app. |
| macOS is blocking local network access | On the viewing Mac: System Settings > Privacy & Security > Local Network. |
| The Mac turned this one away | This Mac's address is in Allowed Addresses, and it is still a paired viewer. |
| The code was not accepted | Codes work once and last ten minutes. Make a new one. |
| Gaps in history | That Mac was asleep, or recording was off. |
| System processes not recorded | Turn on Full Coverage in Settings on that Mac. |
| Clock differs | Explorer corrects for it. Turn on automatic time on the Mac that is wrong. |
