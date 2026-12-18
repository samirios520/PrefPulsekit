# PerfPulse

A static Swift library that adds a **draggable floating button** to your app. It shows live memory and FPS.
Tap it to open a panel with memory, CPU, FPS, battery, API timings, background/foreground behaviour, and a scalability tester.

## Install (Swift Package Manager)

Xcode → File → Add Package Dependencies → *Add Local…* and pick this folder (or push it to Git and use the URL).
The product is a **static library** (`.library(name: "PerfPulse", type: .static, ...)`). Requires iOS 13+, Xcode 15+.

## Use

```swift
import PerfPulse

func application(_ app: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    #if DEBUG   // never ship to the App Store
    var config = PerfPulseConfiguration()
    config.memoryWarningMB = 400
    config.ignoredHosts = ["analytics.example.com"]
    PerfPulse.shared.start(config)      // call BEFORE you create your URLSessions

    // Optional: scalability scenarios
    PerfPulse.shared.registerAPIScenario(name: "GET /feed", request: URLRequest(url: URL(string: "https://api.example.com/feed")!))
    PerfPulse.shared.registerScenario(PerfScenario(name: "Parse 5k items") { try await MyRepo.shared.loadAll() })
    #endif
    return true
}

// Time anything, drop markers
PerfPulse.shared.measure("Decode feed") { decode() }
await PerfPulse.shared.measureAsync("Sync") { await sync() }
PerfPulse.shared.mark("Checkout started")
```

## What each question maps to

| You want to check | Where | How it is measured |
|---|---|---|
| Memory | Overview | `phys_footprint` (jetsam number), peak, headroom (`os_proc_available_memory`), memory warnings |
| Performance | Overview | CPU (all threads), FPS and dropped-frame hitches via `CADisplayLink`, thermal state |
| Battery | Overview | Level, charging, drain %/h, Low Power Mode, thermal |
| API response time | Network | Every `URLSession` call: total time, TTFB, status, size, errors, p95, slow-call alerts |
| Background | Events + Network | Entered/returned events with memory/battery delta and network calls made while away. Sampling keeps running ~30 s in background |
| Scalability | Scale | Runs a scenario at 1→5→10→25 concurrency → p50/p95/p99, throughput, errors, memory growth, plus a verdict. Also stress tools (allocate memory, burn CPU) |
| Share results | Share button | Text report you can paste into a ticket |

## Build a distributable static library (.xcframework)

```bash
for SDK in iphoneos iphonesimulator; do
  xcodebuild archive -scheme PerfPulse -destination "generic/platform=$( [ $SDK = iphoneos ] && echo iOS || echo 'iOS Simulator')" \
    -archivePath build/$SDK SKIP_INSTALL=NO BUILD_LIBRARY_FOR_DISTRIBUTION=YES MACH_O_TYPE=staticlib
done
xcodebuild -create-xcframework \
  -library build/iphoneos.xcarchive/Products/usr/local/lib/libPerfPulse.a \
  -library build/iphonesimulator.xcarchive/Products/usr/local/lib/libPerfPulse.a \
  -output PerfPulse.xcframework
```
(If your scheme name differs, e.g. `PerfPulse-Package`, adjust it. Swift static libs need their `.swiftmodule` shipped too; SwiftPM is the simpler route.)

## Limits you should know

- **Network capture** works by proxying requests through an internal session. Captured requests bypass the URL cache and
  your own `URLSessionDelegate` (so certificate pinning won't run). If you pin certificates, set `captureNetwork = false`
  and call `PerfPulse.shared.record(metrics:task:)` from your delegate's `didFinishCollecting`.
- **Sessions created before `start()`** aren't captured. Background `URLSessionConfiguration.background` sessions aren't captured.
- **Battery** has 1% granularity and reads `-1` on the Simulator. Use a real device and let it run 10+ minutes for drain.
- **CPU** is summed across cores, so it can exceed 100%.
- **Scalability** here is a *client-side* view: how the app and the API behave with N parallel calls from one device.
  It cannot tell you how many users your backend can serve. Use a server load tool (k6, Gatling) for that.
- Compile-time `#if DEBUG` inside a static library reflects how the *library* was built, so guard `start()` in your app.

## Not yet verified

This was written without an Xcode toolchain available, so it hasn't been compiled or run on a device. Expect to fix a few small compile errors on first build.
