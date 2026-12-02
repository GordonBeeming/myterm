#!/usr/bin/env python3
"""Exercise Developer ID builds with two disposable, same-user server instances."""

import argparse
from contextlib import contextmanager
import ctypes
import hashlib
import json
import os
from pathlib import Path
import plistlib
import pwd
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
from urllib.parse import unquote, urlparse
import uuid


TOOL = "MyTermServerManager"
SERVER_NAMES = {"myterm-server", "myterm-local-terminal"}
MANIFEST = "Contents/Resources/MyTermServerManifest.json"
REQUIREMENT = (
    'anchor apple generic and identifier "com.gordonbeeming.myterm" '
    'and certificate leaf[subject.OU] = "89DBN36T4T" '
    "and certificate 1[field.1.2.840.113635.100.6.2.6] exists "
    "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
)
INSTALL_ROOT = "Library/Application Support/MyTerm Server"


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def command(*args, timeout=45):
    return subprocess.run(args, capture_output=True, text=True, timeout=timeout, check=False)


def success(*args, timeout=45):
    result = command(*args, timeout=timeout)
    check(result.returncode == 0, result.stderr.strip() or result.stdout.strip()
          or f"{Path(args[0]).name} exited {result.returncode}")
    return result.stdout


def write_json(path, value):
    temporary = path.with_suffix(".new")
    with temporary.open("w") as output:
        output.write(json.dumps(value, indent=2, sort_keys=True) + "\n")
        output.flush()
        os.fsync(output.fileno())
    temporary.replace(path)


def payload_directory(executable):
    """The generation directory of a server or manager. A bundled server sits three levels
    deeper, in MyTerm Server.app/Contents/MacOS, so its immediate parent is not the directory."""
    executable = Path(executable)
    if executable.name in SERVER_NAMES and executable.parent.name == "MacOS" \
            and executable.parent.parent.name == "Contents" \
            and executable.parent.parent.parent.name == "MyTerm Server.app":
        return executable.parent.parent.parent.parent
    return executable.parent


def url_path(value):
    parsed = urlparse(value)
    check(parsed.scheme == "file" and not parsed.netloc, "Unexpected path in manager status.")
    return Path(unquote(parsed.path))


def swift_string_literal(value):
    escaped = []
    for character in value:
        codepoint = ord(character)
        if character in ('"', '\\'):
            escaped.append('\\' + character)
        elif codepoint < 0x20 or codepoint >= 0x7f:
            escaped.append(f"\\u{{{codepoint:x}}}")
        else:
            escaped.append(character)
    return '"' + ''.join(escaped) + '"'


def app_manager(app):
    return app / "Contents/MacOS" / TOOL


def manifest(app):
    return json.loads((app / MANIFEST).read_text())


def verify_app(app):
    tool = app_manager(app)
    success("/usr/bin/codesign", "--verify", "--deep", "--strict", "-R", "=" + REQUIREMENT, app)
    verdict = success("/usr/sbin/spctl", "--assess", "--raw", "--type", "execute", app)
    assessment = plistlib.loads(verdict.strip().encode())
    check(assessment["assessment:verdict"]
          and assessment["assessment:authority"]["assessment:authority:source"] == "Notarized Developer ID",
          "Gatekeeper did not confirm Apple notarization for the rehearsal app.")
    requirement = REQUIREMENT.replace('identifier "com.gordonbeeming.myterm"',
                                      'identifier "com.gordonbeeming.myterm.server-manager"')
    success("/usr/bin/codesign", "--verify", "--strict", "-R", "=" + requirement, tool)
    check(executable_digest(tool) == manifest(app)["managerSHA256"],
          "The rehearsal manager does not match the notarized app's sealed manifest.")


@contextmanager
def cleanup_after(cleanup):
    try:
        yield
    except BaseException:
        try:
            cleanup()
        except (RuntimeError, OSError, ValueError, subprocess.TimeoutExpired) as error:
            print(f"Cleanup also failed: {error}", file=sys.stderr)
        raise
    else:
        cleanup()


def stop_child(child):
    if child.poll() is not None:
        return
    child.terminate()
    try:
        child.wait(timeout=5)
    except subprocess.TimeoutExpired:
        child.kill()
        child.wait(timeout=5)


def selected_server_digest(signed, executable):
    """The digest a release records for the server at this path: the bundle's own executable
    when the payload runs from MyTerm Server.app, the standalone one otherwise."""
    if "MyTerm Server.app/Contents/MacOS" in str(executable):
        return signed["serverBundleSHA256"]
    return signed["serverSHA256"]


def executable_digest(path):
    digest = hashlib.sha256()
    with path.open("rb") as data:
        for block in iter(lambda: data.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def process_started(pid):
    return success("/usr/bin/env", "TZ=UTC", "/bin/ps", "-p", str(pid), "-o", "lstart=").strip()


def process_executable(pid):
    libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
    path = ctypes.create_string_buffer(4096)
    check(libproc.proc_pidpath(pid, path, len(path)) > 0, "Could not identify the disposable frontend executable.")
    return Path(os.fsdecode(path.value))


class Trial:
    def __init__(self, directory, baseline):
        check(os.geteuid() != 0, "Run as a non-root macOS test user.")
        self.directory = directory
        self.baseline = baseline
        # A baseline manager that predates the server bundle rejects a live frontend running from
        # it, so status and uninstall after the upgrade use the manager that performed it. The
        # record survives into a later cleanup run, which only receives the baseline app.
        self.upgraded_record = directory / "upgraded-app.json"
        # Verifying the recorded app needs its volume mounted, which a resumed cleanup cannot
        # assume. Fault cleanup (resume the frontend, remove the ACL) must not wait on that, so
        # verification happens when a manager is first needed.
        self.recorded_manager = None
        self.verified_manager = None
        if self.upgraded_record.is_file():
            self.recorded_manager = json.loads(self.upgraded_record.read_text())
        self.install_root = Path(pwd.getpwuid(os.geteuid()).pw_dir).resolve() / INSTALL_ROOT
        self.fault_path = directory / "fault.json"

    def manager(self, executable, action, instance, *options, failure=None):
        check(re.fullmatch(r"upgrade-[0-9a-f]{12}(?:-pin)?", instance), "Unexpected trial instance.")
        for _ in range(40):
            result = command(executable, action, "--instance", instance, *options)
            if "Another operation is using this server instance" not in result.stderr:
                break
            time.sleep(0.1)
        if failure:
            check(result.returncode != 0 and failure in result.stderr,
                  f"{action}: expected {failure!r}, got {result.returncode} {result.stderr.strip()}")
            return failure
        check(result.returncode == 0, f"{action}: {result.stderr.strip()}")
        status = json.loads(result.stdout)
        check(status["instance"] == instance and status["ownerUID"] == os.geteuid(), "Unexpected instance owner.")
        check(url_path(status["stateDirectory"]) == self.install_root / instance / "state",
              "Unexpected instance state location.")
        return status

    def use_upgraded_manager(self, app):
        """Record the verified manager that will clean up. Call before the first activation: an
        interrupted run may leave a frontend a baseline manager rejects."""
        record = {"app": str(app), "managerSHA256": executable_digest(Path(app_manager(app)))}
        write_json(self.upgraded_record, record)
        self.recorded_manager = record
        self.verified_manager = app

    def manager_app(self):
        """The app whose manager runs status and uninstall: the baseline until an upgrade was
        recorded, then that app after the same signature and digest checks as the baseline."""
        if self.recorded_manager is None:
            return self.baseline
        if self.verified_manager is None:
            app = Path(self.recorded_manager["app"])
            try:
                verify_app(app)
                check(executable_digest(Path(app_manager(app))) == self.recorded_manager["managerSHA256"],
                      "The recorded cleanup manager changed since the upgrade started.")
            except (RuntimeError, OSError, subprocess.TimeoutExpired) as error:
                raise RuntimeError(f"The upgraded app recorded for cleanup, {app}, cannot be verified ({error}). "
                                   "Mount or restore it and run cleanup again; the frontend was already resumed.") from error
            self.verified_manager = app
        return self.verified_manager

    def status(self, instance):
        return self.manager(app_manager(self.manager_app()), "status", instance)

    def load(self):
        directory = self.directory.stat()
        check(self.directory.is_dir() and directory.st_uid == os.geteuid() and directory.st_mode & 0o077 == 0,
              "The trial directory must be private and owned by the current user.")
        descriptor = json.loads((self.directory / "trial.json").read_text())
        primary = descriptor["primary"]
        instance = primary["instance"]
        pinned = descriptor["pinned"]["instance"]
        check(re.fullmatch(r"upgrade-[0-9a-f]{12}", instance) and pinned == instance + "-pin",
              "Invalid disposable instance pair.")
        signed = manifest(self.baseline)
        check((primary["version"], primary["build"], primary["payloadSHA256"])
              == (signed["version"], signed["build"], signed["serverSHA256"]),
              "Supply the original baseline app.")
        self.primary = instance
        self.pinned = pinned
        self.descriptor = descriptor
        return descriptor

    def prepare(self):
        self.directory.mkdir(mode=0o700)
        self.primary = "upgrade-" + uuid.uuid4().hex[:12]
        self.pinned = self.primary + "-pin"
        for instance in (self.primary, self.pinned):
            check(not (self.install_root / instance).exists(), "Refusing to reuse an existing instance.")
        app = app_manager(self.baseline)
        try:
            primary = self.manager(app, "install", self.primary, "--startup", "manual",
                                   "--no-auto-update", "--source-app", self.baseline)
            pinned = self.manager(app, "install", self.pinned, "--startup", "manual", "--pin", primary["version"],
                                  "--source-app", self.baseline)
            check(primary["instanceID"] != pinned["instanceID"] and primary["socketPath"] != pinned["socketPath"],
                  "The installed instances share an identity or socket.")
            write_json(self.directory / "trial.json", {"primary": primary, "pinned": pinned})
            source = self.directory / "main.swift"
            template = Path(__file__).with_name("macos_headless_upgrade_probe.swift").read_text()
            source.write_text(
                f'let trialSocket = {swift_string_literal(primary["socketPath"])}\n'
                f'let trialDirectory = {swift_string_literal(str(self.directory))}\n' + template)
            probe = self.directory / "probe"
            success("/usr/bin/xcrun", "swiftc", "-lbsm", "-o", probe, source, timeout=90)
            print(f"Socket {primary['socketPath']}\nSource {source}\nExecutable {probe}", flush=True)
        except BaseException:
            try:
                self.cleanup()
            except (RuntimeError, OSError, ValueError, subprocess.TimeoutExpired) as error:
                print(f"Cleanup also failed: {error}", file=sys.stderr)
            raise

    def cleanup(self):
        errors = []
        for action in (self.remove_fault, lambda: (self.directory / "probe").unlink(missing_ok=True)):
            try:
                action()
            except (RuntimeError, OSError, ValueError, subprocess.TimeoutExpired) as error:
                errors.append(str(error))
        for instance in (self.primary, self.pinned):
            root = self.install_root / instance
            if not (root / "installation.json").exists():
                if root.exists():
                    errors.append(f"{instance}: partial installation has no receipt at {root}. Inspect the trial directory before removing it.")
                continue
            try:
                status = self.status(instance)
                if hasattr(self, "descriptor"):
                    expected = next(self.descriptor[role] for role in ("primary", "pinned")
                                    if self.descriptor[role]["instance"] == instance)
                    check(status["instanceID"] == expected["instanceID"], "Cleanup found a different installation identity.")
                result = self.manager(app_manager(self.manager_app()), "uninstall", instance, "--confirm-stop", "--erase")
                check(not result["installed"] and not (root / "state").exists(), "Disposable state was not removed.")
            except (RuntimeError, OSError, subprocess.TimeoutExpired) as error:
                errors.append(f"{instance}: {error}")
        check(not errors, "Trial cleanup needs attention: " + "; ".join(errors))

    def resume_frontend(self, fault):
        pid = fault["pid"]
        check(isinstance(pid, int) and pid > 1, "Unexpected recorded frontend PID.")
        result = command("/usr/bin/env", "TZ=UTC", "/bin/ps", "-p", str(pid), "-o", "lstart=", timeout=5)
        if result.returncode != 0 or result.stdout.strip() != fault["started"]:
            return
        folder = self.install_root / self.primary / "payloads" / fault["generation"]
        executable = process_executable(pid).resolve()
        check(re.fullmatch(r"[0-9a-f]{64}", fault["generation"])
              and executable.name in SERVER_NAMES and payload_directory(executable) == folder.resolve(),
              "The recorded frontend PID now belongs to a different executable.")
        try:
            os.kill(pid, signal.SIGCONT)
        except ProcessLookupError:
            return

    def remove_fault(self):
        if not self.fault_path.exists():
            return
        fault = json.loads(self.fault_path.read_text())
        errors = []
        try:
            self.resume_frontend(fault)
        except (RuntimeError, OSError, ValueError, subprocess.TimeoutExpired) as error:
            errors.append(str(error))
        try:
            if candidate := fault.get("aclGeneration"):
                check(re.fullmatch(r"[0-9a-f]{64}", candidate), "Unexpected recorded candidate generation.")
                manager = self.install_root / self.primary / "payloads" / candidate / TOOL
                if manager.is_file():
                    check(manager.resolve() == manager and not manager.is_symlink()
                          and executable_digest(manager) == fault["managerSHA256"],
                          "The recorded candidate manager no longer matches its sealed bytes.")
                    owner = pwd.getpwuid(os.geteuid()).pw_name
                    acl = f"user:{owner} deny execute"
                    listing = success("/bin/ls", "-lde", manager, timeout=5)
                    if any(line.split(": ", 1)[-1].strip() == acl for line in listing.splitlines()[1:]):
                        success("/bin/chmod", "-a", acl, manager, timeout=5)
        except (RuntimeError, OSError, ValueError, subprocess.TimeoutExpired) as error:
            errors.append(str(error))
        check(not errors, "Could not clear the startup fault: " + "; ".join(errors))
        self.fault_path.unlink()

    def identity(self, status, create=False):
        executable = url_path(status["executable"])
        state = url_path(status["stateDirectory"])
        key = state / "authority-signing.key"
        if not create:
            check(key.is_file(), "The original enrollment authority key is missing.")
            success(executable, "enrollment", "key-access", state)
        identity = json.loads(success(executable, "enrollment", "authority-identity", state))
        if create:
            success(executable, "enrollment", "key-access", state)
        return (hashlib.sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest(), key.stat().st_ino)

    def activate(self, candidate, *, source=None, failure=None, options=()):
        return self.manager(app_manager(candidate), "update", self.primary, "--source-app", source or candidate,
                            *options, failure=failure)

    def start_foreground(self, installed):
        manager = url_path(installed["manager"])
        with (self.directory / "original-frontend.log").open("x") as output:
            process = subprocess.Popen([manager, "run", "--instance", self.primary], stdin=subprocess.DEVNULL,
                                       stdout=output, stderr=subprocess.STDOUT)
        # Reap the outgoing process during replacement so the manager can
        # observe its original process incarnation disappear promptly.
        threading.Thread(target=process.wait, daemon=True).start()
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline and process.returncode is None:
            status = self.status(self.primary)
            if status.get("frontendPID") == process.pid and status.get("sessionOwnerPID"):
                return process, status, process_started(process.pid)
            time.sleep(0.05)
        raise RuntimeError("The original foreground frontend did not become ready.")

    def activate_with_startup_fault(self, candidate, before, original, initial_start):
        signed = manifest(candidate)
        generation = hashlib.sha256((signed["serverSHA256"] + signed["managerSHA256"]).encode()).hexdigest()
        root = self.install_root / self.primary
        journal = root / "activation.json"
        manager = root / "payloads" / generation / TOOL
        owner = pwd.getpwuid(os.geteuid()).pw_name
        active = self.status(self.primary)
        same_instance(before, active)
        pid = original.pid
        check(original.returncode is None and pid == before["frontendPID"] == active["frontendPID"]
              and process_started(pid) == initial_start and process_executable(pid) == url_path(before["executable"]),
              "The original frontend changed before the startup trial.")

        # Hold the old frontend at the existing handoff boundary, after the
        # production updater's provenance and owner preflight have passed. Only
        # the staged manager loses execute access. Its verified bytes stay intact.
        arguments = [app_manager(candidate), "update", "--instance", self.primary, "--source-app", candidate]
        with (self.directory / "fault-update.log").open("x+") as diagnostic:
            fault = {"pid": pid, "started": initial_start,
                     "generation": payload_directory(url_path(before["executable"])).name}
            write_json(self.fault_path, fault)
            update = None
            injected = False
            os.kill(pid, signal.SIGSTOP)
            try:
                update = subprocess.Popen(arguments, stdin=subprocess.DEVNULL, stdout=diagnostic, stderr=subprocess.STDOUT)
                deadline = time.monotonic() + 15
                while time.monotonic() < deadline and update.poll() is None:
                    if journal.is_file():
                        record = json.loads(journal.read_text())
                        if record["phase"] == "switching":
                            check(payload_directory(url_path(record["candidate"]["executable"])) == manager.parent
                                  and record["owner"]["pid"] == before["sessionOwnerPID"],
                                  "The activation journal refers to a different owner or payload.")
                            check(executable_digest(manager) == signed["managerSHA256"],
                                  "The candidate manager was not staged intact.")
                            fault["aclGeneration"] = generation
                            fault["managerSHA256"] = signed["managerSHA256"]
                            write_json(self.fault_path, fault)
                            success("/bin/chmod", "+a#", "0", f"user:{owner} deny execute", manager, timeout=5)
                            injected = True
                            write_json(self.directory / "switching.json", {
                                "phase": record["phase"], "sessionOwnerPID": before["sessionOwnerPID"],
                                "frontendPID": pid, "candidateVersion": signed["version"],
                                "candidateManagerSHA256": signed["managerSHA256"],
                            })
                            break
                    time.sleep(0.015)
            except BaseException:
                with cleanup_after(lambda: stop_child(update) if update is not None else None):
                    with cleanup_after(lambda: self.resume_frontend(fault)):
                        raise
            else:
                try:
                    self.resume_frontend(fault)
                    if update is not None:
                        result = update.wait(timeout=30)
                except BaseException:
                    with cleanup_after(lambda: stop_child(update) if update is not None else None):
                        raise
            diagnostic.seek(0)
            message = diagnostic.read().strip()
            check(injected, f"The updater did not reach the startup fault boundary. {message}")
            check(result != 0 and "The previous server is serving" in message, message)
            check(executable_digest(manager) == signed["managerSHA256"], "The fault changed the sealed manager bytes.")
        return "The previous server is serving"


def wait_for_probe(process, directory, accept, description):
    deadline = time.monotonic() + 25
    while time.monotonic() < deadline:
        records = (directory / "probe.jsonl").read_text().split("\n")[:-1]
        events = [json.loads(record) for record in records]
        if accept(events):
            return events
        if process.poll() is not None:
            raise RuntimeError((directory / "probe.stderr").read_text().strip() or "The signed probe stopped unexpectedly.")
        time.sleep(0.05)
    raise RuntimeError(f"The probe did not report {description}.")


def same_instance(before, after):
    for field in ("instanceID", "sessionOwnerPID", "stateDirectory", "socketPath", "ownerUID"):
        check(before[field] == after[field], f"The live instance changed {field}.")


def process_identity(attachment, foreground):
    shell = attachment["shellPID"]
    child = foreground["foregroundPID"]
    check(shell != child, "The command must run as a separate foreground process.")
    identities = {}
    for name, pid in (("shell", shell), ("foreground", child)):
        fields = success("/usr/bin/env", "TZ=UTC", "/bin/ps", "-p", str(pid), "-o",
                         "pid=,ppid=,pgid=,tpgid=,tty=,lstart=").strip().split(maxsplit=5)
        check(len(fields) == 6 and int(fields[0]) == pid, "The original shell or foreground process is unavailable.")
        identities[name] = {"pid": pid, "parentPID": int(fields[1]), "processGroup": int(fields[2]),
                            "foregroundGroup": int(fields[3]), "tty": fields[4], "startedUTC": fields[5]}
    foreground_process = identities["foreground"]
    check(foreground_process["parentPID"] == shell, "The foreground command has a different parent shell.")
    check(foreground_process["processGroup"] == foreground_process["foregroundGroup"]
          and foreground_process["tty"] == identities["shell"]["tty"] == Path(foreground["tty"]).name,
          "The terminal command stopped owning its original foreground PTY.")
    return identities


def run_trial(trial, candidate):
    prepared = trial.descriptor
    probe = trial.directory / "probe"
    success("/usr/bin/codesign", "--verify", "--strict", "-R", "=" + REQUIREMENT, probe)
    app = app_manager(trial.baseline)
    original, previous, original_start = trial.start_foreground(prepared["primary"])
    pinned = trial.manager(app, "start", trial.pinned)
    for saved, running in ((prepared["primary"], previous), (prepared["pinned"], pinned)):
        check(saved["instanceID"] == running["instanceID"] and running["running"] and running["sessionOwnerPID"]
              and running["frontendPID"] and running["sessionOwnerPID"] != running["frontendPID"],
              "The native frontend and session owner did not start together.")
    check(executable_digest(url_path(previous["executable"]))
          == selected_server_digest(manifest(trial.baseline), url_path(previous["executable"])),
          "The installed payload differs from the signed baseline manifest.")
    identity = trial.identity(previous, create=True)
    pinned_identity = trial.identity(pinned, create=True)
    check(identity[0] != pinned_identity[0], "The two installations share enrollment identity.")

    with (trial.directory / "probe.jsonl").open("x") as log, (trial.directory / "probe.stderr").open("x") as error:
        client = subprocess.Popen([probe], stdin=subprocess.DEVNULL, stdout=log, stderr=error)
        with cleanup_after(lambda: stop_child(client)):
            wait = lambda condition, what: wait_for_probe(client, trial.directory, condition, what)
            events = wait(lambda stream: any(item["event"] == "foreground" for item in stream)
                          and sum(item["event"] == "counter" for item in stream) >= 12,
                          "the foreground process and twelve counter lines")
            attachment = next(item for item in events if item["event"] == "attached")
            foreground = next(item for item in events if item["event"] == "foreground")
            check(attachment["frontendPID"] == previous["frontendPID"], "The probe attached to a different frontend.")
            original_processes = process_identity(attachment, foreground)

            trial.use_upgraded_manager(candidate)
            pin_error = trial.manager(app_manager(candidate), "update", trial.pinned, "--source-app", candidate,
                                      failure="pinned version")
            check(not pinned["automaticActivation"] and pinned["pinnedVersion"] == pinned["version"],
                  "The pinned installation enabled automatic activation.")
            automatic_error = trial.activate(candidate, failure="Automatic server updates are disabled", options=("--automatic",))

            tampered_app = trial.directory / "tampered.app"
            success("/usr/bin/ditto", candidate, tampered_app)
            with (tampered_app / MANIFEST).open("ab") as output:
                output.write(b"\n")
            tamper_error = trial.activate(candidate, source=tampered_app, failure="codesign failed")
            check(trial.status(trial.primary)["frontendPID"] == previous["frontendPID"],
                  "A policy or provenance refusal interrupted the live service.")

            with cleanup_after(trial.remove_fault):
                rollback_error = trial.activate_with_startup_fault(candidate, previous, original, original_start)
                restored = trial.status(trial.primary)
                same_instance(previous, restored)
                check(restored["version"] == previous["version"]
                      and restored["frontendPID"] != previous["frontendPID"]
                      and rollback_error in restored.get("activationStatus", ""),
                      "The previous signed executable did not come back after failed startup.")
                wait(lambda stream: any(item["event"] == "resumed" and item["frontendPID"] == restored["frontendPID"]
                                        for item in stream), "continuous replay on the rolled-back frontend")
                check(process_identity(attachment, foreground) == original_processes and trial.identity(restored) == identity,
                      "Rollback changed the shell, foreground process, PTY or enrollment identity.")

            current = trial.activate(candidate)
            same_instance(previous, current)
            expected = manifest(candidate)
            check(current["version"] == expected["version"] and current["build"] == expected["build"]
                  and current["frontendPID"] not in (previous["frontendPID"], restored["frontendPID"])
                  and executable_digest(url_path(current["executable"]))
                  == selected_server_digest(expected, url_path(current["executable"])),
                  "The selected upgrade did not run the signed destination payload.")
            wait(lambda stream: any(item["event"] == "resumed" and item["frontendPID"] == current["frontendPID"]
                                    for item in stream), "continuous replay on the upgraded frontend")
            (trial.directory / "input").touch(exist_ok=False)
            events = wait(lambda stream: any(item["event"] == "scrollback" for item in stream),
                          "post-update input and scrollback")
            final_processes = process_identity(attachment, foreground)
            check(final_processes == original_processes and trial.identity(current) == identity,
                  "Activation changed the shell, foreground process, PTY or enrollment identity.")
            isolated = trial.status(trial.pinned)
            same_instance(pinned, isolated)
            check(isolated["frontendPID"] == pinned["frontendPID"] and isolated["version"] == pinned["version"]
                  and trial.identity(isolated) == pinned_identity, "Updating the first instance changed its neighbor.")
            (trial.directory / "finish").touch(exist_ok=False)
            check(client.wait(timeout=5) == 0, "The post-update probe exited unsuccessfully.")
    write_json(trial.directory / "evidence.json", {
        "clientPID": client.pid,
        "processes": original_processes,
        "instanceID": previous["instanceID"],
        "sessionOwnerPID": previous["sessionOwnerPID"],
        "authorityIdentityDigest": identity[0],
        "baseline": {key: previous[key] for key in ("version", "build", "frontendPID", "payloadSHA256")},
        "rollback": {key: restored[key] for key in ("version", "build", "frontendPID", "activationStatus")},
        "switching": json.loads((trial.directory / "switching.json").read_text()),
        "activated": {key: current[key] for key in ("version", "build", "frontendPID", "payloadSHA256")},
        "pinnedInstance": {key: pinned[key] for key in ("instanceID", "pinnedVersion", "frontendPID", "sessionOwnerPID")},
        "rejections": {"pin": pin_error, "automatic": automatic_error, "tampered": tamper_error},
        "events": [item for item in events if item["event"] != "counter"],
        "counterLines": max(item["value"] for item in events if item["event"] == "counter"),
    })


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stage", choices=("prepare", "run", "cleanup"))
    parser.add_argument("trial", type=Path)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path, nargs="?")
    args = parser.parse_args()
    trial = Trial(args.trial.resolve(), args.baseline.resolve())
    verify_app(trial.baseline)
    if args.stage == "prepare":
        trial.prepare()
    elif args.stage == "cleanup":
        trial.load()
        trial.cleanup()
    else:
        check(args.candidate is not None, "Pass the verified destination release app.")
        candidate = args.candidate.resolve()
        with cleanup_after(lambda: trial.cleanup() if hasattr(trial, "descriptor") else None):
            trial.load()
            verify_app(candidate)
            run_trial(trial, candidate)
        print(f"Headless signed upgrade and rollback passed. Evidence: {trial.directory / 'evidence.json'}")


def interrupt(signum, _frame):
    # A second signal must not interrupt bounded cleanup of an injected fault.
    for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(sig, signal.SIG_IGN)
    raise RuntimeError(f"Rehearsal interrupted by {signal.Signals(signum).name}.")


if __name__ == "__main__":
    for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(sig, interrupt)
    try:
        main()
    except (RuntimeError, OSError, ValueError, subprocess.TimeoutExpired) as error:
        sys.exit(str(error))
