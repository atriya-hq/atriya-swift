# Atriya for iOS and macOS

App analytics and crash reports for SwiftUI and UIKit/AppKit apps, sent to your
Atriya backend. iOS 16+, macOS 13+, watchOS 9+ and visionOS 1+ (crash reports
and the other diagnostics need MetricKit, which watchOS doesn't have).

- **Usage:** active users, sessions and time in the app, screens, retention
- **Your events:** e.g. `timer_started`, optionally with a value (counts as revenue)
- **Versions and devices:** app version, OS version, device model
- **Crashes and hangs:** via Apple's MetricKit, with the stacks of all threads –
  with functions, files and lines once you upload the dSYMs
- **More diagnostics:** CPU and disk write exceptions and slow launches, also with
  their stacks, and per day how often the app ended and why (app exits)
- **Privacy:** an anonymous install ID instead of the advertising ID, so no
  tracking prompt; `Atriya.optOut()` stops recording and forgets the IDs; an
  [anonymous mode](#anonymous-mode) keeps nothing on the device at all

Screens count like pageviews, so sessions, funnels, goals and retention in the
dashboard work for apps the same way as for websites.

## Setup

1. In the Atriya dashboard, open your project → Settings → Platforms and add an
   **iOS app**, **Mac app** or **Watch app**. Copy its key. An Apple Watch app gets
   a key of its own, so its users and screens stay apart from the iPhone app's.
2. Add the package to your app: in Xcode choose File → Add Package
   Dependencies…, enter `https://github.com/atriya-hq/atriya-swift` and add the
   `Atriya` library to your app target. In a `Package.swift`:

   ```swift
   .package(url: "https://github.com/atriya-hq/atriya-swift", from: "0.2.0")
   // in your target's dependencies:
   .product(name: "Atriya", package: "atriya-swift")
   ```

   0.2.0 needs an Atriya server from the release that goes with it: one that
   takes diagnostics of up to 32 KB and the `app_exits` event. An older server
   takes 8 KB per event, refuses the larger crash reports and doesn't know app
   exits.

3. Start the SDK early:

```swift
import Atriya
import SwiftUI

@main
struct SimpleTimeApp: App {
    init() {
        Atriya.start(apiKey: "atr_pk_…", baseURL: URL(string: "https://intern.atriya.io")!)
    }

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
```

`baseURL` is the address of your Atriya server – the same one the dashboard
runs on. Apps talking to a local backend over plain HTTP need
`NSAppTransportSecurity` → `NSAllowsLocalNetworking` in their Info.plist.

## Recording

```swift
// Screens – once per appearance
TimerView().atriyaScreen("Timer")       // SwiftUI
Atriya.screen("Timer")                  // anywhere else

// Your own events
Atriya.track("timer_started", properties: ["project": "Website", "billable": true])
Atriya.track("pro_upgrade", value: 29.99)

// Handled errors show up next to crashes – as domain, code and type only
Atriya.track(error: error)

// Link the install to an account; call reset() on logout
Atriya.identify(userId: user.id, email: user.email, name: user.name)
Atriya.reset()
```

Recorded automatically: `app_install`, `app_update` (both not in anonymous
mode), `app_open` (after at least a minute in the background) and
`app_background` with the seconds spent in the foreground.

`track(error:)` sends the error's domain and code (`NSURLErrorDomain -1001`)
and its type, nothing else: messages and `userInfo` often hold file paths with
user names, addresses with tokens or a Swift enum's associated values. Pass
what helps – and is safe to send – as `properties`.

Texts are cut to what the backend accepts (event names and user IDs to 256
characters, paths to 2048), properties to 8 KB of JSON (long texts shortened,
the largest values left out), and numbers JSON can't hold – NaN, infinity –
are left out, so a single odd value never holds up the rest.

Visitors count every event, so an app shows up even before it marks a single
screen; screens add the screen views and which screens are used. After
`identify`, every event moves the user's “last seen” forward.

## Anonymous mode

```swift
var options = Atriya.Options()
options.anonymous = true
Atriya.start(apiKey: "atr_pk_…", baseURL: URL(string: "https://intern.atriya.io")!, options: options)
```

For apps that measure without asking. In the EU, storing an identifier on the
device or reading it back needs consent (Art. 5(3) ePrivacy Directive, § 25
TDDDG in Germany) – an install ID included. In anonymous mode the SDK keeps
nothing on the device:

- no install ID and no user ID; `identify` is ignored
- no `app_install` or `app_update`, which would need the last version on disk
- events that couldn't be sent stay in memory instead of the caches directory
- an install ID, user ID or waiting events from an earlier launch without
  anonymous mode are deleted on start
- crash reports leave out the message of an Objective-C exception
  (`exceptionMessage`, since 0.2.1): it is free text from whatever raised the
  exception, and Core Data, for one, writes the values of an object into it.
  Its name and class still go along

The batches say they are anonymous. The backend then tells devices apart for
one UTC day only, with a hash of a daily random salt, the IP address, the
User-Agent and the device model – the same way it counts visitors of cookieless
websites. It keeps the country but not region and city, and neither the
User-Agent nor a user ID.

What you get: active devices, opens and time in the app per day, screens,
events, versions, devices, countries, crashes, hangs, the other diagnostics and
app exits. What you don't: installs (take them from App Store Connect),
retention and unique users over more than a day. Crash-free figures count
device-days.

For 7 and 30 days the dashboard then shows the users of an average day, and
the versions as devices per day – a sum over the days would count a daily user
once per day.

The opt-out still applies and is the one thing the SDK stores – only once the
user turns recording off.

## Crash symbolication

The stacks of crashes, hangs and the other diagnostics arrive as offsets into
your binaries. Upload the debug symbols (dSYMs) of each release build, and the
dashboard shows the functions, files and lines – including inlined calls –
instead.

1. In the Atriya dashboard, open your project → Settings → **Debug symbols**
   and create an upload key (`atr_sk_…`). Keep it secret: unlike the app's
   key, it doesn't belong into the app.
2. After a release build, upload its dSYMs:

   ```sh
   ATRIYA_UPLOAD_KEY=atr_sk_… \
     .build/checkouts/atriya-swift/Scripts/upload-symbols.sh path/to/MyApp.app.dSYM
   ```

   Xcode keeps the package in DerivedData:
   `…/SourcePackages/checkouts/atriya-swift/Scripts/upload-symbols.sh`. The
   script takes `.dSYM` bundles or folders containing them, such as an
   `.xcarchive`, and sends the demangled Swift names along – that part needs a
   Mac with Xcode. `ATRIYA_URL` points it to your server
   (`https://intern.atriya.io` by default).

To upload with every build, add a Run Script phase after linking with
`"${BUILD_DIR%/Build/*}/SourcePackages/checkouts/atriya-swift/Scripts/upload-symbols.sh"`,
`ATRIYA_UPLOAD_KEY` as a build setting and these input files, so Xcode runs it
once the dSYM exists:

```
${DWARF_DSYM_FOLDER_PATH}/${DWARF_DSYM_FILE_NAME}/Contents/Resources/DWARF/${TARGET_NAME}
${DWARF_DSYM_FOLDER_PATH}/${DWARF_DSYM_FILE_NAME}/Contents/Info.plist
```

Debug builds have no dSYM and are skipped; a failed upload is a warning, not a
failed build. Only release builds need `DEBUG_INFORMATION_FORMAT =
dwarf-with-dsym` – Xcode's default.

## How it works

Events are queued and sent in batches – up to 100 events and 400 KB – every 15
seconds, when 30 are waiting and when the app goes to the background; apps
that keep running in the background (location, workouts, audio) send at most
once a minute there. Each event carries `offsetMs`, the time between the event
and the upload, so the server places it correctly even if the device clock is
wrong, and an `id` that stays the same on every attempt. Undelivered events and
`identify` calls are written to `Caches/<bundle ID>/io.atriya/` (one file per
key) and sent on the next launch; once delivered, they are removed from that
file too. MetricKit's reports are the exception: they stay in memory until
sent and are never written to the device.

When the backend can't be reached or answers with an error, the SDK pauses:
15 seconds after the first failure, doubling up to 10 minutes, each time with
random jitter, so a server coming back isn't hit by every device at once. A
`Retry-After` from the server wins, up to a day – e.g. when the platform used up
its daily allowance and the server asks to wait until UTC midnight; the events
stay queued meanwhile. `Atriya.flush()` respects the pause as well.

MetricKit delivers crash reports on the next launch after a crash, the other
diagnostics and the app exits at most once a day. They are recorded at the
time they happened, without the screen open when they arrive. Stack frames are
sent as `Binary +offset`, with the UUID of each binary, so the backend can
match them to the uploaded dSYMs. A report takes up to 32 KB, filled in this
order until the next part doesn't fit: the crashed or hanging thread (up to 512
frames), the main thread (256), the other threads running the app's own code
in its executable or frameworks (64 each), the rest (their top 5 frames). What
is left out is counted, not cut silently. Sampled stacks (hangs, CPU and disk
writes, launches) follow the path most samples took.

`Options.reportCrashes = false` turns all of it off, app exits included.

## What 0.2.0 sends in addition

0.1.5 sent 25 frames of the crashed or hanging thread. 0.2.0 sends more of each
report and more kinds of report, all from Apple's MetricKit.

**Every diagnostic** – an `error` event, as before for crashes and hangs:

| Property | Content |
|---|---|
| `kind` | `crash`, `hang` (as before), `cpu`, `disk`, `launch` (new) |
| `frames` | the thread the report is about (the crashed or hanging one): up to 512 frames (was 25), innermost first |
| `framesOmitted` | how many frames of that thread were left out |
| `crashedThread` | which of the threads that is (its number) |
| `threads` | the other threads, each with `number`, `frames` (as above), `main` for the main thread and `omitted` |
| `threadsOmitted` | how many threads were left out |
| `binaryImages` | UUID and name of each binary in `frames` and `threads` (was: in `frames`) |
| `appBinaries` | the names of the app's own binaries among them |
| `isTestFlightApp` | whether the app came from TestFlight (iOS 17+) |

A frame is the name of a binary (the app, one of its frameworks, a system
library) and an offset into it: `SimpleTime +0x1a2b3c`.

**Crashes** in addition:

| Property | Content |
|---|---|
| `terminationReason` | the system's reason, up to 1000 characters (was 500) |
| `exceptionName`, `exceptionClass`, `exceptionMessage` | an uncaught Objective-C exception (iOS 17+): its name (`NSRangeException`), class and message, up to 500 characters each – the message not in anonymous mode (since 0.2.1) |
| `virtualMemoryRegionInfo` | for a bad access, where in memory it went, up to 500 characters |

**CPU exceptions** (new; the system ends an app that uses too much CPU in the
background), named `CPU: 90 sec`: `totalCPUTime` and `totalSampledTime`.
**Disk write exceptions** (new), named `Disk writes: 1073.76 MB`:
`writesCaused`. **Slow launches** (new, not on the Mac), named `Slow launch:
4320 ms`: `launchDuration`. The values are as MetricKit writes them.

**App exits** – a new event `app_exits`, at most once a day, without a name:

| Property | Content |
|---|---|
| `appVersion`, `appBuildVersion`, `osVersion`, `deviceType` | app and device, as with crashes |
| `from`, `to` | the period it covers (ISO 8601) |
| `foreground` | how often the app ended on screen: `normal`, `memoryLimit`, `badAccess`, `abnormal`, `illegalInstruction`, `watchdog` |
| `background` | how often it ended off screen: `normal`, `memoryLimit`, `cpuLimit`, `memoryPressure`, `badAccess`, `abnormal`, `illegalInstruction`, `watchdog`, `suspendedWithLockedFile`, `backgroundTaskTimeout` |

Counts of zero are left out; a period without exits sends nothing.

All of it is technical data about the app:

- **No personal data.** Stacks are names of binaries and offsets, and the
  texts come from the system. UUIDs in them – they name the user's persona on
  the device and the app's container – and user folders on the Mac are
  replaced. One thing to keep in mind: `exceptionMessage` is whatever the code
  that raised the exception wrote into it – also Apple's frameworks: Core Data
  describes an object with its values. MetricKit doesn't redact it, so don't
  put personal data into exception reasons; in anonymous mode it isn't sent
  (since 0.2.1).
- **In anonymous mode** these events carry neither an install ID nor a user
  ID, like every event, and aren't linked to a user.
- **Without anonymous mode** they carry the install ID and – once your app
  called `identify` – the user ID, like all other events.
- **Nothing is stored on the device:** reports and app exits wait in memory
  until they are sent, in every mode. (0.1.5 wrote a crash report that wasn't
  sent yet into its queue file, outside anonymous mode.) To tell the app's own
  code from the system's, the SDK reads the names of the executable and the
  frameworks in the app's bundle; it keeps nothing of that either.

In App Store Connect this is crash data (crashes, app exits) and performance
data (hangs, CPU, disk writes, launches) for app functionality; the privacy
manifest already declares both.

## Privacy

The package ships a privacy manifest (`PrivacyInfo.xcprivacy`), so Xcode's
privacy report for your app lists what Atriya collects:

| Data | Purpose | Linked |
|---|---|---|
| Product interaction: screens, events, app opens | Analytics | no |
| Device ID: the anonymous install ID | Analytics | no |
| Coarse location: country, region and city, derived by the backend from the IP address | Analytics | no |
| Crash data (crashes, app exits) and performance data (hangs, CPU and disk write exceptions, slow launches) | App functionality | no |
| Other diagnostic data: app version, OS version, device model, handled errors | Analytics, app functionality | no |
| User ID, email address and name – only what you pass to `identify` | Analytics | yes |

None of it is used for tracking. The first rows aren't linked to the user's
identity – unless you call `identify(userId:…)`: then answer "linked" for them
in App Store Connect too. If your app never calls `identify`, leave out the
user ID, email address and name there.

In anonymous mode there is no device ID, and the location narrows to the
country. The manifest can't know the mode and still lists the device ID;
declare in App Store Connect what your app actually sends.

The only API that needs a declared reason is `UserDefaults` (`CA92.1`): it
keeps the install ID, the user ID and the opt-out – in anonymous mode only the
opt-out. Install ID, user ID and the last app version are kept per server and
key, so a debug build with a test key and the release build, or two keys in one
app, share none of them; the opt-out holds for all. What an earlier version
kept moves to the first key that starts after the update.

`Atriya.optOut()` stops recording and is remembered across launches, also when
called before `start`. Offer it as a switch in your app's settings. Events
recorded before it are dropped, not sent, and the install and user ID are
deleted – opting in again counts as a new install. If your app syncs its
settings between devices, sync `Atriya.optOutKey` (a key in the standard user
defaults) with them, and the opt-out applies on every device.

`Atriya.deleteLocalData()` deletes everything the SDK keeps on the device –
IDs, the last app version, waiting events and `identify` calls – for your
app's "Delete All Data". The opt-out stays as it is.

## Development

```sh
swift test
ATRIYA_KEY=atr_pk_… swift run AtriyaDemo   # a few events from the command line
```

`Examples/AtriyaDemoApp` is a small iOS app for the Simulator; see its
`project.yml` for build instructions (requires XcodeGen).

## License

MIT, see [LICENSE](LICENSE).
