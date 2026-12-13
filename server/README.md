# OpenVRLink host (experimental)

`server/` is an experimental Steam VR Link host written in Swift. Headsets can discover it over UDP, pair
using a 4-digit PIN, and start an SVL streaming session the same way they connect to Steam and SteamVR.
Right now it renders a CPU-drawn stereo test scene so you can test both ends of the protocol and eventually
connect an OpenXR runtime such as Monado.

## Build and run

```
cd server
swift build -c release
.build/release/openvrlink-host
```

Video encoding requires FFmpeg's `libavcodec` (`brew install ffmpeg` on macOS, or
`apt install libavcodec-dev libavutil-dev` on Debian/Ubuntu). By default, `openvrlink-host` opens the first
available encoder in priority order (`hevc_videotoolbox` on macOS, `hevc_nvenc` on Linux, followed by
software encoders). Run `openvrlink-host --help` to see all command-line options.

Once the host is running, connect a client to the host's IP address—for example,
`swift run OpenVRLink <address> --sway` from `client/`. On first connection, the client displays a 4-digit
PIN; type that PIN into the `openvrlink-host` terminal and press Return to complete pairing.

## Ports and running alongside Steam

`openvrlink-host` listens for Remote Play discovery, pairing, and session requests on UDP port 27136 and
streams SVL traffic from UDP port 10600. OpenVRLink clients probe port 27136 alongside Steam's port (27036)
and list hosts discovered on 27136 as `<name> (OpenVRLink)`, similar to `<name> (WiVRn)`.

If Steam is not running on the machine, `openvrlink-host` also binds Steam's ports (UDP 27036 for Remote
Play and UDP 10400 for SVL) so stock Steam Link clients can discover and stream from it. Pass
`--not-as-steam` to skip binding port 27036. When Steam is already running, `openvrlink-host` leaves 27036
and 10400 alone so both hosts can run side by side with separate pairings.

On Windows, you can also let Steam handle pairing and redirect the SVL session to `openvrlink-host`. Passing
`--offer <address>` opens an SVL session immediately and prints a session string (`sArgs`) that you can
register with Steam by opening `steam://vr_connection_ready/<string>`. When stopping the host, open
`steam://vr_connection_ready/` with an empty payload to clear the override; see
[docs/remoteplay/host-handoff.md](../docs/remoteplay/host-handoff.md) for details.

## Layout

| target | description |
|---|---|
| `VRLinkHost` | host-side protocol library built on `VRLinkCore` (no rendering or video codecs) |
| `openvrlink-host` | standalone test host that renders a CPU test scene and encodes it with `libavcodec` |

`VRLinkHost` mirrors the client modules in `VRLinkCore`:

- `RemotePlayHost` (counterpart to `Broadcast`) answers discovery probes, runs the PIN-masked X25519 key
  exchange, verifies session proof challenges, and issues encrypted session strings. Paired devices are
  saved in `host.json` inside the OpenVRLink data directory.
- `HostSession` (counterpart to `StreamSession`) manages a single headset's SVL session. It receives head
  and controller poses, button and axis state, optical hand-tracking skeletons, eye gaze and face expression
  weights, microphone audio, device properties over the value transport (projection frusta, eye offsets,
  display refresh rates), link statistics, frame reports, and retransmit requests. In the downlink
  direction, it sends host value-transport properties, refresh-rate requests, encoded video frames, stereo
  PCM audio, and controller haptics.
- `VideoPacketizer` (counterpart to `FrameAssembler` and `FrameDescriptor`) builds frame metadata and
  descriptor bookends, splits encoded access units into interleaved 1024-byte packets, and computes P and Q
  FEC parity packets.
- `VideoLayout` computes tile placement and projection frusta for full-view base tiles and optional
  gaze-tracked foveal tiles in either stacked or grid arrangements.
- `BitrateController` adjusts the target video bitrate using AIMD, backing off on unrecovered packet loss or
  elevated frame arrival delay and ramping back up while the link is clean.
- `AudioSender` and `MicrophoneReceiver` frame and recover 16-bit PCM audio using 2-data + 1-XOR-parity
  packet groups.
- `HostService` manages the UDP sockets and network receive thread.

A renderer or OpenXR compositor drives `HostSession` from its own frame loop:

```swift
guard let timing = session.waitForFrame() else { ... }    // paces to display refresh; returns display time, predicted head pose, and gaze
let keyframe = session.takeKeyframeRequest()               // true on initial connect or after an unrecovered frame drop
let fovea = layout.fovea(frusta: frusta, eyesInHead: eyes, lookingAt: timing.gaze)
// render each eye's base view for timing.head and foveal tile using fovea.frusta[eye],
// then encode to a single H.264/HEVC access unit at session.targetBitrate
session.send(frame: accessUnit, timing: timing, layout: layout, fovea: fovea)
```

Audio, haptics, and tracking queries (`session.send(audio:)`,
`session.vibrate(_:frequency:seconds:amplitude:)`, `session.latestInput`, `session.skeleton(_:)`,
`session.latestEyes`, and `session.onMicrophone`) are thread-safe and can be called from any thread. An
OpenXR runtime can hook its compositor into the render/encode loop and bind its head, controller, hand, eye,
and audio devices to those session APIs.

## Test host features

`openvrlink-host` renders each eye's base view and foveal tile (`--layout`, `--fovea`) on the CPU and
tracks `session.targetBitrate` between `--min-bitrate` and `--bitrate` (reconfiguring NVENC and `libx264`
live, or reopening other encoders on large bitrate shifts). To help test non-video channels, `--tone` plays
a short stereo tone once per second, pulling a controller trigger triggers a haptic pulse and scales a
sphere rendered at that hand's pose, and periodic log lines report microphone audio levels, gaze coordinates,
facial expression weights, and hand-tracking pinch gestures.

## Testing

- `swift test` runs end-to-end loopback tests of `VRLinkHost` against `VRLinkCore`, covering discovery on
  both ports, PIN pairing, session requests, unencrypted (`MID0`) and encrypted (`AES0`) SVL streams, 3%
  simulated packet loss, gaze-tracked foveation frusta, hand skeletons, controller inputs, eye and face
  tracking, haptics, downlink audio, and microphone uplink with parity recovery.
- Live streaming has been tested with the macOS `OpenVRLink` viewer against `openvrlink-host` locally on
  macOS (`hevc_videotoolbox`) and over the network against an arm64 Linux host with an NVIDIA GPU
  (`hevc_nvenc`). Streaming four 768x768 tiles ran at 113–120 fps on a 120 Hz display with ~2.5 ms frame
  delivery latency and seamless foveal blending. Under 4% simulated packet loss on the viewer, FEC repaired
  almost all dropped packets and held 119 fps without dropping bitrate.
- `openvrlink-host` has not yet been tested against Valve's official Steam Link app or a physical XR
  headset.

## Limitations

- Server text events, chroma-key passthrough values, 10-bit video, and OpenVRLink extension records are not
  implemented yet.
- Controller buttons are exposed as raw bitmasks, and hand-tracking bones remain in SteamVR's
  parent-relative skeleton format rather than OpenXR joint poses.
- `BitrateController` uses a basic AIMD loop tuned only on wired LANs with simulated packet loss.
- Unsolicited `MsgStatus` broadcasts (clients must send a discovery probe, which both OpenVRLink and Steam
  Link do), flat Remote Play sessions, and pairing secret rotation are not implemented.
- `--offer` prints the session string rather than automatically invoking and clearing
  `steam://vr_connection_ready/`.
- `HostSession.send` transmits packets synchronously on the caller's thread, so pacing a large keyframe adds
  a few milliseconds before the next frame starts.
- The test scene is ray-cast on the CPU (~4 ms per frame for four 768x768 tiles on a 20-core machine).
