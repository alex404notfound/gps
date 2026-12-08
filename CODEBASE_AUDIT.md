# GPS codebase optimization audit

## December 8 follow-up

This pass reviewed the working tree on top of `30b9c88`, including the previous audit fixes. The December 7 findings below are the historical baseline.

| Finding | Change applied | Verification |
| --- | --- | --- |
| An idle connection scheduled a Swift timer every second to ask whether the native worker had failed. | The worker now signals its exit by closing a pipe. Swift watches the read descriptor on the transport queue and retrieves the failure once. An unexpected exit also ends the session. [Swift observer](App/Services/NativeLocationTransport.swift) · [Rust worker](Native/src/lib.rs) | With the production Swift transport and a local worker stand-in, 2.2 idle seconds produced zero failure polls. Each induced exit produced one notification. The test covered an exit before observer registration and 100 deliberate disconnect/reconnect cycles. |
| A worker exit during Connect could be discarded, and a late Reset completion could restart location verification after a disconnect. | The session accepts terminal failures during connection setup. Reset starts verification only after checking the updated session state. [Session](App/Core/LocationSession.swift) · [Reset](App/Model/AppModel.swift) | A Swift regression test forces failure during Connect. A separate host test holds Reset open, delivers a terminal failure, then releases a successful reply and checks the displayed notice and monitor. |
| Launch decoded the entire saved-places file on the main actor. An inaccessible directory could also look empty during load or backup, allowing a later edit to overwrite the original. | Loading runs on the storage actor as the first transaction. Edits wait for its result. Load and backup now distinguish a missing file from a permission error. [Launch and edit ordering](App/Model/AppModel.swift) · [File operations](App/Services/PlaceStore.swift) | Reading 8,000 favorites (950,021 bytes) took 12.0 ms median over 11 warm reads on this Mac. Saving immediately at launch preserved all 8,000 and appended the new favorite. Corrupt JSON remained intact through recovery. An unreadable directory reproduced the false-empty result before the fix and returned a permission error afterward. |
| A fresh signing refresh reloaded its own Keychain entry and parsed the profile again. An inaccessible entry triggered a portal request, and the prepared-profile reader used a smaller size limit than the validator. | Installation reuses the validated bytes and parsed profile. A failed Keychain read leaves the foreground retry available after unlock. The prepared and embedded profile checks share the validator’s 2 MiB limit. [Signing refresh](App/Model/RenewalModel.swift) | With a synthetic 2 MiB profile, the fresh install used zero prepared-profile reads. After a simulated install failure and locked read, the next unlocked retry installed the same bytes. The entire sequence used one portal fetch. Separate prepare/install and replacement of an oversized entry also passed. |
| The CI job declared its Cargo directory using `runner.temp` at job scope, where GitHub does not expose the runner context. | The toolchain step now exports the shared directory through `GITHUB_ENV`. [CI workflow](.github/workflows/ci.yml) · [GitHub context availability](https://docs.github.com/en/actions/reference/workflows-and-actions/contexts#context-availability) | Parsed the workflow and ran its environment export with temporary runner paths. Hosted CI verification remains open. |

### Build and test results

- 47 Swift core tests, 23 tunnel tests and 7 Python tests passed. The native suite passed 25 tests and ignored three. The host sandbox denied the IPv6 listener bind in one additional test. The tunnel run used the repository’s two interactive-test exclusions. Rust formatting, the generated Xcode project and publication checks passed.
- Both native iOS archives built. All app Swift sources compiled and linked into an arm64 iOS executable with cached package products. Xcode’s normal build stopped during package resolution because the SwiftPM manifest-cache directory was unwritable.
- **Deployment target aligned with Unicorn.** GPS now requires iOS 26.5 in Debug and Release, matching the minimum in the cached Unicorn device archive. The standalone native build defaults to the same minimum. [Unicorn dependency](Vendor/AnisetteKit/Package.swift) · [GPS deployment target](scripts/generate_xcode_project.py)
- The timing and idle-poll results are host measurements. Battery impact and live signing with LocalDevVPN on an iPhone remain unmeasured.

### Parallel fix review

| Finding | Change and verification |
| --- | --- |
| A connection failure could reach the app after a replacement connection began. A connected snapshot could also reach the app after the failure. | Bind failure callbacks to the connection attempt. A host test delayed a retired callback until a new session was monitoring location, then delayed a connected snapshot until after the current worker failed. The first delay left the new monitor running and the second preserved the current failure. [Session](App/Core/LocationSession.swift) · [App model](App/Model/AppModel.swift) |
| A delivered renewal could expire before the main-actor task submitted its fallback. | Schedule the fallback in the delivery callback on the main queue, before attaching the expiration handler or starting renewal. A host test triggered expiration as the handler was attached and observed a pending fallback and exactly one failure completion. [Scheduler](App/Services/RenewalScheduler.swift) |
| TCP checksum verification checked the checksum against the segment it received. | Add fixed IPv4 and IPv6 checksum values for segments with padded options and odd-length payloads. The fixture tests passed. A host allocation measurement confirmed that the builder went from two allocations to one at payload sizes of 0, 100 and 1,220 bytes. [TCP fixtures](Native/vendor/jktcp/src/packets.rs) |

Host checks also confirmed the saved-places byte limit and recovery, preservation of a working session after a failed setup edit, stale search rejection, verified renewal after a failed install and a locked Keychain read, and byte-for-byte HTTP/2 image framing and profile decoding with synthetic data.

This pass ran 48 Swift core tests, 23 tunnel tests, 25 native tests, 3 focused vendored transport tests and 7 tooling tests successfully. The sandbox blocked the native IPv6 loopback bind and the normal Xcode package build. Both native iOS archives built, and the app sources compiled in Swift 6 and linked against the cached packages. The linked arm64 executable reports a minimum OS of iOS 26.5.

## December 7 baseline

Reviewed `main` at `30b9c88` on December 7, 2026. The first change I would make is to saved-place persistence. I reproduced a successful save that the app's own loader rejected. The largest memory opportunity I found is in developer-image installation, where the native transport makes two extra copies of the entire image. Its impact on an iPhone still needs measurement.

## 1. Make every successful save readable on the next launch

**High priority · Reproduced on macOS using the app's actual store.** Every favorite or recent-place update rewrites the whole JSON collection. The writer accepts any encoded size. The reader loads the entire file into memory and then rejects anything over 1,048,576 bytes. After a load error, the app starts with empty arrays. Saving a new favorite or successfully setting a location can then overwrite the original collection. [PlaceStore.swift, load and save](App/Services/PlaceStore.swift#L15) · [AppModel.swift, launch](App/Model/AppModel.swift#L74) · [AppModel.swift, recent-place writes](App/Model/AppModel.swift#L335)

| Synthetic favorites | Encoded bytes | Save | Reload |
| ---: | ---: | --- | --- |
| 1,000 | 126,805 | Succeeded | 1,000 favorites |
| 8,000 | 1,022,021 | Succeeded | 8,000 favorites |
| 9,000 | 1,149,909 | Succeeded | Rejected |

The test used a temporary Application Support directory, short names, distinct valid coordinates, a fixed timestamp and no recents. The threshold depends on encoded bytes, so longer names reach it sooner.

**Proposed change.** Apply one byte budget to both reading and writing. Check a proposed save before replacing the last readable file or committing the edit in the UI. Preserve existing oversized files and provide a recovery path before allowing another save. For responsiveness, move JSON encoding and atomic writes off the main actor through one ordered writer. Adding a favorite, deleting one and tapping Set can otherwise each write the full collection on the UI thread. [Favorite edits](App/Model/AppModel.swift#L150) · [Persistence call](App/Model/AppModel.swift#L569)

**Verify.** Round-trip files immediately below and at the limit, then reject a save one byte over it while preserving the previous bytes. Start with an oversized file from an older build and confirm that tapping Set cannot erase it. Time rapid add, delete and Set operations near the limit and check the final persisted order after relaunch.

## 2. Remove whole-image copies during developer-image installation

**High priority for peak memory · Confirmed in source.** When the developer image is missing, GPS loads four asset files into byte vectors. The installer clones all four into its request. The transfer layer then makes another whole-payload copy before the HTTP/2 sender splits it into 16 KiB frames. During the image transfer, an image of size *N* therefore has three full-size buffers in this path, before frame buffers and other assets. The already-mounted path returns before loading any asset files. [Mount check](Native/src/lib.rs#L716) · [Asset loading](Native/vendor/idevice/src/services/cryptexd/assets.rs#L44) · [Request construction](Native/vendor/idevice/src/services/cryptexd.rs#L465) · [Transfer copy](Native/vendor/idevice/src/xpc/mod.rs#L285) · [HTTP/2 framing](Native/vendor/idevice/src/xpc/http2/mod.rs#L137)

**Proposed change.** Transfer ownership of the loaded vectors into the request and let the frame sender borrow the payload. This removes two full-image allocations from the GPS path without changing the on-wire format. Keeping a borrowed helper or compatibility entry point would preserve existing callers of the vendored API.

**Verify.** Send a large synthetic payload through an in-memory transport with a small flow-control window and compare the received bytes, transfer order and end-of-stream markers. On the same iPhone and image version, compare peak memory and elapsed time on a required mount. Check an already-mounted connection separately.

## 3. Give stalled connections a shorter deadline than image installation

**Medium priority · Affects failure latency.** Swift always supplies an assets directory. Its presence selects a 180-second deadline for the entire connection sequence, including pairing and service discovery, before GPS knows whether an image is needed. The initial TCP dial has a five-second bound, but an accepted socket that stalls in a later handshake can consume the longer budget. This does not add a fixed delay to successful connections. [Swift entry point](App/Services/NativeLocationTransport.swift#L8) · [Timeout constants](Native/src/lib.rs#L40) · [Connection stages](Native/src/lib.rs#L688) · [Worker deadline](Native/src/lib.rs#L879)

**Proposed change.** Give initial connection and service discovery their own deadline, and reserve the longer allowance for an actual image installation. Derive the outer Swift-facing wait from the same stage budgets so a valid install can finish. Preserve the current identity checks and fallback rules.

**Verify.** Use a fake transport and a controlled clock for a stalled handshake, a normal already-mounted connection and a slow successful mount. Check time to failure, worker cleanup and a successful retry. Measure successful connection latency separately from failure latency.

## 4. Resume a prepared signing refresh after a temporary VPN failure

**Medium priority · Saves network work on retries.** A full refresh downloads and validates a profile, saves it in Keychain, then tries to install it. If the install fails, the prepared profile remains available. The dedicated “Install prepared” action can use it, but the next automatic refresh calls prepare again and repeats the Apple account, team, certificate, App ID and profile requests. [Full refresh and automatic trigger](App/Model/RenewalModel.swift#L113) · [Prepare and install](App/Model/RenewalModel.swift#L173) · [Portal requests](App/Services/RenewalAppleAccount.swift#L188) · [Shortcut entry points](App/Intents/RenewalIntents.swift#L20)

**Proposed change.** On a due automatic retry, try the saved candidate first if it still matches the current build and paired device, passes the existing checks and extends expiry beyond the renewal window. Fetch a replacement when the candidate is absent, stale or incompatible. A temporary local connection failure should keep a usable candidate available. Keep explicit preparation available to request a fresh download.

**Verify.** Simulate successful preparation, failed local installation and a retry after the VPN returns. Expect one portal download across both attempts and update the displayed expiry only after exact device readback. Cover a changed device, expired candidate and inaccessible Keychain item as separate cases.

## Smaller changes worth making

| Priority | Finding and proposed change | How to verify |
| --- | --- | --- |
| Quick win | **Remove an unused launch-time profile read.** `AppModel` loads and parses the embedded profile solely to assign `profileExpiration`, which has no consumer. The renewal card already uses the renewal model's cached reference. Remove the unused property and reader, then regenerate the Xcode project if the source file is removed. [Launch read](App/Model/AppModel.swift#L77) · [Reader](App/Services/ProvisioningStatus.swift#L6) · [Renewal cache](App/Model/RenewalModel.swift#L32) · [Displayed date](App/UI/RenewalCard.swift#L12) | Count embedded-profile reads on cold launch. Compare the displayed date for embedded-only, previously renewed and missing-profile cases. |
| Medium | **Coalesce foreground renewal status reads.** Scene activation and the renewal card can both call `reload()`. Each call reads and decodes the account record and loads the prepared profile just to set a Boolean. Share overlapping reloads, move the synchronous pending-profile read off the main actor and preserve the first successful unlocked read that migrates older records. [Foreground](App/Model/AppModel.swift#L386) · [Renewal card](App/UI/RenewalCard.swift#L77) · [Reload](App/Model/RenewalModel.swift#L50) · [Keychain migration](App/Core/BackgroundKeychainItem.swift#L24) | Count reads during activation and opening App Access. Confirm a locked read can retry after unlock and an older result cannot overwrite a newer sign-in or install outcome. |
| Medium | **Build diagnostics once per content change.** Setting `statusMessage` schedules a complete UTF-8 snapshot even though the exported text does not include that field. The writer already merges disk writes, but formatting happens first on the main actor. The diagnostics card also asks for the full text up to four times per evaluation, and event-only changes are excluded from observation. Publish one observable snapshot when its actual inputs change and reuse it for display, sharing and export. [Triggers](App/Model/AppModel.swift#L18) · [Formatting](App/Model/AppModel.swift#L90) · [Export](App/Model/AppModel.swift#L614) · [Card](App/UI/AppAccessView.swift#L164) | Count renders and disk writes during a burst of Set and Reset events. A status-only edit should produce zero new snapshots. An event-only change should appear in the card, share text and background flush. |
| Low | **Reuse Rust build artifacts within the CI job.** The native and tunnel test steps run consecutive Cargo commands against separate manifests. Their default target directories are separate. Set one job-scoped `CARGO_TARGET_DIR` so matching dependency builds can be reused. [CI test steps](.github/workflows/ci.yml#L29) · [Native dependency](Native/Cargo.toml) | Compare total time for the two Rust steps on otherwise equivalent clean runners, along with the number of compiled crates and test counts. Cargo can still rebuild dependencies with different versions or features. |

## Six additional opportunities

### Stop background location monitoring when the connection is known to be unusable

**Highest battery priority to verify on an iPhone.** After Set, GPS can continue receiving location updates while another app is open. On the Lockdown connection, the heartbeat task already reports a terminal failure. The native worker checks that report only when it receives Set or Reset. Bringing GPS back to the foreground does not check the session either. If the user stays in Maps, GPS can keep its monitor running and show the session as connected after the worker already knows it will reject the next command. [Heartbeat failure reporting](Native/src/lib.rs#L394) · [Command loop](Native/src/lib.rs#L923) · [Foreground handling](App/Model/AppModel.swift#L386) · [Monitor shutdown](App/Services/LocationMonitor.swift#L101)

**Proposed change.** Deliver the existing terminal failure to the app as a single event. Release the failed session, stop its location monitor, and show that reconnection is needed. Associate the event with its session so a late failure from an old connection cannot stop a new one. Keep the last accepted location visible as historical information. Losing the connection does not confirm a reset.

**Verify.** Simulate heartbeat loss after an accepted Set, with no further user input. Confirm one disconnect notification, stopped location updates, and no implicit reset. Repeat with a healthy connection across app switches, then with an old failure arriving after reconnect. On an iPhone, measure the time from reported failure to the last location callback.

### Render only the favorites the user can see

**Highest UI priority for large collections.** The Location screen places every favorite in an eager stack inside a scroll view. Each row formats latitude and longitude to five decimal places. An 8,000-place collection already fits within the current storage limit in the fixture above. Opening the Location tab brings that list into the same view as the map and Set button. [Scroll view](App/UI/LocationView.swift#L17) · [Favorites stack](App/UI/LocationView.swift#L332) · [Row label](App/UI/LocationView.swift#L382) · [Coordinate formatter](App/Core/Models.swift#L17)

| Coordinate labels formatted | Median time on this Mac |
| ---: | ---: |
| 20 | 0.24 ms |
| 1,000 | 11.22 ms |
| 8,000 | 82.38 ms |

The benchmark called the existing `Coordinate.formatted` in an optimized Swift executable and consumed every result. Each median covers seven runs after one warm-up. These measurements cover formatting alone. Actual iPhone screen and scrolling times still need a UI trace.

**Proposed change.** Make individual favorite rows lazy within the existing scroll view, retaining their saved IDs, order and delete controls. Keep the five visible recent places simple. **Verify** by tracing first display, scrolling and row creation with 20, 1,000 and 8,000 favorites. Check that picking or deleting a row still acts on the correct place after scrolling.

### Eliminate one allocation per outgoing TCP segment

**Small, measurable transport change.** The TCP builder initializes the checksum field to zero. Its private checksum routine immediately copies the whole segment to zero those same two bytes again. A counting allocator around the current host build of `TcpPacket::create` recorded two allocations for each of three IPv6 payload sizes. With a 1,220-byte payload and no TCP options, building a 1,240-byte segment allocated 2,480 bytes in total. The zero-byte and 100-byte payloads showed the same pattern. [Packet construction](Native/vendor/jktcp/src/packets.rs#L575) · [Checksum copy](Native/vendor/jktcp/src/packets.rs#L647) · [Tunnel send path](Native/vendor/jktcp/src/adapter.rs#L880)

**Proposed change.** Compute the checksum directly over the constructed buffer before filling in the checksum field. **Verify** byte-for-byte output against independent IPv4 and IPv6 checksum fixtures, including an odd-length payload and padded TCP options. Repeat the allocation count and measure bulk transfer CPU separately. A lower allocation count alone does not quantify battery savings.

### Three smaller changes

| Opportunity | Proposed change and verification |
| --- | --- |
| **Keep the foreground renewal cooldown across app launches.** The six-hour throttle lives in memory. If a renewal is due and fails, reopening a terminated app can immediately repeat the same attempt. [Throttle](App/Model/RenewalModel.swift#L151) · [Foreground caller](App/Model/AppModel.swift#L390) | Persist the last automatic attempt for the current setup. Clear it when the account, setup or reference profile changes. Keep manual refresh and the scheduled background attempt available. With a fake clock, check a relaunch inside six hours, a retry after six hours and an immediate user-requested retry. |
| **Move installed profile bytes out of the decoded response.** After a renewal, the native library reads back installed profiles to confirm an exact match. The decoder already owns each byte vector, but the loop copies each vector into a new allocation. [Profile decoding](Native/vendor/idevice/src/services/misagent.rs#L187) · [Size limits and exact readback](Native/src/lib.rs#L839) | Consume each data value with `into_data()`, preserving response validation and existing limits. Test multiple synthetic profiles with the exact match last, plus a malformed entry. Count copied bytes as the total response size grows. |
| **Update the map camera once per selection.** Choosing a search result or a saved place calls `focus` explicitly, then calls a field-sync helper that focuses on the same coordinates again. Both assignments request a 0.35-second animation. [Saved-place selection](App/UI/LocationView.swift#L368) · [Search selection](App/UI/LocationView.swift#L453) · [Field sync](App/UI/LocationView.swift#L477) | Remove the redundant explicit focus from those two callers. Verify one camera assignment for search and saved-place selections. Also check map taps, typed coordinates and tab re-entry, which use different paths. |

## Follow-up on connection setup, map search and background renewal

### Preserve a working connection when a setup edit fails to save

**Reproduced on the Mac.** With GPS connected and location monitoring active after Set, I edited the Device IP and made the Keychain write fail. The stored and displayed IP both stayed at the old address, but the session became disconnected and monitoring stopped. Both address edits and setup imports call `storeSetup`, which stops monitoring and disconnects before attempting the write. Recovering from a storage error therefore also costs the user a reconnect. [Address editor](App/UI/AppAccessView.swift#L145) · [Setup import](App/Model/AppModel.swift#L169) · [Order of operations](App/Model/AppModel.swift#L451)

**Proposed change.** Validate and save the replacement under the existing operation guard while the current session is intact. Once the save succeeds, retire the old session and switch the model to the saved setup. If teardown reports an error after the save, keep the displayed configuration consistent with the stored one and report the session state separately.

**Verify.** Start with an accepted Set. Inject a write failure during an address edit and an import, then confirm the old connection can still perform Reset. For a successful replacement, confirm one disconnect, stopped monitoring and the new host on relaunch.

### Keep an earlier signing retry when GPS relaunches

**Reproduced with a fixed clock.** GPS submits a background request at launch. Once a profile is due, the schedule helper returns 12 hours after the current time. Apple replaces a pending request when another is submitted for the same task. A later launch can therefore push the earliest background opportunity past expiration if foreground renewal also fails. [Launch submission](App/GPSApp.swift#L8) · [Request submission](App/Services/RenewalScheduler.swift#L20) · [Date calculation](App/Core/RenewalSchedule.swift#L9) · [Apple’s submission behavior](https://developer.apple.com/documentation/backgroundtasks/bgtaskscheduler/submit(_:))

| With the same profile expiring at hour 18 | Earliest requested start |
| --- | --- |
| First launch at hour 0 | Hour 12, six hours before expiry |
| Relaunch at hour 8 while the first request is pending | Hour 20, two hours after expiry |

**Proposed change.** Keep the earlier pending request for the same profile. After a delivered attempt fails, schedule a fresh retry. After verified renewal, schedule against the new expiration. **Verify** repeated launches, a consumed request, a successful renewal and disabling automatic renewal. The table gives eligibility times. iOS chooses the actual delivery time.

### Discard search results when the user changes or clears the query

**Reproduced with a delayed search response.** I submitted “Seattle,” changed the field to “Portland,” then released the Seattle response. GPS displayed the Seattle result. Clearing the field during the same sequence also displayed Seattle. Selecting a map pin before releasing the response correctly discarded it. The text field writes directly to `searchQuery`. Submitting a search or selecting a place invalidates the old request, but editing the field leaves it current. [Search field and results](App/UI/LocationView.swift#L69) · [Response handling](App/Model/AppModel.swift#L99) · [Selection handling](App/Model/AppModel.swift#L138)

**Proposed change.** When the normalized text changes, cancel the active search, invalidate its generation and clear results and status belonging to the old query. Keep the existing submit-to-search behavior. **Verify** the two edit cases above, edits after results are already visible, and a second submission whose response arrives before the first. A late response must leave the current query’s results and loading indicator intact.

### Schedule the next background retry before starting renewal work

**Reproduced at the scheduler boundary.** I held a simulated native profile install open and fired the background task’s expiration handler. The task immediately reported failure once. At that point it had submitted zero follow-up requests. The scheduler submitted the next request only after I released the native call. If iOS suspends the app in between, scheduling the next retry depends on the process running again. The native operation has a 60-second timeout and the Swift queue bridge does not interrupt an in-flight call on task cancellation. [Background handler](App/Services/RenewalScheduler.swift#L7) · [Expiration and completion](App/Services/RenewalScheduler.swift#L71) · [Queue bridge](App/Services/NativeProfileTransport.swift#L65) · [Native timeout](Native/src/lib.rs#L1139)

**Proposed change.** Submit the fallback retry as soon as a background request is delivered and renewal is enabled. A verified install can replace that request using the new expiration. Keep completion single-shot and preserve exact device readback before recording a successful install. **Verify** expiration before installation, during readback and after success. Check that a follow-up request already exists at expiration, that disabling renewal cancels it, and that a late result cannot trigger a second completion.

**How these checks ran.** The host harness used the app model’s search and setup methods, the real location-session actor, and controlled search, storage, transport and monitor implementations. SwiftUI observation was omitted. The scheduling example ran the production date function with a fixed clock. The expiration check used the production scheduler callback and profile queue bridge with a fake task scheduler, renewal driver and native call. Device suspension, MapKit latency and iPhone energy use still need device measurements.

## Verification baseline

| Check run on this revision | Result |
| --- | --- |
| Swift package tests | 44 passed. The package exercises `App/Core`. UI, services and app-model orchestration need separate coverage. |
| Python tooling tests | 7 passed. |
| Generated Xcode project and publication checks | Both passed. |
| Rust native library | 22 passed, 3 ignored by the suite. One IPv6 loopback test could not bind its local listener because the execution environment denied the operation. |
| Vendored TCP transport | 21 passed, including the idle-wakeup and retransmission tests. The two interactive TUN tests were excluded using the repository's CI command. |

The review followed the Swift app and Shortcuts entry points, native connection and image-transfer paths, saved data, and build tooling. Vendored code was inspected along those paths. The saved-place results are host measurements. iPhone peak memory, UI latency, battery use and portal latency remain unmeasured. The existing idle-tunnel and reset-sampling tests give a baseline for future device measurements. [Transport test guidance](Native/vendor/jktcp/PATCHES.md) · [Location and renewal policy tests](Tests/GPSCoreTests/EnergyPolicyTests.swift)
