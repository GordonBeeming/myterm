# iPhone and iPad companion

The companion signs in to your MyTerm account, not to one computer. The account holds one set of folders, workspaces and tabs, the same on every device, and one workspace can mix tabs from several servers. Each server owns the processes, files and conversations of its own tabs. A server that is asleep, offline or disconnected pauses only its own panes; the relay does not run replacement shells, and the rest keep working.

The app supports iOS and iPadOS 26 or later. Builds use the iOS 27.1 SDK or newer so iPhone Duo can fill the inner and outer displays, including the system's vertical navigation bars. The workspace navigation uses a native split view, which collapses on the outer display and keeps its sidebar on the regular-width inner display. Custom terminal splits avoid active fold regions while preserving the Mac's saved proportions when the device is flat.

## Sign in

1. Open the app and choose a relay, or **Self-hosted** and its address. Select **Sign in with a passkey**.
2. The phone shows a request ID and an eight-digit code. Approve it from a device or server that is already on the account.
3. After approval the phone fetches the account's layout key from the approving server, keeps it in the keychain, and opens on the workspaces.

An account with no servers yet says how to add one after sign-in: install MyTerm on a Mac and turn on account access, or run `myterm-server enrollment create-account` on a server. **Settings** lists the account, this phone and each server with its state, and has **Sign out**, which removes the keys, the cached workspaces and the connections from the phone. If changes made on the phone haven't reached the account yet, signing out or switching accounts says so first, and you choose whether to discard them.

A phone that was paired with a Mac by an earlier version opens on the sign-in screen and says why. The old pairing records are deleted only after sign-in works.

**Connection diagnostics** is available before and after sign-in and can be shared. It records connection steps and no secrets.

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

Automatic signing must provision the Debug app and extension IDs and the `group.com.gordonbeeming.myterm.companion.dev` App Group for your team. Sign the Debug app in separately; it does not read production credentials. Use a relay version that supports `myterm-companion-dev://auth/callback`.

If an older Debug build replaced the TestFlight app, reinstall production from TestFlight, then install the updated Debug build from Xcode. The new identities allow both apps to coexist; reinstalling cannot undo any data changes made by the older shared-identity build.

PR and Beta CI run Companion unit tests on iPhone, iPad, and iPhone Duo. Use `bash script/test_companion.sh --unit-only` to match CI locally. Run the native protocol tests and the full Companion suites, including UI tests, with:

```sh
swift test --package-path Packages/MyTermRemote --skip OfflineTests
bash script/test_offline.sh relay --stack remote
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
| Inner landscape | The sidebar and workspace fit beside the detail. Tap a sibling tab in a pane, then maximise and restore that pane from the toolbar. Check that the other panes keep their selections. Confirm that terminal actions target the focused pane and the toolbar clears the status area. |
| Inner portrait | The system uses a horizontal toolbar. Check pane headers, browser controls and text wrapping with three or more panes and larger text. |
| Partially open, book and tabletop | Check that controls remain reachable at the fold. A workspace keeps its pane order and moves boundaries away from an active division on the same axis. |
| Inner Split View on either side | Check the compact and regular navigation paths with the vertical toolbar on either edge. Open a sheet and a menu and verify the fold and status area leave their controls reachable. |
| Fold, unfold and rotate in an open workspace | Pick a tab away from the default, then close and reopen without relaunching. Check the selected pane and tab, maximised state, and terminal attachment. Check browser navigation and unsent drafts separately when those surfaces are in scope. |
| Regular iPhone | Pane and tab chips still work. Check the inline terminal control bar and the keyboard rows with the same workspace. Open the tab overview from the title and select a card. |

In the overview, check pane grouping, the selected card, the New block (conversation above terminal, browser on the right) and the close confirmation. Preview text comes from the active renderer or the last output rendered on this device. A tab opened for the first time can show a placeholder. Check that opening the overview leaves existing sessions attached.

Run the Companion unit suite and the matching UI tests. The outer regression checks the tab overview and terminal control menu. The wide workspace UI tests check that maximising and restoring change the visible pane count. An isolated fixture can verify navigation, layout, enabled states and terminal rendering. Use a signed-in development account with a running server to verify control leases, real input, browser navigation and session recovery.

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

Use `axe describe-ui --udid "$duo_udid"` to verify the target before tapping or capturing. For fold continuity, record the selected tab from the overview button's accessibility label before and after the hinge change. If a capture comes from a fixture that launches into the workspace, also check back navigation from a workspace opened through the app's workspace list.

For Split View, open the inner display and return to the simulated Home Screen. Hold the first app's icon for about a second and choose **Open in Split View**. Launch the second app with `xcrun simctl launch "$duo_udid" <bundle-id>`. Start with Settings to test MyTerm on the right, then start with MyTerm to test it on the left. If the accessibility tree reports the other app, use the current screenshot and AXe's selected-display input to tap MyTerm's visible control. Drag the divider to the opposite edge to return to full screen.

#### App Store screenshots

Capture the current app in actual simulators with a clean demo workspace. Keep the app's native dimensions and inspect each PNG for clipping, private data and alpha. Use `sips -g pixelWidth -g pixelHeight -g hasAlpha <file>` to verify the upload files. Keep regression screenshots with errors or test labels in the QA evidence. [App Store Connect screenshot specifications](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications)

For the Duo, capture 1398 × 2034 or 2034 × 1398 on the outer display and 2007 × 2853 or 2853 × 2007 on the inner display. Use a supported regular iPhone with Dynamic Island and a 13-inch iPad for their respective slots. For deterministic terminal captures, launch the Debug Companion with `-MyTermUITestIsolated 1 -MyTermUITestWorkspaceFixture 1 -MyTermUITestWorkspaceSplitLayout 1 -MyTermUITestWorkspaceDemo 1 -MyTermUITestForgetPaneSelection 1`. This opens the app's workspace with sample terminal checkpoints and no credentials.

Set `MYTERM_DISPLAY_NAME=MyTerm` on the screenshot build so the iPad menu bar shows the product name. The Debug bundle identifier stays separate. Add `-MyTermUITestWorkspaceDemoControl 1 -showTerminalKeys YES` for a keyboard capture or `-MyTermUITestWorkspaceDemoDeployment 1` for the wide deployment report. If Simulator writes a PNG with an alpha channel, export it as RGB at the original size and recheck the dimensions.

Review the actual PNGs with Fable and record a verdict per file. Include the in-app Duo QA captures for each affected area. Recapture after fixes and keep the remaining gaps in the review record. Never use an isolated fixture to claim a live relay or physical-device pass.

Existing desktop validation remains `swift test --parallel`, `bash script/channel_isolation_test.sh`, and `make verify`. Use `--bundle` when running the desktop build script without launching the app. Normal launches now focus the existing healthy instance. Quit it explicitly before launching a rebuilt version.

## Add a second Mac

Nothing connects to the Mac app, from a phone or from another computer. Phones reach each Mac's server, and the app is a client of the account like any other device.

Sign in on the second Mac under **Settings → Companion**. It shows two requests, each with an eight-digit code: one for its app and one for its server. Approve both on the Mac or server that created the account, which has to be on. MyTerm doesn't need to be open there: its server's `enrollment approve` command does the same, and the second Mac shows the command to run. If signing in stops partway, the second Mac offers **Finish Joining** and never opens a browser on its own.

**Disconnect** stops the app syncing with the account. The workspaces stay on the Mac and its server goes on serving.

## Run for development

Start the local Rust workspace build with `./run.sh --local-rust-workspaces`. Local tabs and splits work before you link a relay. To test a companion against this Mac, open **Settings → Companion**, select an existing relay you can sign in to, and continue. Choose **Self-hosted** to enter an address or **Use a setup link** if a relay operator sent you one.

The app launch and the relay deployment are separate. Developers with access to an existing development or self-hosted relay can test sign-in and terminal control with the companion. Developers without relay access can still work on local workspaces and run the companion's isolated simulator tests with `bash script/test_companion.sh`.

## Deploy a relay

For dev and prod on one Linux server behind cloudflared, follow [the Cloudflare proxy setup guide](PROXY_SETUP.md). It covers containers, tunnel routes, passkeys, sign-in, backups, and upgrades without managing certificates on the server.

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

The test credential authorizes a normal one-use PKCE code through `POST /v1/dev-test/authorize`. The usual token exchange and device approval follow. Disabling the mode removes that authorization endpoint; devices already enrolled retain their normal revocable credentials. Unset the flags to return new sign-ins to passkeys.

## Use the workspaces

The app opens on the folders and workspaces, in the account's order with their names, emoji and colours. **Show recent** in the toolbar switches to the tabs you used last. Creating, renaming, closing, reordering, moving, splitting, pinning and colouring change the shared layout, so every device sees them. A new terminal, conversation, browser tab or workspace asks which server only when the account has more than one, and a pane shows its server's name only then. Closing a tab whose process is still running asks first. When the relay can't be reached, the phone shows the workspaces it last read.

Wider screens show the pane arrangement and split proportions. When a pane has several tabs, tap a tab above its content to switch within that pane. Swipe across the row to see more tabs. Narrow screens show one tab at a time, with a row of pane chips and a second row for a pane's tabs. Settings → Workspace view can switch this device to the terminal list. Each device keeps its own selected tab and focus. The keyboard button in the terminal toolbar shows or hides the extra terminal keys.

Opening a terminal starts in view-only mode. Use **Request control** or **Take control** to type and set its size; other devices keep viewing. Leaving the terminal leaves the process running on its server. Uncertain keystrokes are never queued for replay: when a connection drops while some input may not have arrived, the terminal says so and leaves it to you to check. If the connection comes back and no other device took control in the meantime, the phone gets control again by itself. The terminal follows live output; scrolling up pauses that and **Jump to live** resumes it. **Find** searches the terminal, and a file path or `file:` link opens that file from the terminal's server. An image can be pasted or picked: it is uploaded to that server and its path typed, without Return.

Use **Compose** to write a longer command or prompt and **Insert into terminal** or **Insert + Enter**. Drafts are kept per terminal and interrupted insertions are never replayed automatically. Storage limits and uncertainty messages are described in [the session workflow guide](AGENT_WORKFLOWS.md).

### Conversations and attachments

A conversation runs on its tab's server, with that server's folders, agents and models. A message takes up to ten attachments, images and files mixed, from the photo library, the camera, paste or Files. Each uploads on its own and can be removed or retried without losing the others or the text, and Send waits for them all. Photos are scaled down so that ten fit in one message; files are sent as they are. A server that doesn't announce `uploadedImages` receives image paths in the message text, and the transcript still shows them as images.

### Browser tabs

A browser tab, on the Mac or the phone, loads through its own server. Public sites open directly. A localhost, IP or local-network address reaches that host as seen from the server. Typing a different local address in the address bar points the tab there; a page can't send a public tab to a local address. A tab showing a file reads it from its server, along with what sits beside it in the same folder. The plus button beside a folder creates a workspace in it.

For plain HTTP and websockets the server sees the address it would from a browser of its own: `Host`, `Origin` and `Referer` name the real host, and redirects, CORS headers and cookie domains are mapped back. Hot reload and a page on one port calling an API on another work. Inside the page, `location.hostname` is a name ending in `myterm-loopback.localhost` or `myterm-local.invalid`, and absolute local addresses in CSS `url()` or a service worker don't load.

HTTPS behaves as a local tab does: the certificate has to be trusted by the device showing the tab, and there is no button to continue past a refusal. A development certificate trusted only on the server (the ASP.NET or Aspire one, for example) is refused until the Mac or phone trusts it too. HTTPS traffic stays encrypted end to end between the page and the server, so its headers aren't rewritten: a server that checks `Host` or `Origin` there sees the virtual name and may refuse it.

### Share browser sign-ins

Update the server and both apps first. In **Settings → Browser** on the Mac and **Settings** on the iPad or iPhone, choose **Share browser sign-ins** for the same server.

1. On the device where you’re already signed in to the website, choose **Show a one-time code**. Keep the sheet open.
2. Enter that code on the other device and choose **Verify this device**. Only enter a code from a device you trust. A verified device can use your signed-in accounts.
3. Open the same browser tab on the other device. Reload the page if it was already open. To add another device later, choose **Manage shared sign-ins** on a verified device.

The devices can use different Apple Accounts. Cookies stay separate by server and browser profile. Signing out of a website can sign you out on other verified devices. A site that checks the device or uses other website storage may still ask you to sign in.

To keep a profile local, turn off **Share browser sign-ins with companion devices** in the Mac’s browser settings. This affects every workspace using that profile once the change reaches it. Turning sharing off leaves existing cookies on each device. To disconnect just one device, choose **Manage shared sign-ins** and then **Stop sharing on this device**.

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

This version does not enroll the phone for notifications: enrollment granted one paired Mac permission to notify it, and there is no pairing any more. The notification extension and its encrypted envelope stay in the build for the account-based replacement. Neither MyTerm on a Mac nor its server sends push notifications yet.

## Protocol and dependency maintenance

- [Native transport and pairing](../Packages/MyTermRemote/README.md)
- [Relay HTTP and WebSocket contract](../Services/relay/protocol.md)
- [Push gateway contract](../Services/push-gateway/protocol.md)
- [SwiftTerm source provenance](../Vendor/SwiftTerm/UPSTREAM.md)

Keep terminal checkpoints versioned with their engine state. An unsupported checkpoint must fail explicitly; a short text preview cannot restore a full-screen terminal application.
