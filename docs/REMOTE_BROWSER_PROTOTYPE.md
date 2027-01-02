# Browsing through a server

A browser tab that belongs to a server opens on the iPhone, the iPad or another Mac. The page is drawn by the device you're holding, and its connections are made by the tab's server, over the account's end-to-end encrypted relay connection. Nothing connects to the Mac app.

## What a tab can reach

A public address loads as it would in any browser on the device. An address only the server can reach (`localhost`, an IP address, a single-label name, a `.local`, `.internal`, `.lan` or `.home.arpa` name, or a name that resolves to a private address) goes through the server.

WebKit sends loopback and private IP addresses straight to the device's own network, past any proxy, so those load under a made-up name ending in `myterm-loopback.localhost` or `myterm-local.invalid` that only the proxy understands. The address bar shows the real address. The server makes the request look as if it came from itself, so a dev server's host checks pass.

A public page can't reach into the server's network. Only an address you open, or one a page already on that network links to, is allowed. A certificate is checked in full against the host the server connected to.

WebRTC can use a separate network path. An iPhone simulator test saw STUN packets leave the device with the proxy on.

## Sign-ins and cookies

Each device keeps a persistent WebKit store for each server and browser profile. Only one live Companion browser view can use a store at a time. The workspace’s **Browser data** setting chooses the profile for new tabs.

[Verify your devices](COMPANION.md#share-browser-sign-ins) to share cookies. Each client encrypts changes before sending them to the tab’s server. The server holds the latest encrypted copy, so another verified device can pick it up after the first app closes. Navigation, history and website storage such as localStorage stay on each device.

## Files

A tab showing a file on its server offers **Open file**, which reads it from that server.

## Workspaces inside folders

Use the plus button beside an existing folder heading in the companion. The new workspace belongs to that folder and inherits its settings. Later changes to folder preferences still apply. Other devices keep their own selection.

## Development checks

From the repository root:

```sh
swift test
swift test --package-path Packages/MyTermRemote
```

Run companion browser checks on an available simulator:

```sh
xcodebuild test \
  -project Companion/MyTermCompanion.xcodeproj \
  -scheme MyTermCompanion \
  -destination 'platform=iOS Simulator,id=SIMULATOR_UDID' \
  -only-testing:MyTermCompanionTests/RemoteBrowserTests \
  -only-testing:MyTermCompanionTests/RemoteBrowserProxyWebViewOfflineTests \
  -collect-test-diagnostics never \
  CODE_SIGNING_ALLOWED=NO
```

These checks load a real page through the native proxy, verify that a stopped proxy cannot fall back to a direct connection, test blocked device-local resources, and record the WebRTC networking boundary.
