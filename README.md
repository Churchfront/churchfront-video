# Churchfront Video

A simple ATEM control surface for church booths, with PTZ camera control and live
camera previews. Part of the Churchfront App Suite (Churchfront Cues, Churchfront Screens,
Churchfront Lights, Churchfront Tracks). Native macOS 14+, SwiftUI.

- `Sources/CueATEM`: the shared engine. `ATEM.swift` speaks the ATEM network
  protocol (UDP 9910) with two-way state; `PTZ.swift` drives Canon cameras over
  Canon's HTTP control and VISCA cameras (VISCA over IP UDP 52381, or VISCA over
  TCP 5678); `CameraLogin.swift` keeps the cameras' admin login in the Keychain.
  Meant to be used by Churchfront Screens (slide actions) and Churchfront Cues too.
- `Sources/NDIBridge`: copied from Churchfront Screens; loads the NDI runtime at run time.
- `Sources/CueVideo`: the app.
  - One window with two views, switched in the top bar or the View menu:
    - **Operator** (⌘1, where it always opens), for the booth volunteer: Next and
      Live monitors, the source row, then exposure, saved shots, the joystick and
      Fade / Cut / Black / key buttons. Camera controls always act on the camera on Next.
    - **Engineer** (⌘2), for whoever sets the system up, with a page each for Stage
      scan (⇧⌘S), Routing (⇧⌘R), the Full switcher (⇧⌘K: keys, DSKs, styles, T-bar,
      macros, aux), Setup (⌘,: switcher, source row, key buttons, cameras and their
      shots, the camera admin login) and Status (a log of every command sent). A strip
      across the top shows what's Live and Next. Space, Return, the number keys and
      the arrows do nothing here.
  - Menu bar: **View** (Operator, Engineer), **Switcher** (Cut, Fade, Fade to Black,
    key buttons), **Camera** (Track ⌘T, Stop All Tracking ⌘., Follow by Name, Focus
    ⇧⌘F) and **Engineer** (its pages). Switcher and Camera only act from the Operator view.
- `Sources/CueVideoMCP`: the MCP server Claude uses (see below).

Build: `./build.sh` (or `./build.sh debug`) makes `Churchfront Video.app`. Inside it, the
executable is still `CueVideo` and the bundle ID is still `com.churchfront.cuevideo`, and
the Swift package, targets and folders keep their CueVideo names, so existing setups,
permissions and scripts keep working.

## Setup file

Everything set up in the app is saved as plain JSON in
`~/Library/Application Support/CueVideo/config.json`: the switcher address, the
M/E volunteers run, the source row, key buttons, cameras and each camera's saved
shots. The app picks up edits to the file within a second, so a person or Claude
can set Churchfront Video up by editing it. The camera admin login is never in this file.

## Claude (MCP)

`Churchfront Video.app/Contents/MacOS/cuevideo-mcp` is an MCP server with a tool for every
action in the app (status, Next/Live/Cut/Fade/Black, keys, record and stream,
camera moves, exposure, shots and presets, the full switcher, setup). It passes
calls to the running app over 127.0.0.1:9911, using the key in
`~/Library/Application Support/CueVideo/control-token`. Calling a tool opens
Churchfront Video if it isn't running; listing the tools (which every Claude session does
when it starts) does not. `.mcp.json` registers it for Claude Code sessions in this folder.

**Connecting Claude on a church's Mac:** Setup > AI assistant > **Connect Claude** adds a
`churchfront-video` entry to the Claude desktop app's `claude_desktop_config.json` (everything
else in that file is kept, and a copy of it is saved first). After Claude restarts, asking it
to "help me set up Churchfront Video" works: `find_devices` finds the ATEM (UDP 9910 hello to
the local /24), Canon cameras (their HTTP page) and anything on Bonjour (NDI sources,
Blackmagic devices, web pages), and `update_config` saves what the person confirms.
ChatGPT's desktop app can't use local MCP servers, so this is Claude only for now.
Camera tools refuse a camera that's on Live unless the call says `allow_live: true`.

## Safeguards

- **A camera is never left moving.** If Next is cut to Live while the joystick or an arrow key is held, the camera that was moving is stopped. Quitting Churchfront Video stops every camera it is moving, tracking included. Arrow keys let go when another window or app comes to the front. A stop that is waiting for a Canon camera is kept and re-sent if the request before it fails.
- **Keys only work in the main window.** Space, Return, the number keys and the arrows do nothing in Setup, Video Routing, the Full Switcher, or while a dialog or popover is open.
- **The setup file is protected.** Every setup that loads or saves cleanly is copied to `config.last-good.json`. If `config.json` has a mistake when Churchfront Video opens, it runs on that copy and says so on the main screen. Before Churchfront Video saves over a file it couldn't read, it keeps that file as `config.unreadable-<date>.json`.
- **Claude's tools don't guess.** `set_recording` and `set_streaming` need a clear `on: true` or `on: false`. A part of a name is accepted only when it fits exactly one source, screen or routing button.

`swift test` runs the camera code against pretend cameras on this Mac and checks the stops go out.

## Camera speed, exposure and color matching

- **Manual speed:** a tortoise-to-hare dial under the joystick (0.25× to 2×) sets how fast the joystick, zoom and arrow keys move every camera (config `ptzSpeed`).
- **Tracking speed:** auto tracking works in real angles. It reads each camera's angle of view and position about four times a second. It drives the camera at the person's own speed plus a correction toward the framing mark, and speeds up sharply near the frame edge. It also learns how fast the camera really turns for the speed it was asked for, so zoomed-in shots, or camera modes that slow panning at tele, still keep up.
- **White balance:** a row under gain, shutter and iris (Operator view, **Exposure**, which takes the place of the saved shots while it's open). Cooler and warmer step the color temperature, and the middle picks auto, daylight, tungsten, 3200, 4300 or 5600 K, or matches another camera. Exposure shots save white balance too.
- **Match color** (Operate, beside Exposure: it opens in place of the saved shots): matches the other cameras' color and brightness to one camera by their pictures, not only their settings. Point every camera at the same person first, under service light. When a camera and the reference both see a face, it compares the skin on the largest face in each picture (across the cheeks, below the eyes, found with Apple's Vision on this Mac; nothing about who it is), so a dark backdrop or a bright screen behind the person doesn't sway it. Without a face in both it compares the whole pictures, and if the face is lost for two rounds it finishes on the whole pictures. Each result says which it compared. Pick the camera to match to (it starts on the one on Live). Each round, it measures every picture (red÷green and blue÷green in the skin or the mid-tones, and brightness), then steps each camera toward the reference. Color temperature moves the warmth, in mireds. Iris moves the brightness first; gain only once the iris is wide open, and gain comes off first when a camera is too bright. Each value is snapped to what that model accepts. It learns how far each camera's picture really moves per step, runs up to 8 rounds (about 20 to 40 seconds), and stops a camera cleanly at the end of its range or when changes stop helping. Each camera gets a one-line result: matched, or how far off and why, including any green or magenta that color temperature can't fix. The reference camera is never changed. A camera on Live is never changed, and one that goes Live mid-match is left as it is.
- **Restore:** before changing anything, the match reads each camera fresh (the camera must answer) and saves its gain, shutter, iris and white balance to `camera-settings-before-match.json` beside the setup file. That copy outlasts a quit. A second match never overwrites it, so **Restore** always goes back to before the first match. Restore sends the saved values, asks each camera for its settings again, and forgets a camera's copy only once it reads back exactly as saved. **Keep as matched** forgets the copy on purpose. A part that couldn't be put back exactly is never changed: auto or partly auto exposure, a white balance mode Churchfront Video can't set (an OBSBOT in manual R/B gain reads as Custom), or values it can't read (an OBSBOT's shutter isn't in the PTZOptics table). The code is in `CameraMatch.swift`; the stepping (`CameraMatcher`) is tested against simulated cameras, and the restore against a pretend PTZOptics through the real VISCA code.
- **For Claude:**
  - `set_exposure` takes `white_balance`.
  - `match_exposure` copies gain, shutter, iris and white balance from one camera to the others, snapped to each model's values.
  - `camera_snapshots` returns a picture from each camera with color measurements (average RGB, red÷green and blue÷green cast, brightness, clipping), so cameras can be compared and matched.
  - `auto_match_cameras` does what Match cameras does (`reference`, optional `cameras` and `match`: color and/or brightness). It refuses Live cameras unless `allow_live: true`.
  - `restore_camera_settings` shows the saved settings, restores them (then checks each camera), or keeps the match (`action`: show, restore, keep).

## Video routing

**Engineer → Routing** (⇧⌘R) shows how pictures reach the screens:

- **Mixes:** what each M/E is for (M/E 1 the live stream, M/E 2 the side screens), what's on it, and quick buttons to switch the mix the volunteer doesn't run.
- **Screens and outputs:** every aux output, as picture → aux → the screen it feeds and how it's wired. Pick a new picture from the menu and it changes right away. Linked auxes (such as a pair of lobby TVs) switch together. Outputs that feed encoders, recorders or the patch bay can be hidden from volunteers.
- **Volunteer routing buttons:** route the screens the way you want, then save that as a button. The buttons sit in the bottom right of the main window, work like macros (one press can change several screens), and light up while the screens match them. Below them, a short summary says what each volunteer-facing screen is showing.

In the config file, this is `mixNames`, `screens` and `routes`. Claude can use `get_routing`, `route_screen` and `run_route_button`. `route_screen` refuses hidden outputs, such as the stream encoder, unless the call says `allow_hidden: true`.

## Graphics and lower thirds previews (NDI)

Tiles and the Next and Live monitors can show any NDI source, typically a Churchfront Screens screen with an NDI output added. In Setup, under Volunteer source row, pick the NDI picture for a non-camera source such as Graphics. Under Key buttons, pick an NDI source with alpha (such as Churchfront Screens' lower thirds sent with alpha). It is laid over the Next and Live pictures when the key is on them: on Live when it's on air, and on Next when it will be on air after the next Cut or Fade (a tied DSK or a key selected in the next transition).

Previews use NDI's low-bandwidth preview stream, so they cost little network or processor time. They need the NDI runtime on this Mac (NDI Tools). In the config file, it's the `ndi` field on a source or key, with the exact name from Setup or Claude's `list_ndi_sources`. The preview shows what Churchfront Screens is drawing, not the switcher's actual output.

## Camera pictures over RTSP

Each camera's picture can come over RTSP (Setup, Cameras, Picture), which works with PTZOptics, OBSBOT and most IP cameras with no NDI license. Churchfront Video speaks RTSP itself (`Sources/CueVideo/RTSPFeed.swift`): it asks for the video over the RTSP connection (TCP), reassembles H.264 or H.265 from RTP, and decodes each picture on the Mac's hardware decoder the moment it arrives. There is no buffering and no third-party library. Tiles, tracking and snapshots use the sub stream. The Next and Live monitors use the main stream. A dropped stream shows Offline with the reason and reconnects on its own (2 s, backing off to 10). In the config file, a camera takes `"video": "rtsp"` and, optionally, `rtspMain`, `rtspSub` (default `rtsp://host:554/1` and `/2`), `rtspTiles` and `rtspMonitors`. `CUEVIDEO_RTSPTEST=url,url` checks streams headlessly and only watches video.

## Focus on PTZOptics (VISCA) cameras

Older PTZOptics ignore VISCA's one-push focus in manual focus, and their autofocus doesn't move the lens on a dim stage. So for VISCA cameras, **Focus** (and Claude's `camera_focus` with `once`) focuses from the picture while the lens runs (`FocusScanBrain` in `FocusScan.swift`). Measured on River Run's PTZOptics 30X: at a long zoom the picture goes from sharp to badly blurred over about 25 focus units, and the camera answers where its lens is in under 20 ms even while it moves. It reads the lens position about 25 times a second and scores every frame the camera sends (off the main thread) as the lens runs: a quick pass (700 to 1600 units a second, adjusting itself to the lens) until sharpness rises and falls again, going straight back to where it started if the first way was all blur; a jump back to just past that spot; then two slower crossings (150 to 350 units a second), one each way. A curve fitted through the frames near the top finds the peak between frames. Each crossing sees focus late by the picture's delay, in opposite directions, so the middle of the two is the true focus, and the gap between them measures the delay, which is saved per camera for the next run (about 2 frames to start with, as Cam 3 measured). In a pretend lens with that timing it lands within a couple of units in 2 to 4 seconds, about 7 from the far end of the lens, and never hunts longer than 12 seconds: then it lands on the sharpest spot it saw. Every run is logged to `~/Library/Logs/CueVideo/focus.csv` (the one before as `focus-previous.csv`). Every "go to" waits for the lens to stop, then checks the lens got there and sends it again if not: River Run's PTZOptics drop a direct focus sent while the lens is still running (Cam 3 found focus at 833 and coasted on to 875). It leaves the lens in manual focus, and shows on that camera's picture, so use it on Next.

**Tracking per camera.** Setup, Cameras has a Tracking switch for each camera. Off, that camera has no Track button, tracking it was doing stops, and auto switching gives it only saved shots, never following anyone with it.

**Focus follows zoom** (`FocusFollow.swift`). Older PTZOptics in manual focus don't move the focus when they zoom. Each time focus lands sharp, that zoom and focus pair is kept per camera; while a camera zooms, its focus moves along the curve those pairs make, measured from the latest sharp spot (and from where the focus wheel left it). When the zoom stops on a camera that isn't Live, a touch-up (slow crossings only, about a second) lands it exactly and teaches the curve another pair. On Live it only follows the curve, so it never visibly hunts on air.

**Focus wheel:** under the Focus button on VISCA cameras, a ribbed wheel turns the focus by hand. Drag it (or scroll over it) left for near and right for far: 4 focus units a point, about fifteen wheel widths end to end. **Fine** under it turns it a fifth as far, for the last touch on a long zoom (Option held swaps), and **‹ ›** step a small notch per click. A turn puts the camera in manual focus, reads where the lens is, and sends each new position (newest wins, about 14 a second), so the lens follows the wheel. Claude's `camera_focus` takes `near` and `far` with `steps` (1 to 20) for the same. Canon cameras don't get the wheel yet: their HTTP focus commands aren't checked.

## Auto switching

Above Fade and Cut on Operate: **Off**, **Suggest** and **Auto**.

- **Suggest** lines up a shot on Next and gives the volunteer a few seconds (Timing, 8 by default) to take it. Not taken in time, it swaps in another. Meanwhile it moves the other cameras to fresh saved shots or named presets, one at a time, so a settled shot is always ready on a camera that isn't Live. The volunteer sits back and takes the ones they like.
- **Auto** does the same and takes each shot itself with a fade, after a length picked between the shortest and longest set (Timing: short 5 to 10 s, medium 7 to 15 s, long 12 to 25 s).

It never moves the camera on Live, and never moves a camera that's tracking someone (it offers that camera as it is). A camera with no saved shots or presets is offered as it is too. It avoids the shots most recently Live and, when the Live shot is tight, prefers a wider one next (and the other way round). When the volunteer puts something on Next themselves, or moves the camera on Next by hand, it leaves that there until the next take (in Auto, it takes the volunteer's pick when the time comes). A camera moved by hand is left alone for 15 seconds. It always starts Off when the app opens. Claude can use `auto_switch`. The decisions are in `DirectorBrain` (`AutoSwitch.swift`), tested against a pretend switcher.

## Cameras that track themselves

Tick **Tracks itself** for a camera in Setup, Cameras (`"ownTracking": true` in the config file), such as an OBSBOT Tail 2: **Track** then turns the camera's own people tracking on and off over VISCA (`81 01 8E 00 02/03 FF`) instead of Churchfront Video following from its picture. Churchfront Video reads whether it's on every 5 seconds, so turning it on or off from the camera's own app shows too. Measured at River Run on 2026-12-20, the Tail 2's own tracking was smoother than Churchfront Video's: it sees its own picture with almost no delay and can turn far slower than a PTZOptics.

`study_camera_motion` (Claude) records how a camera moves while something else steers it, with the person's place in every picture, to ~/Library/Logs/CueVideo/motion-study.csv.

## VISCA speeds

VISCA cameras offer fixed speed steps. `VISCAUnits.ptzOptics` holds each step's real speed, measured on River Run's PTZOptics 30X HD (pan 1.74°/s at step 1 up to 91.5°/s at 24; the same at any zoom). Auto tracking asks for the nearest step and knows the speed it will really get, judges where the person will be once a command takes effect, and never reverses straight from one way to the other. At a very tight zoom the slowest step is quicker than a slow walk, so standing corrections are single timed moves (a few, spaced at least 2 s apart), and walking uses the OBSBOT Tail 2's way of following: speed about 1.4 × how far off they are beyond 5% of the frame, plus 0.3 of their own speed, so a walker leads a little and the camera glides in behind them when they stop rather than running past (see `VISCAAxis` in `VISCATracking.swift`). Each camera can set `pictureDelay`, how late its picture arrives (0.45 s when left out, a PTZOptics sub stream; about 0.2 s for an OBSBOT Tail 2).

## Auto tracking

**Track** (under the joystick) makes the Canon camera on Next follow the person nearest the middle of its shot. Click a person on the Next picture to follow them instead. Churchfront Video finds people and their body landmarks (eyes, shoulders, hips, ankles) in the camera's preview picture with Apple's Vision framework. It works out whether the shot is **shoulders up**, **waist up** or **full length**, and frames it the way a broadcast operator would:

- Eyes near the upper third line, with headroom to suit the shot size.
- Frame edges between joints: mid-chest, just below the waist, or a little room under the feet.
- Lead room on the side the person faces or walks toward.
- A dead zone, so the camera doesn't chase small moves, with eased starts and stops.
- Slow zooms that hold the shot size as the person comes nearer or moves away.

The Close / Waist / Full buttons under Track reframe the shot. Zooming by hand keeps tracking going and holds the new size. Moving the joystick, recalling a shot or preset, or clicking the badge on a monitor stops tracking. The person being followed is outlined on every picture of that camera, and tracking carries on when the camera goes Live.

The preview runs slightly behind real time, so tracking suits someone walking the stage, not running. Follow speed (0.5 to 2), tilt on/off and zoom-to-hold-size are in Setup and the config file (`trackSpeed`, `trackTilt`, `trackZoom`). The framing numbers live in `ShotSize` in `Tracker.swift`. Claude can use `start_tracking`, `set_tracking_shot` and `stop_tracking`.

### Telling people apart

Tracking keeps to one person by what they look like (clothes, build and colouring, worked out on this Mac with Apple's Vision framework), as well as by where they were. When two people cross it stays with the one it was following. After losing sight it waits for that person and does not pick up whoever is nearest; the badge says "Lost them, looking" until they're back, and clicking a person on the picture follows them instead. It is not face recognition and stores nothing between runs. People dressed alike are harder to tell apart: then it carries on by position while they're in sight.

## Stage scan

**Engineer → Stage scan** (⇧⌘S), for before a service with everyone in place (rehearsal or soundcheck):

1. Each Canon camera that isn't on Live, tracking or held by another controller goes to a wide shot, and comes back afterwards. The wide shot is that camera's shot named **Stage** or **Wide** if it has one (worth making: frame the stage as tightly as covers everyone, so people are bigger in the picture). Otherwise it's where the camera points now, zoomed all the way out.
2. Churchfront Video finds the people in each wide shot and works out the shot that frames each one from that camera (waist up by default), from the camera's own angles and angle of view.
3. It shows a small picture of each person per camera. A letter marks its guess at the same person on another camera. Type a name or role under one and the others with that letter fill in; fix any it got wrong.
4. **Save shots and names** adds a shot per labelled person to each camera's row in the shot grid (replacing the last scan's; shots made by hand are kept, and marked `"auto": true` in the config file), and remembers each person's look. Under Track, **Follow by name** then follows that person wherever they are in the shot. Names last until Churchfront Video quits.

The shots are for where people stood during the scan. Claude can use `scan_stage`, `label_stage_scan` and `start_tracking` with `person`.

## Canon cameras take one controller at a time

Only one session controls a Canon camera at a time. If another controller (another
copy of Churchfront Video or Churchfront Cues, a Companion Canon connection, an RC-IP100) keeps
claiming the same cameras, the two trade control and the joystick seems broken.
Churchfront Video shows "waiting for control" when this happens; close the other one.

## Testing without hardware

`python3 Tools/fake_atem.py 9910 --cams` starts a pretend ATEM and three pretend
VISCA cameras, then
`CUEVIDEO_HOST=127.0.0.1 CUEVIDEO_FAKECAMS=127.0.0.1 CUEVIDEO_SELFTEST=1 CUEVIDEO_SNAPSHOT=<folder> "./Churchfront Video.app/Contents/MacOS/CueVideo"`
runs every command, prints the state after each, and writes screenshots. Self-tests
never write to the setup file. Never run the self-test against a switcher that is
live on a service.

Keys: 1 to 0 put that source-row tile on Next, Shift plus a number cuts it to Live,
Space cuts, Return fades, arrows move the camera on Next.

## License

Apache License 2.0 (see `LICENSE` and `NOTICE`). The bundled Figtree font is under the SIL Open Font License 1.1 (`Resources/OFL.txt`). The Churchfront name and logo are trademarks of Churchfront LLC and aren't covered by the license. Test with your own gear before using it in a service; it's provided as is.
