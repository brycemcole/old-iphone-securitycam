# Changelog

## 0.4.0

- Adds optional sound, off by default: `camera-mode set AudioEnabled 1` turns it on (then restart camera mode). The RTSP server has no authentication, so anyone who can reach the phone on the network can listen; enable it only on a network you trust. With it on, the RTSP stream gets a second track (`trackID=1`): the microphone (the rear one, next to the camera, where the phone has one) as G.711 mu-law, 8 kHz mono, 20 ms packets. PCMU plays in WebRTC as it is, so Home Assistant's live view needs no transcoding; Scrypted transcodes it for HomeKit.
- The microphone asks for permission once on the phone. Video never waits for audio: a denied or failed microphone leaves a video-only stream.
- With `AudioEnabled` off the SDP has no audio track and the microphone is never opened.
- `/status` reports `audio` (permission, running, packets, `levelDb`, input, lastEvent).
- The RTSP server now honours the client's interleaved channels and handles requests pipelined in one packet.

## 0.3.4

- Fixes RTP timestamps freezing at 0xFFFFFFFF once the phone has been up for 13.26 h. The capture clock (seconds since boot) times 90 kHz overflowed uint32 and the cast saturated, so every frame had the same timestamp: Home Assistant logged "No dts in 7 consecutive packets" and Scrypted/HomeKit live view failed until the phone was rebooted. Timestamps now count from the first frame and wrap modulo 2^32.

## 0.3.2

- Adds a no-idle-sleep power assertion while camera mode is active.
- Adds a periodic local-network heartbeat and reports `lastNetworkKeepaliveAt` and `networkKeepaliveTarget` in `/status`.
- Intended to reduce locked-device Wi-Fi disappearance when the phone is acting as a long-running camera.

## 0.3.1

- Adds an in-app frame watchdog that restarts the encoder if status stays alive but encoded H.264 frames stop advancing.
- Reports `lastEncodedFrameAt`, `lastEncoderRestartAt`, `encoderRestartCount`, and `frameWatchdog` in `/status`.

## 0.3.0

- Adds locked-screen resilience with `UIBackgroundModes=audio`, silent playback keepalive, a SecurityCam-only foreground/background substrate hook, capture interruption tracking, and status fields for `captureRunning` and `lastCaptureEvent`.
- Adds daemon health checks against the local status endpoint so a wedged app can be restarted even if the process still exists.
- Adds thermal critical pause/recovery guardrail.
- Adds `camera-mode optimize`, `camera-mode balanced`, and `camera-mode services`.
- Adds overnight validation monitor and release checklist for live view, HKSV, Wi-Fi recovery, thermals, charging, and support matrix.

## 0.2.0

- Adds Bonjour/mDNS advertising for HTTP, RTSP, and a dedicated `_oldiphonecam._tcp` service.
- Adds network-change monitoring that refreshes Bonjour when the Wi-Fi address changes.
- Updates the Scrypted helper to discover the phone over Bonjour when no host is configured.
- Adds migration hooks from the original private test package id.

## 0.1.0

- Initial public package.
- Adds black-screen camera app with RTSP H.264, HTTP status, snapshots, and MJPEG snapshot stream.
- Adds `camera-mode` CLI.
- Adds launch daemon persistence.
- Adds SpringBoard hardware-button escape combo.
- Adds Scrypted/HomeKit helper with HKSV-oriented MotionSensor and Rebroadcast/Prebuffer setup.
