# Companion browsing

Open a browser tab from a paired Mac in the iPhone or iPad companion. Native proxy uses the existing pairing and relay sign-in.

For a development build, run the Mac host from this checkout and open `Companion/MyTermCompanion.xcodeproj` in Xcode. Select the `MyTermCompanion` scheme and an iPhone or iPad destination. Connect both apps to the same relay and pair them, then open a browser tab on the Mac and select it in the companion.

Native proxy renders the page on the companion and carries browser TCP connections to the Mac through the existing authenticated, end-to-end encrypted relay channel. It supports normal touch scrolling and text selection. Each browser uses an authenticated loopback proxy with direct fallback disabled.

WebKit sends loopback and private IP addresses straight to the network from the device, bypassing both HTTP CONNECT and SOCKS proxies. A simulator test loading `10.42.42.17` made two direct connections and none through the proxy. Companion therefore blocks localhost and IP addresses in navigation and in every subresource.

A tab whose Mac browser pane is on `localhost`, a `.localhost` name or an IP address can still reach that exact host, on any port. Hostnames that merely resolve to a local address get no access, so a public name can't rebind its way in. Companion loads the page under a per-tab, per-host name that WebKit does send through the proxy: `<label>.myterm-loopback.invalid` for loopback hosts and `<label>.myterm-local.invalid` for other IP addresses, where the label is a hash of the tab and host. Different hosts in the same tab therefore never share cookies or storage. The address bar still shows the original host. On the Mac, a forwarder accepts only that name and connects to the pane's host on the requested port. It rewrites `Host`, `Origin` and `Referer` on requests so dev servers' host checks pass, and maps `Access-Control-Allow-Origin`, `Location` and `Set-Cookie` domains on responses back to the per-tab name. Signed-in cookies sync with the Mac under the original host. This works over plain HTTP only. Absolute local URLs inside a page stay blocked, because WebKit would send them to the device; relative URLs and same-host websockets work.

The Mac decides what a tab may reach from the pane's own URL, which the phone can't change. It checks every other native connection's DNS answers and rejects private, loopback, link-local, reserved and local-interface addresses, including mixed public and private answers, then connects to the vetted numeric address. This stops a public hostname from rebinding to a private service. A tab on a public site can't reach local addresses, and a local tab can't reach another local host. Open the local address in a Mac browser pane first. Local artifacts have their own session-scoped access.

WebRTC can use a separate network path. An iPhone simulator test observed STUN packets originating on the device with Native proxy enabled.

Native tunnel streams close after two minutes without traffic. Applications with idle WebSockets need to reconnect.

## Local artifacts

Open the artifact as a browser tab on the Mac, then select that tab in the companion. Companion can read the selected file and resources under its containing directory. Access outside that directory, symlinks, hidden files, and writes are rejected. The workspace's local-file JavaScript setting still applies. Enable it on the Mac when an interactive artifact requires scripts.

Artifact servers bind only to loopback and enforce session-specific access. The channel between Companion and the Mac is end-to-end encrypted. An HTTP origin remains HTTP between the Mac and the origin. HTTPS uses the browser’s normal certificate validation.

Companion browsing needs the Mac to be awake and connected.

## Sign-ins and cookies

Cookie sync lets a sign-in on either device carry over to the other for the same browser profile.

The boundary is the workspace's **Browser data** setting, the same one the Mac's own browser tabs use. Two workspaces on separate profiles keep separate sign-ins on the phone too, and changing the scope on the Mac moves the companion with it.

Companion keeps a persistent cookie store in the app container under iOS data protection. It fetches the Mac's cookies over the encrypted channel when it opens a tab and sends changes back after page loads and on close. The relay only ever sees ciphertext.

Signing out travels too. The companion remembers which cookies both sides held at the last sync, so it can tell a cookie that is new on one device from one that was deleted on the other, and deletions are applied rather than quietly restored from the other side's copy.

`Share sign-ins with companion`, under Browser sessions in Settings, controls this per workspace, folder, or globally. It is on by default. Turn it off and nothing crosses the link. The Companion cookie store remains on the device. Removing a pairing deletes that Mac's jars from the device.

Because a profile can be shared by several workspaces, under a folder-wide or app-wide browser data scope, the setting is read across all of them. One workspace with sharing off keeps that whole profile on the Mac, since exporting the jar would carry its sign-ins too. Put a workspace on its own profile if you want it to share while another does not.

Signing in to the same site on both devices at once means whichever copy transfers last wins. And only one browser view can hold a profile's store at a time: opening a second native-proxy tab on the same profile takes the session from the first, which flushes its sign-ins to the Mac on the way out and then asks you to reload.

## Workspaces inside folders

Use the plus button beside an existing folder heading in the companion. The new workspace belongs to that folder and inherits its settings. Later changes to folder preferences still apply. The Mac's current workspace selection is preserved.

## Development checks

From the repository root:

```sh
swift test
swift test --package-path Packages/MyTermRemote
```

`CompanionHostIntegrationTests` starts the production Go relay handler with disposable test credentials, pairs a client, and checks that the native proxy loads an artifact over the relay and that the host rejects retired render requests. The artifact files are temporary. Test-only TLS trust is scoped to the fixture certificate.

To include a public HTTPS origin in that check, run `MYTERM_BROWSER_TEST_PUBLIC_HTTPS=1 swift test --filter CompanionHostIntegrationTests`. This optional check needs internet access. The relay service itself needs no protocol change for these browser messages.

Run companion browser checks on an available simulator:

```sh
xcodebuild test \
  -project Companion/MyTermCompanion.xcodeproj \
  -scheme MyTermCompanion \
  -destination 'platform=iOS Simulator,id=SIMULATOR_UDID' \
  -only-testing:MyTermCompanionTests/RemoteBrowserTests \
  -only-testing:MyTermCompanionTests/RemoteBrowserProxyWebViewTests \
  -collect-test-diagnostics never \
  CODE_SIGNING_ALLOWED=NO
```

These checks load a real page through the native proxy, verify that a stopped proxy cannot fall back to a direct connection, test blocked device-local resources, and record the WebRTC networking boundary.
