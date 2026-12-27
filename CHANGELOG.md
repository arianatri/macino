# What’s new

## 1.1.11

- Choose the frame rate for TV sharing. H.264 offers 15–60 fps, while the PAL MPEG-2 profiles stay at 25 fps.
- Clear streaming buffers and close network connections when sharing stops.
- Stop the encoder and release capture resources after sharing ends.

## 1.1.10

- Choose TV-only or Mac-and-TV sound during screen sharing.
- Restore the Mac output volume when sharing stops or macino restarts after an interruption.

## 1.1.9

- Retry Samsung live playback with H.264 / MPEG-TS when an alternate format fails to start.

## 1.1.8

- Serve the Samsung-compatible H.264 transport stream with matching DLNA metadata.
- Reject unavailable live-stream byte ranges so TV playback can start.

## 1.1.7

- Use the macOS display picker to authorize the selected screen for each TV sharing session.

## 1.1.6

- Capture the selected display and system audio together and align their timestamps before encoding.
- Add a Screen Recording permission control and clearer TV sharing status.
- Keep DLNA control traffic on the local network and advertise a local interface address.

## 1.1.5

- Capture the Mac display with ScreenCaptureKit and pass frames to FFmpeg for encoding.
- Keep the most recent frame while the desktop is still, and report capture permission failures.

## 1.1.4

- Allow local network device requests through App Transport Security.
- Resolve TV playback services during discovery and report device description errors accurately.
- Correct the DLNA content features response header.

## 1.1.3

- Wait for the TV to receive stream data and report playback before showing it as sharing.
- Send the advertised DLNA profile for H.264 and AC3, and keep local TV requests off the internet proxy.
- Report stream startup and playback failures instead of showing a false connection.

## 1.1.2

- Rewrote the TV sharing page, format descriptions and error messages in clear,
  natural English.

## 1.1.1

- Captures TV stream audio with Apple's built-in ScreenCaptureKit, with no
  BlackHole installation or Mac audio-output change.
- Explains the Screen Recording permission used for picture and system sound.
- Stops sharing with a clear error if system-audio capture cannot start.

## 1.1.0

- Added a TV tab that discovers DLNA televisions on the local network and
  streams the Mac display, with start/stop controls and TV-compatible profiles.
- Added optional system audio capture through a separately installed loopback
  device such as BlackHole.
- Added first-run permission descriptions for screen capture and local network
  access.
- The TV mirroring component uses the PolyForm Noncommercial License; see
  `docs/third-party.md` before redistributing.

## 1.0.0

The first release of macino brings the everyday tools into one menu bar app:

- Live system stats, with the values you choose beside the menu bar icon.
- Searchable process groups, sorting and controls for stopping apps.
- Quick Access shortcuts for files and folders.
- Network activity, proxy settings and DNS tools.
- Android file transfer and USB/Wi-Fi screen mirroring.
- An offline Reader for English and Persian text and documents. Normal speed sits
  exactly in the middle of the speed slider.
- Optional clipboard history with a shortcut you choose, search, delete and
  Clear all. Drag any edge of its small window to move it.

The interface and documentation are in English. The Reader keeps its bilingual
label and supports both languages. This build is locally signed; Apple Developer
ID signing and notarization are not included.
