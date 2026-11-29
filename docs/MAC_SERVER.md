# Install a standalone MyTerm server on macOS

The standalone server targets Apple silicon Macs running macOS 26 or later. The manager copies the signed server and its own executable to the selected instance’s installation directory. You can remove the app or unmount the DMG after installation. A separate name gives each instance its own local socket, state directory, and enrollment identity.

## Get the installer

Homebrew verifies the release DMG against the SHA-256 in the MyTerm cask. If you already installed MyTerm this way, the manager is at `/Applications/myterm.app/Contents/MacOS/MyTermServerManager`.

For a Mac without the app, download its Apple silicon DMG from [MyTerm releases](https://github.com/GordonBeeming/myterm/releases). Verify its signature against the pinned MyTerm publisher and check Gatekeeper’s verdict before mounting it. Gatekeeper should report `source=Notarized Developer ID`.

```bash
dmg="$PWD/myterm-VERSION-aarch64.dmg"
publisher='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "89DBN36T4T"'

/usr/bin/codesign --verify --strict -R "=$publisher and identifier \"com.gordonbeeming.myterm.dmg\"" "$dmg" &&
  /usr/sbin/spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg" &&
  /usr/bin/hdiutil attach -readonly -nobrowse -noautoopen "$dmg"
```

Use the mount path printed by `hdiutil` when setting `app`. Verify the app’s signing identity and notarization before running its manager.

```bash
app="/Volumes/MyTerm/myterm.app"
/usr/bin/codesign --verify --deep --strict -R "=$publisher and identifier \"com.gordonbeeming.myterm\"" "$app" &&
  /usr/sbin/spctl --assess --type execute --verbose=2 "$app"
```

The app’s signed manifest records the release version, build, channel, and SHA-256 of the server and manager. The installer checks both copied executables against those hashes and their Developer ID signatures.

## Personal setup

Run these commands as the account that will own the server. Use `--startup login` to run from login to logout. For manual startup, run the server in the foreground, including from an SSH session, or use `start` from a logged-in desktop.

```bash
installer="$app/Contents/MacOS/MyTermServerManager"
"$installer" install --instance personal --startup manual
```

The JSON result contains the installed `manager`, `executable`, and `stateDirectory` paths and the local socket path. Use the installed manager for later commands.

```bash
"$manager" run --instance personal
# In another terminal
"$manager" status --instance personal
```

Installation is local. Enrollment and connection paths are separate operations. Use the instance’s own state directory with the installed Rust executable’s `enrollment` commands. The `enrollment key-access` operation checks existing local credentials without revealing them.

## Managed unattended setup

Choose an existing non-root account that can access the workspace files. Verify and mount the DMG read-only as above. For administrator setup, run the manager from that verified mount. Keep the DMG mounted until setup completes.

```bash
installer="$app/Contents/MacOS/MyTermServerManager"
manifest="$app/Contents/Resources/MyTermServerManifest.json"
manager_sha="$(/usr/bin/shasum -a 256 "$installer")"
test "${manager_sha%% *}" = "$(/usr/bin/plutil -extract managerSHA256 raw "$manifest")" &&
  /usr/bin/codesign --verify --strict -R "=$publisher and identifier \"com.gordonbeeming.myterm.server-manager\"" "$installer" &&
  sudo -n "$installer" install --owner serveruser --instance build --startup unattended --pin 1.2.3
```

Use `--owner serveruser` on subsequent administrator commands for that instance. An unattended server starts from system launchd under the selected account. The Mac must be awake and the required storage unlocked. The installer keeps managed automatic activation disabled. An optional pin additionally requires the release to match the specified version.

Managed unattended startup currently supports local operation. Use of enrolled credentials in this mode requires a supported noninteractive Keychain backend. Startup fails with a credential repair message when file-backed enrollment keys are present.

## Stop, repair, or remove an instance

| Action | Command |
| --- | --- |
| Stop until the next start or scheduled startup | `stop --instance personal` |
| Turn off automatic startup | `disable --instance personal` |
| Restore a missing or damaged payload from the same verified release | `repair --instance personal --action payload --source-app "$app"` |
| Restore private permissions on the instance’s state and socket directories | `repair --instance personal --action permissions` |
| Enable and retry a startup registration | `repair --instance personal --action startup` |
| Recheck access after restoring the original credentials | `repair --instance personal --action credentials` |
| Remove the server and keep its state and keys | `uninstall --instance personal` |
| Remove the server and erase its state and keys | `uninstall --instance personal --erase` |

Run each action with the installed manager. Stop the instance before repairing an existing damaged executable. A running server can have live terminals, so stop, disable, and uninstall require `--confirm-stop` before ending them. Use the same instance name if you later erase saved state or reinstall. Reinstalling with retained keys requires the same channel and a release at least as recent as the one removed. If an erase was interrupted, run uninstall again before reinstalling.

## Verification

Run `swift test --filter MacServerManagerTests` from the repository for isolated installation, state retention, and repair checks. With a signed, notarized release DMG, run `bash script/test_macos_server_install.sh /absolute/path/to/release.dmg`. The script installs two disposable instances, unmounts the DMG before startup, and checks the process identities, update pin, and state retention. For managed startup, also verify the selected non-root execution UID, logout, and reboot on the target macOS version.
