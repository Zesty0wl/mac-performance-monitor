# Remote monitoring: design

Status: built, not yet released. For how to use it, see
[Remote monitoring](remote-monitoring.md).

See live readings, history and warnings from other Macs on the same network, in
Explorer. It is for one person or a small business looking after a few Macs:
small servers, build machines, a local AI cluster. The main job is remote
troubleshooting. A typical question is whether every Mac in an AI cluster is
getting an equal share of the GPU work.

## Decisions

- **Local network only.** No relay, account or server of ours.
- **Each Mac chooses who may connect,** by network address and by pairing.
- **Pairing by code, then encrypted** connections between known Macs.
- **Read only.** A viewer cannot change anything on the Mac it is viewing.
- **History stays on the Mac that recorded it** and is queried when needed.
- **Off by default.** No listener and no added cost until it is turned on.
- **A logged-in user is required** in the first version.
- **Pairing works from Terminal too,** for Macs without a screen.
- **Up to eight Macs** in one comparison. Raise it if people need more.

Not in the first version: VPN or internet access, iPhone or web viewers, remote
actions, central management, and copying history between Macs.

## In Explorer

The sidebar gets a **Macs** section: This Mac, then each paired Mac with its
state (connected, offline, warning). There are two ways to use it.

**One Mac.** Pick a Mac and Explorer works as it does today, for that Mac: its
charts, processes, pinned time and recorded row. The Mac's name stays visible in
the header, so nobody reads one machine's data as another's.

**Compare Macs.** Tick several Macs, up to eight. Each machine chart then draws
one line per Mac, in a fixed colour per Mac. A chart with several series, such as
memory composition, shows one chosen series per Mac.

For GPU balance, the GPU chart in compare mode also lists each Mac's average over
the visible window and the gap between the highest and lowest. GPU use is a share
of that Mac's own GPU, so 80% on an M4 Max is more work than 80% on an M4. The
list therefore shows the chip and GPU power beside the percentage.

The other tabs stay about this Mac in the first version.

## How it fits the code

`DataExplorerModel` gets its data from `SamplerModel` through a few calls: the
window, a process search, the processes at a time, the machine row at a time, and
the latest live sample. Those calls become a protocol, `ExplorerSource`:

- `SamplerModel` is the source for this Mac.
- `RemoteExplorerSource` sends the same requests to a paired Mac.

That first step changes no behaviour and can ship alone.

`ProcessIdentity` is a PID and a start time, which is unique on one Mac only.
Compare mode must key everything by Mac and identity together.

The Explorer result types need to become `Codable`. They are sent in a versioned
message format, so an older and a newer app can still talk, or say clearly that
one of them needs updating.

## Sharing a Mac

**Settings > Sharing** on the Mac to be viewed:

- **Share this Mac's performance data**, off by default.
- **Allowed addresses.** Starts as the subnets this Mac is on. Can be narrowed to
  single addresses or ranges.
- **Paired viewers**, with name, last connection and Remove.
- **Pair a viewer**, which shows a code.

A visible indicator shows when somebody is connected.

The listener runs inside the app, as the user. It never runs in the privileged
helper and has no route to it: the helper can end processes as root, so nothing
that arrives over the network may reach it. Requests are answered from a
read-only database connection, as `mpm` does now, and from the latest sample.

## Trust

1. Each Mac creates its own key and certificate, stored in its keychain.
2. **Pair a viewer** shows a code that works once, for ten minutes. It contains
   the Mac's certificate fingerprint, a random 128-bit secret and where to find it. It is
   meant to be copied and pasted, over Screen Sharing for example.
3. The viewer connects with TLS 1.3, checks the fingerprint, and sends the secret
   with its own certificate.
4. Both sides store the other's certificate. Later connections need both, and
   anything unknown is refused.

A short six-digit code would be easier to type, but is only safe with a
specialised key exchange that we would have to add and maintain. The longer code
uses standard TLS alone.

The address list is checked before the TLS handshake. It reduces exposure; it is
not what establishes trust, because addresses can be faked. Public addresses are
always refused. Link-local addresses are allowed when listed, because Macs joined
by a Thunderbolt cable use them.

### From Terminal

For a Mac without a screen, over SSH as the user who is logged in to it:

```sh
mpm share on --allow 192.168.1.0/24
mpm share pair      # prints a code, valid once, for ten minutes
mpm share status    # allowed addresses, paired viewers, who is connected
mpm share remove "Office MacBook"
mpm share off
```

- `mpm` only passes the request to the running app, which makes the change. The
  app owns the keys and the listener, and `mpm` still never writes to the history.
  If the app is not running, the command says so and changes nothing.
- The app accepts these requests only from the same user, and only from a copy of
  `mpm` signed by the same team.
- Any program running as that user could run `mpm` too. It could already read the
  history file, but pairing would give another Mac lasting access. So every new
  pairing sends a notification on the shared Mac and stays listed until removed.
- The MCP server (`mpm mcp`) does not offer these commands, so an AI agent cannot
  turn sharing on through it.
- The shared Mac must work with nobody there to answer a prompt. Tested on macOS
  26.5.2 with a signed app opened normally: it accepted a connection from another
  Mac on the network with no local network permission. Advertising by Bonjour was
  never confirmed, and Apple's TN3179 says it needs that permission. So sharing
  must never depend on Bonjour. The firewall was off, so that case is still to be
  tested.

## Limits on requests

- A fixed list of requests: capabilities, live sample, window, process search,
  processes at a time, machine row at a time, and active warnings. No SQL, file
  paths or commands.
- Caps on message size, points returned, time span, request rate and connections.
- Slow queries are cancelled, and viewers never delay sampling.
- Repeated failed pairing attempts end the code.

## What a viewer can see

Machine readings, process names, paths and the short command label Explorer
already shows, and active warnings. Not open files, connections, full command
lines, screenshots or Disk Map results. The Sharing pane says this before it is
turned on.

## Warnings

Each Mac keeps judging its own alerts, with its own settings. Viewers receive the
active ones. They appear against that Mac in the sidebar, and open Explorer at
the evidence window. The viewer can choose to get notifications for each Mac.

A viewer adds two of its own: a Mac it expected has gone offline, and a Mac is
not recording system processes. The second depends on the coverage warning
proposed in #200.

## Things that will catch people out

- **Clocks.** Comparing Macs needs their clocks to agree. The viewer measures the
  difference when it connects, corrects for it, and says so when it is over a
  second.
- **A user must be logged in.** This is an app, not a system service. After a
  restart, a server shows nothing until its user logs in, unless automatic login
  is on, which FileVault prevents. A background service would fix that, but is a
  much larger change.
- **Sleep.** A sleeping Mac is offline.
- **History needs recording turned on** on each Mac. Different intervals and
  retention give different detail, and gaps are drawn as gaps.
- **Address changes.** The pairing code carries the shared Mac's addresses and
  `.local` name, and the viewer remembers what last worked. Bonjour only helps to
  find a Mac again, because it needs permission on the shared Mac. A viewer needs
  that permission too, but somebody is there to give it.

## Privacy wording

"All data stays on your Mac" stops being true once somebody turns sharing on. The
README, SECURITY.md, website, copyright string and local network prompt all need
to say that data leaves the Mac only for viewers the user has paired.

## Order of work

1. **Explorer source.** Add `ExplorerSource` with the local version only. No
   visible change.
2. **Connection.** Keys, pairing, encryption, address list and limits, with tests
   for refusal as well as success. Needs a security review before going further.
   First check: how to create the certificate without a large dependency, as
   macOS has no simple call for it.
3. **One remote Mac** in Explorer: live and history.
4. **Compare Macs,** with GPU balance.
5. **Warnings.**

Steps 1 to 3 give useful remote troubleshooting on their own.

## Before release

Measure the cost on a shared Mac with nobody connected, one viewer, and several,
against the [performance budget](performance-budget.md). Test on at least three
Macs, including one joined by Thunderbolt, one with the wrong clock, one running
an older version, and one set up entirely over SSH with no screen attached.
