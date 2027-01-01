// Runs the Swift account client against a real myterm-server and the Worker, with no Mac app.
// Start it through script/test_account_end_to_end.sh, which builds both halves first.
import { execFile, execFileSync, spawn } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { copyFile, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { existsSync, rmSync } from "node:fs";
import { createServer as createPlain } from "node:http";
import { createServer as createSecure } from "node:https";
import { createRequire } from "node:module";
import { join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const repository = resolve(fileURLToPath(new URL("../../../..", import.meta.url)));
const relayDirectory = join(repository, "Services/relay-cloudflare");
const binary = process.env.MYTERM_E2E_SERVER;
// Only the relay, for a session run by hand.
const relayOnly = process.env.MYTERM_E2E_RELAY_ONLY === "1";
if (!process.env.MYTERM_E2E_ROOT || (!relayOnly && (!binary || !process.env.MYTERM_E2E_IDENTITY))) {
  throw new Error("Run this through script/test_account_end_to_end.sh");
}

const require = createRequire(join(relayDirectory, "package.json"));
const load = name => import(pathToFileURL(require.resolve(name)).href);
const { Miniflare, convertV4MiniflareOptions } = await load("miniflare");
const { WebSocketServer } = require("ws");
const test = name => import(pathToFileURL(join(relayDirectory, "test", name)).href);
const { migrate } = await test("migrations.mjs");
const { VirtualAuthenticator } = await test("virtual-authenticator.mjs");

const host = "myterm-relay-beta.gordonbeeming.dev";
const origin = "https://" + host;
const cleanups = [];
let cleaning;
let cleanupFailed = false;
// No step is waited on for ever: a socket or a child that never closes would otherwise keep the
// steps after it, which stop the processes and remove the folder, from running.
async function bounded(work, milliseconds, what) {
  let timer;
  const late = new Promise((_, failed) => {
    timer = setTimeout(() => failed(new Error(what + " did not finish in time")), milliseconds);
  });
  try { return await Promise.race([work, late]); }
  finally { clearTimeout(timer); }
}
const cleanUp = () => cleaning ??= (async () => {
  for (const cleanup of cleanups.reverse()) {
    try { await bounded(Promise.resolve().then(cleanup), 10_000, "a cleanup step"); }
    catch (error) {
      cleanupFailed = true;
      console.error("cleanup:", error.message);
    }
  }
})();
for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) {
  process.on(signal, () => cleanUp().then(() => process.exit(130)));
}

async function startRelay() {
  const manifest = JSON.parse(await readFile(join(relayDirectory, "wrangler.jsonc"), "utf8"));
  const relay = new Miniflare(convertV4MiniflareOptions({
    modules: true,
    scriptPath: join(relayDirectory, "dist/index.js"),
    compatibilityDate: "2026-11-27",
    compatibilityFlags: ["nodejs_compat"],
    d1Databases: { ACCOUNT_DB: "relay-account-db" },
    r2Buckets: { SECURITY_CONTROL: "relay-account-control" },
    durableObjects: { ACCOUNT_ROUTER: { className: "AccountRouter", useSQLite: true } },
    ratelimits: Object.fromEntries(manifest.ratelimits.map(({ name, ...binding }) => [name, binding])),
    bindings: {
      RELAY_CHANNEL: "beta", RELAY_ORIGIN: origin, RELAY_RP_ID: host, RELAY_REGISTRATION: "public",
      RELAY_REVISION: "0123456789012345678901234567890123456789",
      RELAY_OPERATOR_BOOTSTRAP: "fixture-only",
      RELAY_REGISTRATION_RATE_KEY: Buffer.alloc(32, 8).toString("base64url"),
    },
  }));
  cleanups.push(() => relay.dispose());
  process.chdir(relayDirectory); // migrate() reads "migrations/" from here.
  await migrate(relay);
  return relay;
}

const forwardedHeaders = ["authorization", "content-type", "myterm-nonce", "myterm-signature"];
const headersOf = request => Object.fromEntries(forwardedHeaders
  .filter(name => typeof request.headers[name] === "string")
  .map(name => [name, request.headers[name]]));

async function body(request) {
  const chunks = [];
  for await (const chunk of request) chunks.push(chunk);
  return Buffer.concat(chunks);
}

async function forward(world, request, response) {
  const result = await world.relay.dispatchFetch(origin + request.url, {
    method: request.method, headers: headersOf(request),
    body: ["GET", "HEAD"].includes(request.method) ? undefined : await body(request),
  });
  const reply = Buffer.from(await result.arrayBuffer());
  if (result.status >= 400) {
    world.failures.push(`${request.method} ${request.url} -> ${result.status} ${reply.toString().slice(0, 200)}`);
  }
  response.writeHead(result.status, { "content-type": "application/json" }).end(reply);
}

const sockets = new WebSocketServer({ noServer: true, maxPayload: 4 * 1024 * 1024 });

// Both the server (over TLS) and the Swift client (plain) reach the Worker's sockets through here.
async function upgrade(world, request, socket, head, delay) {
  const result = await world.relay.dispatchFetch(origin + request.url, {
    headers: { ...headersOf(request), Upgrade: "websocket" },
  });
  const upstream = result.webSocket;
  if (!upstream) {
    world.failures.push(`socket ${request.url} -> ${result.status} ${(await result.text()).slice(0, 200)}`);
    socket.end(`HTTP/1.1 ${result.status} Refused\r\nConnection: close\r\nContent-Length: 0\r\n\r\n`);
    return;
  }
  sockets.handleUpgrade(request, socket, head, client => {
    const close = (end, code, reason) => {
      const allowed = code === 1000 || (code >= 3000 && code < 5000);
      try { end.close(allowed ? code : 1000, allowed ? String(reason ?? "").slice(0, 120) : ""); } catch {}
    };
    upstream.accept();
    // Timers of one length fire in the order they were set, so frames stay in order.
    const later = delay ? work => setTimeout(work, delay) : work => work();
    upstream.addEventListener("message", event => {
      later(() => { if (client.readyState === 1) client.send(event.data); });
    });
    upstream.addEventListener("close", event => close(client, event.code, event.reason));
    client.on("message", (data, isBinary) => {
      later(() => { try { upstream.send(isBinary ? data : data.toString()); } catch { client.terminate(); } });
    });
    client.on("close", (code, reason) => close(upstream, code, reason));
    client.on("error", () => close(upstream, 1000));
    world.clients.add(client);
    client.on("close", () => world.clients.delete(client));
  });
}

async function listen(server, world, delay = 0) {
  server.on("upgrade", (request, socket, head) => {
    socket.on("error", () => {});
    upgrade(world, request, socket, head, delay).catch(error => {
      world.failures.push("socket " + error.message);
      socket.destroy();
    });
  });
  // closeAllConnections() leaves upgraded sockets open, and close() would wait on them for ever.
  const connections = new Set();
  server.on("connection", connection => {
    connections.add(connection);
    connection.on("close", () => connections.delete(connection));
  });
  await new Promise((done, failed) => server.once("error", failed).listen(0, "127.0.0.1", done));
  cleanups.push(() => new Promise(done => {
    server.close(done);
    for (const connection of connections) connection.destroy();
  }));
  return server.address().port;
}

async function authority(root) {
  const openssl = (...args) => execFileSync("openssl", args, { cwd: root, stdio: "pipe" });
  const curve = ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes"];
  openssl("req", "-x509", ...curve, "-keyout", "ca.key", "-out", "ca.pem", "-days", "2", "-subj", "/CN=test-ca");
  openssl("req", "-x509", ...curve, "-keyout", "leaf.key", "-out", "leaf.pem", "-days", "2", "-subj", "/CN=" + host,
    "-CA", "ca.pem", "-CAkey", "ca.key", "-addext", "subjectAltName=DNS:" + host,
    "-addext", "basicConstraints=critical,CA:FALSE", "-addext", "extendedKeyUsage=serverAuth");
  return { key: await readFile(join(root, "leaf.key")), cert: await readFile(join(root, "leaf.pem")) };
}

// `myterm-server enrollment …`, with its sign-in address handed to `signIn` when it prints one.
function enrollment(world, env, args, { input, signIn, onLine } = {}) {
  return new Promise((done, failed) => {
    const child = spawn(world.binary, ["enrollment", ...args], { env, stdio: ["pipe", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    let signing;
    const timer = setTimeout(() => {
      child.kill("SIGKILL");
      // "close" waits for the pipes, which a process it started may still hold.
      failed(new Error(`${args[0]} did not finish in time: ${stderr}`));
    }, 90_000);
    let answering;
    child.stdout.on("data", data => {
      stdout += data;
      if (onLine && !answering && stdout.includes("\n")) {
        const line = JSON.parse(stdout.slice(0, stdout.indexOf("\n")));
        answering = onLine(line).catch(error => { child.kill("SIGKILL"); failed(error); });
      }
    });
    child.stderr.on("data", data => {
      stderr += data;
      const address = stderr.match(/Sign in to continue: (\S+)\s/)?.[1];
      if (signIn && address && !signing) {
        signing = signIn(address).catch(error => { child.kill("SIGKILL"); failed(error); });
      }
    });
    child.stdin.end(input);
    child.on("error", failed);
    child.on("close", status => {
      clearTimeout(timer);
      if (status !== 0) {
        failed(new Error(`${args[0]} exited ${status}: ${stderr}\n${world.failures.slice(-4).join("\n")}`));
      } else {
        done(JSON.parse(stdout.trim().split("\n").at(-1)));
      }
    });
  });
}

// What the person's browser does with a sign-in address; returns where it is sent back to.
async function passkey(world, address) {
  const url = new URL(address);
  const registering = url.pathname === "/auth/register";
  const route = origin + (registering ? "/v1/passkeys/register" : "/v1/passkeys/login");
  const post = async (path, value) => {
    const response = await world.relay.dispatchFetch(route + path, {
      method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(value),
    });
    if (!response.ok) throw new Error(`${path} ${response.status} ${await response.text()}`);
    return response.json();
  };
  const redirectUri = url.searchParams.get("redirect_uri");
  const { publicKey } = await post("/options", {
    authorization: { redirectUri, codeChallenge: url.searchParams.get("code_challenge") },
  });
  const credential = registering ? world.authenticator.register(publicKey, origin)
    : world.authenticator.authenticate(publicKey, origin);
  const { code } = await post("/finish", { challenge: publicKey.challenge, credential });
  const callback = new URL(redirectUri);
  callback.searchParams.set("code", code);
  callback.searchParams.set("state", url.searchParams.get("state"));
  return callback.toString();
}

// Every process this run started carries the run's own folder in its command line, including the
// session owner, which the frontend detaches on purpose.
function stopProcesses(marker, signal = "SIGTERM") {
  const listing = execFileSync("ps", ["-axww", "-o", "pid=,command="], { encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
  for (const line of listing.split("\n")) {
    const [, pid, command] = line.match(/^\s*(\d+)\s+(.*)$/) ?? [];
    if (command?.includes(marker) && Number(pid) !== process.pid) {
      try { process.kill(Number(pid), signal); } catch {}
    }
  }
}

// One server's folder: its socket, its saved state, its account and its home.
async function prepareServer(world, key, name) {
  const root = join(world.root, key);
  const server = {
    name, root, socket: join(root, "terminal.sock"), account: join(root, "srv/server-account"),
    log: "",
  };
  // The socket lives here, and the server insists the folder is private.
  await mkdir(root, { mode: 0o700 });
  await mkdir(join(root, "home"));
  await mkdir(join(root, "srv/restore"), { recursive: true, mode: 0o700 });
  await mkdir(join(root, "work"));
  server.env = {
    ...world.env, HOME: join(root, "home"), TMPDIR: join(root, "work"),
    MYTERM_RESTORE_DIRECTORY: join(root, "srv/restore"),
  };
  return server;
}

const signInServer = world => async address => {
  const reply = await fetch(await passkey(world, address));
  if (!reply.ok) throw new Error("the server refused its sign-in callback: " + reply.status);
};

// As an update leaves it: the frontend started again from another build of the server. A copy in
// another place is another build to it, so what runs the sessions is now an earlier release's.
async function updateServer(world, server) {
  // A name of its own each time: a running program is never written over.
  world.updates = (world.updates ?? 0) + 1;
  const program = join(world.root, `myterm-server-updated-${world.updates}`);
  await copyFile(world.binary, program);
  sign(program);
  await stopFrontend(server);
  server.binary = program;
  startFrontend(world, server);
}

function startFrontend(world, server) {
  const child = spawn(server.binary ?? world.binary, [server.socket], { env: server.env, stdio: ["ignore", "pipe", "pipe"] });
  const keep = data => { server.log += data; };
  child.stdout.on("data", keep);
  child.stderr.on("data", keep);
  server.frontend = child;
}

async function stopFrontend(server) {
  const child = server.frontend;
  if (!child) return;
  if (child.exitCode === null && !child.signalCode) {
    // Not "close": the session owner it started keeps its stderr open for as long as it lives.
    const exited = new Promise(done => child.once("exit", done));
    child.kill("SIGKILL");
    await exited;
  }
  child.stdout.destroy();
  child.stderr.destroy();
}

// A part of an earlier release, already running when this release's frontend starts, as after an
// update. It is that release's own test program running the part.
async function startOld(world, server, kind, built, env) {
  const program = join(world.root, kind);
  await copyFile(built, program);
  sign(program);
  const child = spawn(program, [kind, "--ignored", "--nocapture", "--test-threads=1"], {
    env: { ...server.env, ...env }, stdio: ["ignore", "pipe", "pipe"],
  });
  const keep = data => { server.log += data; };
  child.stdout.on("data", keep);
  child.stderr.on("data", keep);
  cleanups.push(() => child.kill("SIGKILL"));
  await new Promise(done => setTimeout(done, 2_000));
  if (child.exitCode !== null) throw new Error(`the earlier ${kind} ended: ${server.log.slice(-2000)}`);
  return child.pid;
}

// The earlier release's own frontend starts a shell and leaves, so that the shell is running
// before this release's frontend is ever up.
async function startOldShell(world, server) {
  const program = join(world.root, "old_session_owner");
  const output = await new Promise((done, failed) => {
    execFile(program, ["old_frontend_launch", "--ignored", "--nocapture", "--test-threads=1"],
      { env: { ...server.env, MYTERM_OLD_SOCKET: server.socket }, timeout: 30_000, killSignal: "SIGKILL" },
      (error, stdout, stderr) => error ? failed(new Error(error.message + stdout + stderr)) : done(stdout));
  });
  const pid = output.match(/OLD-SHELL (\d+)/)?.[1];
  if (!pid) throw new Error("the earlier release started no shell: " + output);
  // Its session is the one old_frontend_launch names: sixteen bytes of 61.
  return { session: "3d3d3d3d-3d3d-3d3d-3d3d-3d3d3d3d3d3d", pid: Number(pid) };
}

// A conversation the earlier release's host holds, made straight on its socket, which it allows
// its own signed program, before this release's frontend is up.
async function makeOldConversation(world, server) {
  const program = join(world.root, "old_conversation_host");
  const output = await new Promise((done, failed) => {
    execFile(program, ["old_conversation_make", "--ignored", "--nocapture", "--test-threads=1"], {
      env: {
        ...server.env, MYTERM_OLD_SOCKET: join(server.root, "conversation-host.sock"),
        MYTERM_OLD_FOLDER: join(server.root, "work"),
      },
      timeout: 60_000, killSignal: "SIGKILL",
    }, (error, stdout, stderr) => error ? failed(new Error(error.message + stdout + stderr)) : done(stdout));
  });
  const id = output.match(/OLD-CONVERSATION (\S+)/)?.[1];
  if (!id) throw new Error("the earlier release made no conversation: " + output);
  return id;
}

// The first server's session owners, by which release they are.
function owners(world) {
  const server = world.servers.first;
  const listing = execFileSync("ps", ["-axww", "-o", "pid=,command="], { encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
  const lines = listing.split("\n").map(line => line.match(/^\s*(\d+)\s+(.*)$/)).filter(Boolean);
  return {
    current: lines.filter(([, , command]) => command.endsWith("session-owner " + server.socket))
      .map(([, pid]) => Number(pid)),
    earlier: lines.filter(([, , command]) => command.startsWith(join(world.root, "old_session_owner") + " "))
      .map(([, pid]) => Number(pid)),
  };
}

// The server only starts when it carries its development signature, the way build_and_run.sh
// signs it.
function sign(program) {
  execFileSync("codesign", ["--force", "--sign", process.env.MYTERM_E2E_IDENTITY, "--options", "runtime",
    "--identifier", "com.gordonbeeming.myterm.dev.local-terminal", program], { stdio: "pipe", timeout: 60_000 });
}

async function join_(world) {
  const first = world.servers.first;
  const second = await prepareServer(world, "b", "Second server");
  const joined = await enrollment(world, second.env,
    ["join-account", second.account, "--relay", origin, "--name", second.name], {
      signIn: signInServer(world),
      onLine: line => enrollment(world, first.env, ["approve", first.account, line.requestID],
        { input: line.code + "\n" }),
    });
  if (joined.state !== "ready") throw new Error("join-account ended " + JSON.stringify(joined));
  world.servers.second = second;
  startFrontend(world, second);
  cleanups.push(() => stopFrontend(second));
  return record(second, joined);
}

const record = (server, ready) => ({
  id: ready.serverEndpointID, signingKey: ready.signingKey, name: server.name,
  folder: join(server.root, "work"),
});

// The owner turns conversations off and then joins the account again, as after a reinstall.
async function rejoinWithConversationsOff(world) {
  const server = world.servers.second;
  await enrollment(world, server.env, ["conversations", server.account, "off"]);
  const joined = await enrollment(world, server.env,
    ["join-account", server.account, "--relay", origin, "--name", server.name], { signIn: signInServer(world) });
  if (joined.state !== "ready") throw new Error("join-account ended " + JSON.stringify(joined));
  await stopFrontend(server);
  stopProcesses(server.root + "/", "SIGKILL");
  startFrontend(world, server);
  // A host is started within a second of the frontend when conversations are on.
  await new Promise(done => setTimeout(done, 4_000));
  const processes = execFileSync("ps", ["-axww", "-o", "command="], { encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
  return {
    host: processes.includes("conversation-host " + server.root + "/"),
    marker: existsSync(join(server.root, "conversations.enabled")),
  };
}

async function control(world, request, response) {
  try {
    const input = request.method === "POST" ? JSON.parse((await body(request)).toString() || "{}") : {};
    let output = {};
    const first = world.servers.first;
    if (request.url === "/test/world") {
      output = {
        relayOrigin: origin, server: world.first, localHTTPPort: world.localHTTPPort,
        localAPIPort: world.localAPIPort, pagesPort: world.pagesPort, vitePort: world.vitePort ?? null,
        oldHost: Boolean(process.env.MYTERM_E2E_OLD_HOST), ownerPid: world.ownerPid ?? null,
        oldShell: world.oldShell ?? null,
        oldConversation: world.oldConversation ?? null,
        folder: join(world.root, "client"),
      };
    } else if (request.url === "/test/touch-vite") {
      await world.touchVite();
    } else if (request.url === "/test/owners") {
      output = owners(world);
    } else if (request.url === "/test/signin") {
      output = { callback: await passkey(world, input.url) };
    } else if (request.url === "/test/approve") {
      output = await enrollment(world, first.env, ["approve", first.account, input.requestID],
        { input: input.code + "\n" });
    } else if (request.url === "/test/join") {
      output = await join_(world);
    } else if (request.url === "/test/rejoin-conversations-off") {
      output = await rejoinWithConversationsOff(world);
    } else if (request.url === "/test/update-server") {
      await updateServer(world, world.servers[input.which]);
    } else if (request.url === "/test/remove-device") {
      output = await enrollment(world, first.env, ["remove-device", first.account, input.endpoint]);
    } else if (request.url === "/test/restart-server") {
      const server = world.servers[input.which];
      await stopFrontend(server);
      // "whole" is a restart of the computer's server: its session owner and hosts go too.
      if (input.whole) stopProcesses(server.socket.replace(/terminal\.sock$/, ""), "SIGKILL");
      startFrontend(world, server);
    } else {
      throw new Error("unknown control " + request.url);
    }
    response.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify(output));
  } catch (error) {
    response.writeHead(599, { "content-type": "text/plain" }).end(error.message);
  }
}

// Pages that say what reached them, for the browser proxy's header rewriting, and a real Vite dev
// server when E2E_VITE names vite's bin/vite.js.
async function browserPages(world, root) {
  const files = Array.from({ length: 20 }, () => randomBytes(1_048_576));
  const sums = files.map(file => createHash("sha256").update(file).digest("hex"));
  const seen = request => JSON.stringify(Object.fromEntries(
    ["host", "origin", "referer", "cookie"].map(name => [name, request.headers[name] ?? ""])));
  const pages = createPlain((request, response) => {
    const port = pages.address().port;
    const file = /^\/file\/(\d+)$/.exec(request.url);
    if (file) return response.end(files[Number(file[1])]);
    if (request.url === "/sums") return response.end(JSON.stringify(sums));
    if (request.url === "/set-cookie") {
      response.setHeader("set-cookie", "seen=yes; Domain=localhost; Path=/");
    }
    if (request.url === "/redirect") {
      return response.writeHead(302, { location: `http://localhost:${port}/echo` }).end();
    }
    response.end(seen(request));
  });
  const sockets = new WebSocketServer({ server: pages });
  sockets.on("connection", (client, request) => client.on("message", () => client.send(seen(request))));
  await new Promise((done, failed) => pages.once("error", failed).listen(0, "127.0.0.1", done));
  cleanups.push(() => new Promise(done => {
    for (const client of sockets.clients) client.terminate();
    pages.closeAllConnections();
    pages.close(done);
  }));
  world.pagesPort = pages.address().port;

  if (!process.env.E2E_VITE) return;
  const site = join(root, "site");
  await mkdir(site);
  await writeFile(join(site, "index.html"), '<!doctype html><script type="module" src="/main.js"></script>');
  await writeFile(join(site, "version.js"), "export const version = 'one'\n");
  await writeFile(join(site, "main.js"),
    "import { version } from './version.js'\nimport.meta.hot.accept('./version.js', () => version)\n");
  const holder = createPlain();
  await new Promise(done => holder.listen(0, "127.0.0.1", done));
  const port = holder.address().port;
  await new Promise(done => holder.close(done));
  const vite = spawn(process.execPath, [process.env.E2E_VITE, site, "--port", String(port), "--strictPort"],
    { cwd: site, stdio: "ignore" });
  cleanups.push(() => { vite.kill("SIGKILL"); });
  for (let attempt = 0; ; attempt += 1) {
    try {
      await fetch(`http://localhost:${port}/`);
      break;
    } catch (error) {
      if (attempt > 150) throw new Error("vite did not start", { cause: error });
      await new Promise(done => setTimeout(done, 100));
    }
  }
  world.vitePort = port;
  world.touchVite = () => writeFile(join(site, "version.js"), "export const version = 'two'\n");
}

async function main() {
  // Made by the script, which checks that nothing is left running in it or of it.
  const root = process.env.MYTERM_E2E_ROOT;
  await mkdir(join(root, "client"));
  cleanups.push(() => rm(root, { recursive: true, force: true }));
  cleanups.push(() => { stopProcesses(root, "SIGKILL"); });
  // Miniflare answers SIGTERM by exiting at once, before any of the steps above has run.
  process.on("exit", () => {
    stopProcesses(root, "SIGKILL");
    rmSync(root, { recursive: true, force: true });
  });
  const world = {
    root, failures: [], clients: new Set(), authenticator: new VirtualAuthenticator(), servers: {},
  };
  // A copy is signed, leaving the build folder's binary alone.
  if (!relayOnly) {
    world.binary = join(root, "myterm-server");
    await copyFile(binary, world.binary);
    sign(world.binary);
  }
  world.relay = await startRelay();

  const secure = createSecure(await authority(root), (request, response) => {
    forward(world, request, response).catch(error => response.destroy(error));
  });
  const securePort = await listen(secure, world);
  const plain = createPlain((request, response) => {
    const handler = request.url.startsWith("/test/") ? control : forward;
    handler(world, request, response).catch(error => response.destroy(error));
  });
  // E2E_DELAY_MS holds back each frame of the Swift client's socket, in both directions.
  const plainPort = await listen(plain, world, Number(process.env.E2E_DELAY_MS ?? 0));
  if (relayOnly) {
    const settings = {
      relayOrigin: origin,
      relayHTTP: `http://127.0.0.1:${plainPort}`,
      signIn: `http://127.0.0.1:${plainPort}/test/signin`,
      serverEnvironment: {
        MYTERM_TEST_RELAY_ADDRESS: "127.0.0.1:" + securePort,
        MYTERM_TEST_RELAY_CA: join(root, "ca.pem"),
        MYTERM_TEST_NO_BROWSER: "1",
      },
    };
    await writeFile(join(root, "relay.json"), JSON.stringify(settings, null, 2));
    console.log(`relay running until interrupted; settings in ${join(root, "relay.json")}`);
    await new Promise(() => {}); // A signal cleans up and exits.
  }
  // Every four bytes name the download and their place in it, so that the test can say which bytes
  // arrived where they should not.
  const numbered = download => {
    const bytes = Buffer.alloc(1_048_576);
    for (let word = 0; word < bytes.length / 4; word += 1) bytes.writeUInt32BE(download * 2 ** 18 + word, word * 4);
    return bytes;
  };
  // Random, so that a piece lost, repeated or out of place changes its checksum.
  const big = randomBytes(50 * 1_048_576);
  const answers = {
    "/big": big, "/big.sha256": createHash("sha256").update(big).digest("hex"),
  };
  const local = createPlain((request, response) => {
    const download = /^\/numbered\/(\d+)$/.exec(request.url);
    response.end(download ? numbered(Number(download[1])) : answers[request.url] ?? "hello from " + request.url);
  });
  const echo = new WebSocketServer({ server: local });
  echo.on("connection", client => client.on("message", data => client.send("echo:" + data)));
  await new Promise((done, failed) => local.once("error", failed).listen(0, "127.0.0.1", done));
  cleanups.push(() => new Promise(done => {
    for (const client of echo.clients) client.terminate();
    local.closeAllConnections();
    local.close(done);
  }));
  world.localHTTPPort = local.address().port;
  // A second port, as an API beside a dev server.
  const api = createPlain((request, response) => response.end("api answered " + request.url));
  const apiEcho = new WebSocketServer({ server: api });
  apiEcho.on("connection", client => client.on("message", data => client.send("echo:" + data)));
  await new Promise((done, failed) => api.once("error", failed).listen(0, "127.0.0.1", done));
  cleanups.push(() => new Promise(done => {
    for (const client of apiEcho.clients) client.terminate();
    api.closeAllConnections();
    api.close(done);
  }));
  world.localAPIPort = api.address().port;

  await browserPages(world, root);

  world.env = Object.fromEntries(Object.entries(process.env)
    // What the caller's own terminal or agent set is not this test's: none of it may reach the
    // shells the test opens.
    .filter(([name]) => !/^(MYTERM|CLAUDE|ANTHROPIC)/.test(name)));
  Object.assign(world.env, {
    SHELL: "/bin/sh",
    MYTERM_TEST_RELAY_ADDRESS: "127.0.0.1:" + securePort,
    MYTERM_TEST_RELAY_CA: join(root, "ca.pem"),
    MYTERM_TEST_NO_BROWSER: "1",
  });

  const first = await prepareServer(world, "a", "First server");
  world.servers.first = first;
  const created = await enrollment(world, first.env,
    ["create-account", first.account, "--relay", origin, "--name", first.name],
    { signIn: signInServer(world) });
  if (created.state !== "ready") throw new Error("create-account ended " + JSON.stringify(created));
  world.first = record(first, created);
  if (process.env.MYTERM_E2E_OLD_OWNER) {
    world.ownerPid = await startOld(world, first, "old_session_owner", process.env.MYTERM_E2E_OLD_OWNER,
      { MYTERM_OLD_SOCKET: first.socket });
    world.oldShell = await startOldShell(world, first);
  }
  if (process.env.MYTERM_E2E_OLD_HOST) {
    await startOld(world, first, "old_conversation_host", process.env.MYTERM_E2E_OLD_HOST, {
      MYTERM_OLD_SOCKET: join(first.root, "conversation-host.sock"),
      MYTERM_OLD_STATE: join(first.root, "srv/restore/conversations"),
    });
    world.oldConversation = await makeOldConversation(world, first);
  }
  startFrontend(world, first);
  cleanups.push(() => stopFrontend(first));
  console.log("harness: server enrolled and running");

  const tests = spawn("swift", ["test", "--package-path", join(repository, "Packages/MyTermRemote"),
    "--filter", "accountEndToEnd"], {
    env: {
      ...Object.fromEntries(Object.entries(process.env).filter(([name]) => !name.startsWith("MYTERM"))),
      MYTERM_E2E_CONTROL: "http://127.0.0.1:" + plainPort,
    },
    stdio: ["ignore", "pipe", "pipe"],
    // Its own process group, so that what `swift test` starts can be stopped with it.
    detached: true,
  });
  let output = "";
  const show = data => { output += data; process.stdout.write(data); };
  tests.stdout.on("data", show);
  tests.stderr.on("data", show);
  const stopTests = () => {
    try { process.kill(-tests.pid, "SIGKILL"); }
    catch (error) { if (error.code !== "ESRCH") throw error; }
  };
  cleanups.push(stopTests);
  const closed = new Promise(done => tests.once("close", done));
  const status = await bounded(new Promise((done, failed) => tests.once("error", failed).once("exit", done)),
    9 * 60_000, "swift test");
  // The last of its output; something it left behind could hold the pipes open.
  await bounded(closed, 5_000, "the end of the test output").catch(error => console.error(error.message));
  stopTests();
  // A filter that matches nothing exits 0, which must not read as a pass.
  const passed = status === 0 && output.includes("E2E complete");
  if (!passed) {
    console.log("\n--- relay refusals ---\n" + world.failures.slice(-20).join("\n"));
    for (const server of Object.values(world.servers)) {
      console.log(`--- ${server.name} log ---\n` + server.log.slice(-4000));
      const log = await readFile(server.socket + ".log", "utf8").catch(() => "");
      if (log) console.log(`--- ${server.name} file log ---\n` + log.slice(-4000));
    }
  }
  return passed ? 0 : 1;
}

let code = 1;
try { code = await main(); }
catch (error) { console.error(error.message); }
finally { await cleanUp(); }
process.exit(cleanupFailed ? 1 : code);
