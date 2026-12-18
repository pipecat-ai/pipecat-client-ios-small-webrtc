# 1.5.0 — 2026-12-18

### Changed

- Updated the `PipecatClientIOS` dependency to [1.5.0](https://github.com/pipecat-ai/pipecat-client-ios/blob/main/CHANGELOG.md#150--2026-12-18).

# 1.4.0 — 2026-12-02

### Changed

- Updated the `PipecatClientIOS` dependency to [1.4.0](https://github.com/pipecat-ai/pipecat-client-ios/blob/main/CHANGELOG.md#140--2026-12-02).

### Fixed

- Fixed an intermittent crash while connecting: ICE candidates WebRTC found on its own thread were queued while the main thread sent the queue to the bot. The connection now reports WebRTC's events, and the audio session's route changes, on the main thread.

# 1.3.0 — 2026-07-02

### Changed

- Updated the `PipecatClientIOS` dependency to [1.3.0](https://github.com/pipecat-ai/pipecat-client-ios/blob/main/CHANGELOG.md#130--2026-07-02).

# 1.2.0 — 2026-01-14

### Changed

- Updated the `PipecatClientIOS` dependency to [1.2.0](https://github.com/pipecat-ai/pipecat-client-ios/blob/main/CHANGELOG.md#120--2026-01-03).

# 1.1.1 — 2025-10-22

### Added

- Allowed `startBotAndConnect` to work with Pipecat Cloud and the Pipecat runner.
- Added trickle ICE support.

### Changed

- Updated the `PipecatClientIOS` dependency to [1.1.1](https://github.com/pipecat-ai/pipecat-client-ios/blob/main/CHANGELOG.md#111--2025-10-23).

# 0.0.1 — 2025-04-07

Initial release of `SmallWebRTCTransport`.

### Added

- Sending and receiving the SDP offer/answer.
- Support for sending and showing video tracks, enabling video, switching codecs (defaulting to VP8), and switching/selecting the camera device.
- Renegotiation support.
- Respecting the `enableCam`/`enableMic` flags via WebRTC transceivers.

### Changed

- Updated the `PipecatClientIOS` dependency to [0.3.5](https://github.com/pipecat-ai/pipecat-client-ios/blob/main/CHANGELOG.md#035---2025-04-02).
