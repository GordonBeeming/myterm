# iPhone and iPad companion

The companion connects to a running MyTerm app through a hosted or self-hosted HTTPS relay. Each Mac owns its terminal processes and workspace state. Closing MyTerm, sleeping the Mac, or losing its connection makes that host unavailable. The relay does not run replacement shells.

The app supports iOS and iPadOS 26 or later. Builds use the iOS 27.1 SDK or newer so iPhone Duo can fill the inner and outer displays, including the system's vertical navigation bars. The main Mac and workspace navigation uses a native split view, which collapses on the outer display and keeps its sidebar on the regular-width inner display. Custom terminal splits avoid active fold regions while preserving the Mac's saved proportions when the device is flat.

## Pair after a hosted relay upgrade

Development builds offer the Development, Beta and Production relays. The macOS Beta and TestFlight builds offer Beta and Production. Stable macOS offers Production. All builds also support self-hosted relays. Before switching a Mac linked to Beta over to Stable, sign in or create an account on the Production relay and pair your mobile devices there.

The Mac can open workspaces and terminals before relay setup. Once your hosted relay upgrades, open **Settings → Companion** on your Mac and select your relay. Use **Create an account** for your first passkey on the new relay, or **Sign in** if you already created one. An account on the earlier relay cannot sign in to the replacement.

1. On the iPhone or iPad, open **Add Mac**. Choose the same relay and select **Sign in with a passkey**.
2. Share the approval request with your Mac. Paste it into **Pair a device** in MyTerm and select **Approve device**.
3. Scan the approval in the Companion or paste it into the requesting device. Repeat with each iPhone or iPad.
4. After the new connection works, remove the old pairing from **Manage Mac**. Browser data shared with the current pairing stays on the device.

The existing self-hosted Go relay continues to use the legacy pairing QR code. Operators of the new Cloudflare relay can follow its [deployment guide](../Services/relay-cloudflare/README.md).

### Open a Rust terminal with the Mac app closed

Start with a running MyTerm server whose enrollment and relay activation are complete. In Companion, open **Add Mac → Connect to a MyTerm server** and sign in to the same Cloudflare relay account.

In MyTerm on the Mac that runs the server, paste the device request into **Settings → Companion**, enter the eight-digit code, choose the server's enrollment state folder, and select **Approve Companion**. After approval, open **MyTerm servers** in Companion and select the existing terminal. You can quit the Mac app while the MyTerm server keeps running.

## Build and test

Use Xcode 27.1 or newer with its matching Metal component. CI pins Xcode 27.2 on GitHub’s macOS 27 runner, which includes the iPhone Duo simulator and iOS 27.2 runtime. Check the selected installation with: [GitHub runner inventory](https://github.com/actions/runner-images/blob/xcode-27-arm64/20261123.0387/images/macos/xcode-27-arm64-Readme.md)

```sh
bash script/verify_companion_toolchain.sh 27.1
```

If Xcode reports a missing Metal component, install it with `xcodebuild -downloadComponent MetalToolchain`. After upgrading Xcode, finish its component setup before running simulator tests. Changing `DEVELOPER_DIR` for one command allows a particular installation to be used without changing the machine's default selection.

The checked-in Xcode project is generated from `Companion/project.yml`. After changing that definition, regenerate it with:

```sh
xcodegen generate --spec Companion/project.yml --project Companion
```

For a physical device, copy `Companion/Support/Local.xcconfig.example` to `Companion/Support/Local.xcconfig` and set `TEAM_ID` to your Apple development team ID. Both the app and notification extension use this local, Git-ignored configuration. Select your Apple account in Xcode and allow automatic signing to create the required provisioning profiles. The extension needs the shared App Group as well as the app.

### Local dev installs and TestFlight

Use Debug when installing directly from Xcode. Debug installs as **MyTerm Dev** with bundle ID `com.gordonbeeming.myterm.companion.dev`; its notification extension, app group, keychain group, and URL scheme are also separate. Release/TestFlight keeps `com.gordonbeeming.myterm.companion`. Only the Release app needs an App Store Connect record.

Automatic signing must provision the Debug app and extension IDs and the `group.com.gordonbeeming.myterm.companion.dev` App Group for your team. Pair the Debug app separately; it does not read production credentials or saved connections. Use a relay version that supports `myterm-companion-dev://auth/callback` and scan the QR in the app you intend to pair. Older production pairing links remain supported.

If an older Debug build replaced the TestFlight app, reinstall production from TestFlight, then install the updated Debug build from Xcode. The new identities allow both apps to coexist; reinstalling cannot undo any data changes made by the older shared-identity build.

PR and Beta CI run Companion unit tests on iPhone, iPad, and iPhone Duo. Use `bash script/test_companion.sh --unit-only` to match CI locally. Run the native protocol tests and the full Companion suites, including UI tests, with:

```sh
swift test --package-path Packages/MyTermRemote
COMPANION_DEVICE_FAMILY=iPhone bash script/test_companion.sh
COMPANION_DEVICE_FAMILY=iPad bash script/test_companion.sh
COMPANION_DEVICE_FAMILY=iPhoneDuo bash script/test_companion.sh
```

The native interoperability tests also require Go. They compile a temporary relay fixture before starting its readiness check; the service modules declare the minimum Go version.

The simulator script chooses an installed runtime matching the selected Xcode SDK’s major version, creates a dedicated device, saves an `.xcresult` under `dist`, and deletes that device afterward. The Duo suite selects the iPhone Duo device type and an eligible iOS 27 runtime. `COMPANION_SIMULATOR_UDID` selects an existing device, which the script never deletes. Move previous result bundles before rerunning. Set `COMPANION_KEEP_SIMULATOR=1` when an automatically created device needs further inspection.

### iPhone Duo quality checks

Build with the iOS 27.1 SDK or later and use a dedicated iPhone Duo simulator. Record the Xcode build, simulator runtime, active display, orientation and hinge angle alongside the evidence. Follow [Apple's Duo preparation guide](https://developer.apple.com/iphone-duo/prepare/) and [toolbar guidance](https://developer.apple.com/videos/play/tech-talks/111462/).

| Surface | Check |
| --- | --- |
| Outer portrait and landscape | The terminal uses the available height. Open the tab overview from the side toolbar and switch panes and tabs there. Request or release control, retry, compose and show terminal keys. Check that the overview stays reachable with the keyboard shown or when toolbar items overflow. |
| Inner landscape | The sidebar and workspace fit beside the detail. Switch and maximise panes from the toolbar. Confirm that terminal actions target the focused pane and the toolbar clears the status area. |
| Inner portrait | The system uses a horizontal toolbar. Check pane headers, browser controls and text wrapping with three or more panes and larger text. |
| Partially open, book and tabletop | Check that controls remain reachable at the fold. A workspace keeps its pane order and moves boundaries away from an active division on the same axis. |
| Inner Split View on either side | Check the compact and regular navigation paths with the vertical toolbar on either edge. Open a sheet and a menu and verify the fold and status area leave their controls reachable. |
| Fold, unfold and rotate in an open workspace | Pick a tab away from the default, then close and reopen without relaunching. Check the selected pane and tab, maximised state, and terminal attachment. Check browser navigation and unsent drafts separately when those surfaces are in scope. |
| Regular iPhone | Pane and tab chips still work. Check the inline terminal control bar and the keyboard rows with the same workspace. Open the tab overview from the title and select a card. |

In the overview, check pane grouping, the selected card, the New block (conversation above terminal, browser on the right) and the close confirmation. Preview text comes from the active renderer or the last output rendered on this device. A tab opened for the first time can show a placeholder. Check that opening the overview leaves existing sessions attached.

Run the Companion unit suite and the matching UI tests. The outer regression checks the tab overview and terminal control menu. The wide workspace UI tests check that maximising and restoring change the visible pane count. An isolated fixture can verify navigation, layout, enabled states and terminal rendering. Use a paired development server to verify control leases, real input, browser navigation and session recovery.

#### Drive the simulator without Device Hub access

Keep the simulator booted while changing poses. Device Hub has fold and rotation controls, but macOS can deny accessibility access to System Events and `simctl` has no hinge command. [AXe](https://www.axe-cli.com/docs/iphone-duo) can drive the actual simulator hinge without operating the host window. AXe 2.2.0 worked with Xcode 27.2 and the iOS 27.1 Duo runtime. Use an explicit simulator UDID for every command.

```sh
axe displays --udid "$duo_udid"
axe hinge set closed --udid "$duo_udid"
xcrun simctl io "$duo_udid" screenshot --display=1 duo-outer.png
axe hinge set open --udid "$duo_udid"
axe displays --udid "$duo_udid"
xcrun simctl io "$duo_udid" screenshot --display=3 duo-inner.png
axe hinge set 100 --udid "$duo_udid"
axe displays --udid "$duo_udid"
```

Use `axe rotate left` or `axe rotate right` with the same UDID and confirm the display orientation before capturing. If rotation times out, read the device and app orientation before retrying. The device sensor orientation alone does not establish how the app is laid out. Capture the active display ID reported by `axe displays`. In this runtime, ID 1 is outer and ID 3 is inner. An inactive display can return a black PNG. XCTest may spend about a minute waiting for animations at each interaction. Check that the log advances before deciding the runner is stuck.

If the open Duo stays in landscape after a rotation timeout, set the simulator sensor with `xcrun devicectl device orientation set --device "$duo_udid" landscapeLeft`, then use `axe hinge set 100 --udid "$duo_udid"` and reopen. Verify the inner display reports portrait before naming the capture.

Use `axe describe-ui --udid "$duo_udid"` to verify the target before tapping or capturing. For fold continuity, record the selected tab from the overview button's accessibility label before and after the hinge change. If a capture comes from a fixture that launches into the workspace, also check back navigation from a workspace opened through the app's Mac and workspace lists.

For Split View, open the inner display and return to the simulated Home Screen. Hold the first app's icon for about a second and choose **Open in Split View**. Launch the second app with `xcrun simctl launch "$duo_udid" <bundle-id>`. Start with Settings to test MyTerm on the right, then start with MyTerm to test it on the left. If the accessibility tree reports the other app, use the current screenshot and AXe's selected-display input to tap MyTerm's visible control. Drag the divider to the opposite edge to return to full screen.

#### App Store screenshots

Capture the current app in actual simulators with a clean demo workspace. Keep the app's native dimensions and inspect each PNG for clipping, private data and alpha. Use `sips -g pixelWidth -g pixelHeight -g hasAlpha <file>` to verify the upload files. Keep regression screenshots with errors or test labels in the QA evidence. [App Store Connect screenshot specifications](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications)

For the Duo, capture 1398 × 2034 or 2034 × 1398 on the outer display and 2007 × 2853 or 2853 × 2007 on the inner display. Use a supported regular iPhone with Dynamic Island and a 13-inch iPad for their respective slots. For deterministic terminal captures, launch the Debug Companion with `-MyTermUITestIsolated 1 -MyTermUITestWorkspaceFixture 1 -MyTermUITestWorkspaceSplitLayout 1 -MyTermUITestWorkspaceDemo 1 -MyTermUITestForgetPaneSelection 1`. This opens the app's workspace with sample terminal checkpoints and no credentials.

Set `MYTERM_DISPLAY_NAME=MyTerm` on the screenshot build so the iPad menu bar shows the product name. The Debug bundle identifier stays separate. Add `-MyTermUITestWorkspaceDemoControl 1 -showTerminalKeys YES` for a keyboard capture or `-MyTermUITestWorkspaceDemoDeployment 1` for the wide deployment report. If Simulator writes a PNG with an alpha channel, export it as RGB at the original size and recheck the dimensions.

Review the actual PNGs with Fable and record a verdict per file. Include the in-app Duo QA captures for each affected area. Recapture after fixes and keep the remaining gaps in the review record. Never use an isolated fixture to claim a live relay or physical-device pass.

Existing desktop validation remains `swift test --parallel`, `bash script/channel_isolation_test.sh`, and `make verify`. Use `--bundle` when running the desktop build script without launching the app. Normal launches now focus the existing healthy instance. Quit it explicitly before launching a rebuilt version.

## Run for development

Start the local Rust workspace build with `./run.sh --local-rust-workspaces`. Local tabs and splits work before you link a relay. To test a companion against this Mac, open **Settings → Companion**, select an existing relay you can sign in to, and continue. Choose **Self-hosted** to enter an address or **Use a setup link** if a relay operator sent you one.

The app launch and the relay deployment are separate. Developers with access to an existing development or self-hosted relay can test pairing and terminal control with the companion. Developers without relay access can still work on local workspaces and run the companion's isolated simulator tests with `bash script/test_companion.sh`.

## Deploy a relay

For dev and prod on one Linux server behind cloudflared, follow [the Cloudflare proxy setup guide](PROXY_SETUP.md). It covers containers, tunnel routes, passkeys, pairing, backups, and upgrades without managing certificates on the server.

Follow [the relay deployment instructions](../Services/relay/README.md). The service needs a stable DNS name, trusted HTTPS, and persistent SQLite storage. Its container and Caddy example are included with its source. Keep the relay's HTTP listener behind the HTTPS proxy.

Run `bootstrap-owner` on the relay server to create an expiring enrollment link. Paste it into the Mac app's Companion settings; MyTerm fills the relay address from the link. Check the address, then complete passkey registration in the system browser. The link's secret stays in its URL fragment and is sent only to the registration endpoint over HTTPS.

Subsequent sign-ins use the passkey stored by Apple Passwords or another credential provider. The relay stores public credential records, not passkey private keys. `add-passkey` creates an additional enrollment link. `recover-owner` replaces the owner's credentials and revokes existing relay sessions after the new credential is verified; sign the apps in again afterward.

LAN-only hosting uses the same flow. It still requires a hostname and a certificate trusted by the phone. A QR code supplies connection details but does not bypass TLS validation.

### Opt-in authentication for automated simulator tests

Passkeys remain the default. Debug iOS Simulator builds can use a separate test credential when a simulator cannot complete a passkey ceremony. Enable this mode explicitly at both ends:

| Process | Environment variables |
|---|---|
| Development relay | `MYTERM_RELAY_DEV_TEST_AUTH_ENABLED=1` and `MYTERM_RELAY_DEV_TEST_AUTH_TOKEN` |
| Debug simulator app | `MYTERM_DEV_TEST_AUTH_ENABLED=1` and `MYTERM_DEV_TEST_AUTH_TOKEN` |

Both token variables must contain the same randomly generated credential: 32–512 bytes encoded as unpadded base64url. Keep it in a secret store and inject it into the processes; never put it in a URL, source file, screenshot or test log. The local test credential is stored in the `ai-secrets` vault as **MyTerm Dev - automated test authentication**. When launching through `simctl`, prefix the app variables with `SIMCTL_CHILD_` and use `op run` to resolve their secret references.

The relay accepts this mode only on HTTPS `localhost`, a `.localhost` hostname, or `myterm-relay-dev.gordonbeeming.dev`. It rejects production origins and requires an existing owner with an enrolled passkey. Release builds and physical-device builds cannot use the simulator path. An invalid explicit configuration fails instead of silently opening passkey sign-in.

The test credential authorizes a normal one-use PKCE code through `POST /v1/dev-test/authorize`. The usual token exchange, encrypted pairing and approval on the Mac follow. Disabling the mode removes that authorization endpoint; devices already enrolled retain their normal revocable credentials. Unset the flags to return new sign-ins to passkeys.

## Pair and use a Mac

Connect the Mac to its relay and choose **Show pairing code** in Companion settings. Scan the code in the companion app, or paste the pairing link when using a simulator. Complete relay sign-in, then approve the device on the Mac.

The QR code refreshes every 30 seconds; each code remains valid for 60 seconds so sign-in can finish across a refresh. The pairing ticket is generated and consumed on the Mac. The relay forwards encrypted pairing messages. Paired devices retain the peer's public keys and establish a fresh authenticated session on each connection.

Save several Macs, including Macs using different relays. The connection picker checks reachability independently. By default, wider screens mirror the Mac's pane arrangement and split proportions. Narrow screens show one tab at a time. A row of pane chips sits above it, with a second row for that pane's tabs when it holds more than one. A workspace opens on its first pane, then reopens on the tab you last had on screen on that device, including one opened from the inbox or a notification. If that tab is gone, it opens the first tab in the same pane, or in the first pane. Settings → Workspace view can switch this device back to the terminal list. The desktop's workspace and pane-group identities remain authoritative while each companion scene keeps its own tab and focus selection. Extra terminal-key rows are hidden by default. The keyboard button in the terminal toolbar shows or hides them and remembers the choice on this device.

Opening a terminal starts in view-only mode. Use **Request control** or **Take control** explicitly to control its input and dimensions. Other connections keep viewing it. **Take control** explicitly transfers that lease. After the Mac yields control, its input stays paused even if Companion releases control or disconnects. On the Mac, **Request control** switches input and resizing to the Mac without waiting for approval from the other client. Known late input/resize packets from a former controller are rejected without disconnecting the viewer. Detaching a mobile view leaves the process running on the Mac. Disconnecting disables input; uncertain keystrokes are never queued for replay.

Opening a terminal that is producing output continuously attaches from a snapshot of its screen, and may skip the output that arrived while it was attaching. The Mac tries to hand that gap over first, and retakes the snapshot if the session outruns it, but it attaches either way. On a terminal that repaints, which is what most full-screen programs do, there is nothing to notice; with plain scrolling output a few lines may pass unseen between the snapshot and the first live chunk. An attach that fails for one terminal leaves the other terminals and the connection alone: that terminal says so and offers **Retry**.

When a connection fault needs explaining, turn on the Mac's own connection log first, under Companion settings. It is off by default, and it records the half of the exchange the phone cannot see.

The terminal follows live output even in view-only mode. Scrolling up pauses following so you can read earlier output. **Jump to live** resumes it. Each device keeps its own reading position through screen updates, keyboard changes, and reconnects, without resizing the Mac's terminal while viewing.

Use **Compose** beside the control button to write a longer prompt or command in a native text editor. **Insert into terminal** pastes the text; **Insert + Enter** also sends Return. Sending requires control, but drafting does not. Drafts are persisted by pairing, workspace and terminal, including after insertion or dismissal. Interrupted insertions restore as unconfirmed and are never replayed automatically. Multiline insertion requires bracketed paste. Storage limits and uncertainty messages are described in [the session workflow guide](AGENT_WORKFLOWS.md).

Companion browser tabs use Native proxy. Public hostnames and shared local artifacts can open on Companion. A tab whose Mac pane is on localhost or an IP address can reach the host in that pane's URL on any port, over plain HTTP. The host can be another device on your network, because the Mac connects to whatever address the pane names. It can't reach other local hosts, and a tab on a public site can't reach local addresses. Cookies synchronize when **Share sign-ins with companion** is enabled. See the [Companion browser notes](REMOTE_BROWSER_PROTOTYPE.md) for profile sharing, artifact access and the WebRTC limitation. The plus button beside a folder creates a workspace that inherits that folder's settings.

## Prepare a MyTerm server for deployment

On a Mac linked to a Worker relay, open **Settings → Companion → Deployment credentials**. Set the lifetime and choose **Create and Export** to save a new reusable credential. The default is 30 days. MyTerm shows a warning within seven days of expiry, within one day, and once the credential expires. Create a replacement before revoking the old credential if you need both deployments to run during a rollout.

The exported file grants enrollment access. Save it to a private location, put it in the deployment's secret store, and supply it on stdin at first boot. Deliver the **Account anchor** from Settings through trusted deployment configuration that can be verified independently of the credential file. Keep both the credential file and the instance's state directory out of the machine image.

Choose a new filename for each export. On macOS, use a volume that enforces file ownership and a directory that won't pass access grants to new files. If MyTerm can't confirm an export, check the destination and refresh the credential list before retrying. Revoke the credential ID shown in the message if you won't use it. An interrupted export can leave a private `.myterm-credential-*` file in the destination directory. Once the export has stopped, treat any leftover file as a credential secret and remove it.

Run these commands using the packaged `myterm-server` executable. The parent of `instanceState` must already exist. Give each instance its own state directory and reuse that directory when retrying the same instance.

```sh
myterm-server enrollment provision-server "$instanceState" "$accountAnchor" "Build server" < "$deploymentCredentialFile"
myterm-server enrollment provisioning-status "$instanceState"
```

The command creates the instance's private identity and returns a signed enrollment presentation with its expiry status. It runs locally with the authority offline. An expired credential cannot prepare a new instance. A previously prepared instance can return its saved presentation and reports the credential as expired. Add `--enable-relay` after the server name to opt in to relay access in the request. Relay intent defaults to off. Canonical enrollment requires the account authority to accept the presentation in its signed membership history.

The macOS regression runs the same export and provisioning commands, including rejection of unsafe permissions and expired first use, a lost export confirmation, and a second instance with the same name.

```sh
python3 Services/terminal-state/dependencies/prepare.py
cargo +1.99.1 test --locked --features production --manifest-path Services/local-terminal/Cargo.toml --test enrollment
export MYTERM_ENROLLMENT_RUST_BINARY="$PWD/Services/local-terminal/target/debug/myterm-server"
swift test --package-path Packages/MyTermRemote --filter AccountEnrollmentTests
swift test --filter CompanionHostTests.testWorkerLinkPreparationRejectsAnOlderAuthoritySnapshot
```

### Prepare a single-use enrollment

For a single MyTerm server, generate the holder key on the instance that will enroll. Use a UUID for the enrollment attempt and keep it with the deployment configuration so retries use the same key.

```sh
attemptId=$(uuidgen)
myterm-server enrollment single-use-holder "$instanceState" "$attemptId" > "$holderFile"
```

A trusted account endpoint should get the holder public key and UUID from the intended instance over an authenticated management connection, such as SSH with the instance's host key verified. Native Mac integrations can decode the holder as an `EnrollmentSigningIdentity` and call `LocalEnrollmentAuthorityClient.issueSingleUseEnrollmentFile` with the account binding, independently pinned anchor, approver key and attempt UUID. Save the result's `file` for the instance and record `credential.id` for account administration. The file contains the signed certificate, binding and attempt ID. The private holder key stays in the instance state directory so the same attempt can be recovered.

If the issuer response is lost, retry with the same holder, approver, UUID and lifetime while the certificate is valid. To find an issued credential after a lost response, refresh `EnrollmentMembershipStore` from the authority and find the credential by its holder public key. A trusted endpoint can revoke it through `LocalEnrollmentAuthorityClient.manage` with a signed `ManageServerEnrollment` request using `.revokeCredential(credential.id)`. The authority rejects a revoked credential's first redemption and preserves an admission it already recorded.

```sh
myterm-server enrollment provision-single-use "$instanceState" "$accountAnchor" "Build server" < "$singleUseCredentialFile"
```

The provisioning operator chooses the server name and whether to enable relay access. Relay access defaults to off and requires `--enable-relay` at preparation. The command prepares a signed enrollment presentation locally. The designated account authority must be online to redeem it and commit admission.

The certificate is valid for at most 30 minutes. If it expires before the instance is prepared, use a new UUID to create a new holder key and request a replacement certificate. If the instance was already prepared, recover its presentation with `provisioning-status` or by repeating preparation with the original file, directory, name and relay option. The authority returns the original receipt if it recorded the admission before expiry. A first redemption after expiry requires fresh trusted approval. Keep the entire state directory out of images. Automatic submission, discovery and directory-key delivery across live endpoints need separate validation.

### Register an admitted server's directory key

After canonical admission, use the instance's state directory to sign a directory key registration. The first request creates a separate P-256 key in that directory. Keep the operation ID and use it again if the request needs a retry.

```sh
operationId=$(uuidgen | tr -d '-' | tr '[:upper:]' '[:lower:]')
jq -n --arg operation "$operationId" '{operation: $operation}' |
  myterm-server enrollment directory-key-register "$instanceState" > "$registrationFile"
```

Transfer the signed registration to the account authority over your authenticated management connection. Run the authority's `enrollment authority-request "$authorityState"` with `{"operation":"begin-directory-key-possession","request":<signed registration>}`. Return the signed challenge to the instance and complete the proof within two minutes.

```sh
jq -n --arg operation "$operationId" --slurpfile challenge "$challengeFile" \
  '{operation: $operation, challenge: $challenge[0]}' |
  myterm-server enrollment directory-key-prove "$instanceState" > "$proofFile"
```

Submit `{"operation":"manage","request":<signed proof>}` to the same authority to record the key in signed membership. If you lose the acknowledgement, resubmit the same signed proof. If the authority never received it and the challenge expired, start another registration with a new operation ID. The instance keeps the same key. Automatic registration, enrolled-server discovery and encrypted directory-key delivery across live endpoints are still open.

## Notifications

The shared [push gateway](../Services/push-gateway/README.md) sends APNs notifications for the distributed companion app. It is separate from user-operated relays. Its Apple signing key must never be distributed to relay operators or included in a container image.

Enable Push Notifications and App Attest for the companion's App ID. Configure the app and notification extension's shared Keychain group. Development builds use development entitlements; TestFlight and App Store builds use production entitlements. Set the developer team and push-gateway origin in the Xcode build configuration before archiving.

The phone proves its app identity through App Attest and confirms ownership of its APNs token. It then grants a paired Mac permission to notify that recipient. Notification content is encrypted for the phone and signed by the Mac. The extension decrypts it using its shared Keychain material; a generic alert remains when decryption cannot finish.

APNs delivery is best effort. A gateway outage does not stop terminal connections. Notification taps select the saved connection and terminal, or show that the host is offline.

A signed physical-device enrollment and delivery test is required before release. Simulator tests and generated cryptographic fixtures do not prove Apple push delivery.

## Protocol and dependency maintenance

- [Native transport and pairing](../Packages/MyTermRemote/README.md)
- [Relay HTTP and WebSocket contract](../Services/relay/protocol.md)
- [Push gateway contract](../Services/push-gateway/protocol.md)
- [SwiftTerm source provenance](../Vendor/SwiftTerm/UPSTREAM.md)

Keep terminal checkpoints versioned with their engine state. An unsupported checkpoint must fail explicitly; a short text preview cannot restore a full-screen terminal application.
