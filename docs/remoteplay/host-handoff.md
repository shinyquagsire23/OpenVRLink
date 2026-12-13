# Host session handoff

On the host, Steam handles pairing and session requests on UDP port 27036, while SteamVR's `driver_vrlink`
listens on the SVL streaming port (UDP 10400). When a client requests a VR session, Steam launches SteamVR
and waits for `driver_vrlink` to hand back the SVL session string (`sArgs`).

In the notes below, **static** refers to static analysis of `vrserver.exe` (image base `0x140000000`),
`driver_vrlink.dll` (image base `0x180000000`), `steamclient64.dll`, and `SteamUI.dll` from SteamVR 2.19.x
on Windows, and **live** refers to runtime tests against Steam and SteamVR 2.19.6 on Windows.

## Startup sequence

```
client              Steam (27036)                 vrserver                driver_vrlink
  | StreamingRequest -> |                             |                         |
  |                     | launch SteamVR (250820) --> |  load driver ---------> |
  | <- InProgress       |  wait: VR connection ready  |                         | generate key, build sArgs
  |                     |                             | <- path property ------ | /steam/vr_connection_ready
  |                     | <- SteamSteamVRPrivate001 - |                         |
  | <- Success (sArgs)  |                             |                         |
```

1. Steam launches SteamVR as a normal app by running `vrstartup.exe` with no arguments, which in turn runs
   `vrserver.exe -waitformonitor` (**live**, `gameprocess_log.txt`). No session parameters are passed on the
   command line.
2. At startup, `driver_vrlink` generates 32 random bytes and builds the full session string (`sStartInfo` in
   [session-request.md](session-request.md)). The string has the form `~10400~<port>~<a>,<b>,<c>~~~~`
   followed by `OPEN`, `MID0…`, or `AES0…` depending on `driver_vrlink`'s `enableEncryption` setting
   (**static**, token builder at `driver_vrlink.dll` `0x180a559f0` and `SVLServer::CreateConnectionInfo` at
   `0x180a03140`; **live**, driver log `CryptAcquireContext succeeded for generation`). In the flag triple,
   `<c>` is `1` when `driver_vrlink.enableQoS` is disabled (**static**), `<b>` appears to indicate a remote
   desktop session (**inferred**), and `<a>` is an unidentified flag.
3. `driver_vrlink` writes the session string to the `/steam/vr_connection_ready` path property (**static**,
   `0x180a0aa70`) and leaves it set for the lifetime of the process.
4. `vrserver` watches `/steam/vr_connection_ready`. When the property changes and a Steam user is logged in,
   `vrserver` forwards the string unchanged to method 1 of Steam's `SteamSteamVRPrivate001` interface. If
   that interface is unavailable, `vrserver` falls back to opening `steam://vr_connection_ready/<string>` via
   `ShellExecute` (**static**, `vrserver.exe` `0x1400b43f0` and `0x140204a60`). `vrserver` performs this
   update whenever SteamVR starts, even when SteamVR was launched manually rather than for streaming.
5. Steam's stream-start job waits in `k_ERemoteClientWaitVRConnectionReady` until `SetVRConnectionParams`
   receives the string, then encrypts the string into the `cert` field of `StreamingResponse` and sends it
   to the client (**static**, strings in `steamclient64.dll` and `SteamUI.dll`).

When Steam launches SteamVR for streaming, it sets the `SteamStreaming` environment variable along with
`SteamStreamingVRPairedInvite` or `SteamStreamingVRTransitionInvite` (carrying the client ID), which
`vrserver` reads at startup (**static**). Steam also recognizes an untested `-vrlinkforceenable` launch flag
(**static**, string reference).

## Overriding the session string via `steam://vr_connection_ready`

We tested URL-based handoff (**live**) against Steam on Windows with SteamVR 2.19.6 installed. On a second
machine (`192.168.4.77`), `openvrlink-host --offer 192.168.4.77` produced a session string of the form
`192.168.4.77~0~10400~0,0,0~~~~MID0<token>`. An unprivileged process in the Windows desktop session opened
`steam://vr_connection_ready/<string>`, and an OpenVRLink macOS client already paired with the Windows Steam
host requested a session. `driver_vrlink` on the Windows host was configured for `AES0` encryption while
`openvrlink-host` used `MID0`, making it easy to tell which session string the client received.

| # | SteamVR state | URL payload and timing | session string returned to client |
|---|---|---|---|
| 1 | not running | `openvrlink-host` string sent 30 ms after `vrstartup.exe` started (`driver_vrlink` published 440 ms later) | `openvrlink-host` |
| 2 | not running | `openvrlink-host` string sent 5 s before the client requested a session | `openvrlink-host` (Steam still launched SteamVR) |
| 3 | still running from #2 | no new URL opened | `driver_vrlink` (its startup publish overwrote the earlier string) |
| 4 | running | new `openvrlink-host` string sent 3 s before the client requested a session | `openvrlink-host` |
| 5 | exited after #4 | no new URL opened; `openvrlink-host` stopped | stale `openvrlink-host` string from #4 (connection failed) |
| 6 | still running from #5, then exited | no new URL opened | `driver_vrlink` on both requests |
| 7 | not running | `openvrlink-host` string sent, followed by `steam://vr_connection_ready/` with an empty payload | `driver_vrlink` |

These tests show how Steam manages the connection string:

- Steam accepts `steam://vr_connection_ready/<string>` from any local process without checking the sender or
  the payload format. The string can specify a different IP address and port (clients only prepend the Steam
  host's IP when `sArgs` begins with `~`).
- Steam caches the most recent session string and returns it immediately to every subsequent session request
  until another update arrives (#2, #4, #5). When a cached string is already present, Steam reuses it across
  requests without waiting for SteamVR and retains it even after SteamVR exits, though Steam still launches
  SteamVR whenever it is not running.
- Roughly one second after SteamVR starts, `driver_vrlink` publishes its own string and overwrites whatever
  Steam cached earlier (#3).
- Opening `steam://vr_connection_ready/` with an empty payload clears the cached string so Steam waits for
  `driver_vrlink` again on the next request (#7). Any external host that registers a session string through
  this URL must clear it on shutdown, or later session requests will continue receiving the dead address
  (#5). It is still unknown how Steam clears `driver_vrlink`'s own string when SteamVR exits normally (#6).

### Using Steam for pairing with a custom host

If a custom host relies on Steam for pairing and injects its session string via
`steam://vr_connection_ready/`, it can keep its string registered by:

1. Opening `steam://vr_connection_ready/<string>` at startup and whenever it generates a new session token.
2. Re-sending the URL after each SteamVR launch once `driver_vrlink` finishes publishing (after
   `SVLDriver::Init() Complete` appears in the driver log, or 1–2 seconds after `vrserver.exe` starts).
3. Opening `steam://vr_connection_ready/` with an empty payload when shutting down.

Any session request arriving between SteamVR startup and step 2 will still receive `driver_vrlink`'s string.
Closing that window requires preventing `driver_vrlink` from publishing. `vrserver` always loads `vrlink`
before any other driver (**live**, `vrlink` is the first `Loaded server driver` log line, 0.67 s ahead of
`openvrlink`), so another SteamVR driver cannot run before it. An in-process driver such as
`driver_openvrlink` can overwrite `/steam/vr_connection_ready` directly, or `driver_vrlink` could
potentially be disabled in `steamvr.vrsettings` (untested; Steam may check whether the driver is enabled).

Delegating pairing to Steam still causes Steam to launch SteamVR on every session request. Standalone hosts
built on another OpenXR runtime can avoid Steam altogether by running the Remote Play broadcast protocol on
UDP port 27136 (`Broadcast.openVRLinkPort`). OpenVRLink clients probe 27136 alongside 27036 and label hosts
discovered there as `<name> (OpenVRLink)`; see [`server/README.md`](../../server/README.md).

## Open questions

- How Steam clears `driver_vrlink`'s session string when SteamVR exits (`SteamSteamVRPrivate001` likely ties
  the string to the SteamVR process lifetime, whereas the `steam://` URL handler does not).
- Whether Steam still serves VR session requests when `driver_vrlink` is disabled in `steamvr.vrsettings`,
  and what `-vrlinkforceenable` changes.
- How Steam responds to a VR session request when a session string is cached via URL on a machine without
  SteamVR installed.
