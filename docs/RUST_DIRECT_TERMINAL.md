# Configured Direct terminal

The development bundle exposes this route in **Local Rust Terminal…** under the Development menu. The app uses its same-machine route unless launched with `MYTERM_RUST_DIRECT_CONFIG`. Direct only opens one configured hostname or IP address and scopes the saved shell to the pinned server certificate. The listener must be enabled separately on the server.

## Two Macs

Build the signed development bundle on both Macs.

```sh
bash script/build_and_run.sh --local-rust-terminal --bundle
```

On the server Mac, use a private directory and generate a certificate and 32-byte client credential. Replace `192.0.2.10` with the Mac's LAN or VPN address. Use a short, dedicated socket path for the development instance. Its session owner keeps the shell alive while clients disconnect or the frontend is replaced. Generate a distinct certificate and credential for each instance.

```sh
umask 077
mkdir ~/.myterm-direct
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
  -subj /CN=myterm-direct -keyout ~/.myterm-direct/key.pem -out ~/.myterm-direct/server.pem
openssl rand -out ~/.myterm-direct/credential 32
openssl x509 -in ~/.myterm-direct/server.pem -outform DER | shasum -a 256
dist/myterm-dev.app/Contents/MacOS/myterm-local-terminal ~/.myterm-direct/s \
  --direct 192.0.2.10:47478 ~/.myterm-direct/server.pem ~/.myterm-direct/key.pem ~/.myterm-direct/credential
```

Transfer the fingerprint and credential through a trusted channel. Keep the private key on the server. Anyone with the credential can operate the server's terminal, so keep its client-side copy in a private directory with mode `0600`. The server binds the specified address and port without changing firewall settings. If the listener cannot start, the frontend logs the error and keeps serving its local socket. Restart the server with a new credential to revoke the old one.

On the client Mac, save a JSON file owned and writable only by your user. Include the peer’s address, verified fingerprint and the absolute path to the credential.

```json
{
  "host": "192.0.2.10",
  "port": 47478,
  "serverCertificateSHA256": "<64 hexadecimal characters>",
  "clientCredentialFile": "/Users/yourname/.myterm-direct/credential"
}
```

Use an isolated development profile without relay sign-in. Keep the profile and configuration when restarting the client. On macOS 15 or later, allow local network access when the system asks. If you previously denied it, open **System Settings → Privacy & Security → Local Network** and allow MyTerm. [Apple local network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy).

```sh
open -n \
  --env "MYTERM_APPLICATION_SUPPORT_DIRECTORY=$HOME/.myterm-direct/client-profile" \
  --env "MYTERM_USER_DEFAULTS_SUITE=com.gordonbeeming.myterm.direct-checkpoint" \
  --env "MYTERM_RUST_DIRECT_CONFIG=$HOME/.myterm-direct/client.json" dist/myterm-dev.app
```

Start a shell and record the server and shell PIDs from the terminal window. Enter `checkpoint=41; printf '%s:%s\n' "$$" "$checkpoint"` and look for the expected output. Interrupt the direct network path while leaving the server running. Record when the terminal reports the stall. Restore the path, click **Reattach to Saved Shell** and measure how long it takes to show the two original PIDs. Quit and reopen the client, reattach again and check that `printf '%s:%s\n' "$$" "$checkpoint"` still reports the same values. Retry with one digit of the fingerprint changed to check peer rejection. Record both Macs, operating systems, network conditions and whether the route used a LAN or VPN. Keep the direct address reachable while blocking relay access to verify that the terminal continues to work. If you restart the frontend, its displayed PID changes while the owner and shell continue running.

## Headless checks

```sh
bash script/test_rust_direct.sh
```

The script starts the Rust TLS frontend and a separate PTY owner on loopback. It checks pin and credential rejection, input and output, a stalled frontend, and reconnection from a fresh Swift process after frontend replacement on the same port. The physical setup above exercises the signed app, SwiftTerm and the LAN or VPN.

## Direct checkpoint contract

The Unix socket keeps its existing ownership and code-signing checks. The optional TCP listener uses TLS 1.3 and a distinct ALPN value. The client pins the server's leaf certificate before sending the credential, and the server validates that credential before parsing terminal requests. The TLS frontend opens an authenticated owner stream using the existing lease. Pending handshakes have a bounded queue separate from local discovery, with at most eight candidates overall and four per source address. The owner applies the existing attachment and controller rules to all admitted clients.

The session ID remains on the Rust server. After disconnect, the client can explicitly attach again with the same ID. Duplicate start requests are refused while a shell is live. The client never replays queued input after losing the connection. The Direct frontend and client send independent one-second health records with a five-second client inactivity timeout. The health records end at the frontend, so they also work with an already-running compatible owner. The existing terminal frame and queue limits apply. Logs record listener or connection failures without credentials or terminal payloads.

The manually provisioned credential authorizes terminal access to the configured development instance. Direct only uses the configured endpoint while other local discovery and relay settings retain their own opt-ins. Approved personal account access uses the account trust workflow tracked in [native Mac routing and session recovery](https://github.com/GordonBeeming/myterm/issues/192).
