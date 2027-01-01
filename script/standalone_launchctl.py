#!/usr/bin/env python3
"""The part of launchctl the server manager uses, for script/test_standalone_server_end_to_end.sh.

A job is started with what launchd would give a login agent: the plist's own program arguments
and environment on top of a bare login environment. Nothing is registered with the real launchd.
`login` and `shutdown` stand in for logging in and for the Mac going off.
"""
import json
import os
import plistlib
import pwd
import signal
import subprocess
import sys
import time

STATE = os.environ["MYTERM_TEST_SERVER_JOBS"]
JOBS = os.path.join(STATE, "jobs.json")
HOME = os.environ["MYTERM_TEST_SERVER_HOME"]


def load():
    try:
        with open(JOBS) as file:
            return json.load(file)
    except FileNotFoundError:
        return {}


def save(jobs):
    with open(JOBS + ".new", "w") as file:
        json.dump(jobs, file)
    os.replace(JOBS + ".new", JOBS)


def alive(pid):
    if not pid:
        return False
    # A job that has exited may still be unreaped by whatever adopted it.
    state = subprocess.run(["/bin/ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return bool(state) and not state.startswith("Z")


def environment(job):
    user = pwd.getpwuid(os.getuid()).pw_name
    env = {"HOME": HOME, "USER": user, "LOGNAME": user, "SHELL": "/bin/sh",
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
           # A hooked manager refuses to run without these.
           "MYTERM_TEST_SERVER_HOME": HOME,
           "MYTERM_TEST_SERVER_LAUNCHCTL": os.environ["MYTERM_TEST_SERVER_LAUNCHCTL"],
           "MYTERM_TEST_SERVER_JOBS": STATE}
    # Points the server at the local relay. A real install has no such settings.
    with open(os.path.join(STATE, "relay-environment.json")) as file:
        env.update(json.load(file))
    env.update(job.get("EnvironmentVariables", {}))
    return env


def spawn(label, entry):
    with open(entry["plist"], "rb") as file:
        job = plistlib.load(file)
    with open(os.path.join(STATE, label + ".log"), "ab") as log:
        child = subprocess.Popen(job["ProgramArguments"], env=environment(job), stdin=subprocess.DEVNULL,
                                 stdout=log, stderr=log, start_new_session=True)
    entry.update(pid=child.pid, program=job["ProgramArguments"][0], arguments=job["ProgramArguments"])


def stop(pid):
    if not alive(pid):
        return
    os.kill(pid, signal.SIGTERM)
    deadline = time.monotonic() + 5
    while alive(pid) and time.monotonic() < deadline:
        time.sleep(0.02)
    if alive(pid):
        os.kill(pid, signal.SIGKILL)


def bootstrap(jobs, plist):
    with open(plist, "rb") as file:
        job = plistlib.load(file)
    label = job["Label"]
    if label in jobs:
        sys.exit("Bootstrap failed: 37: Operation already in progress")
    entry = {"plist": plist, "pid": None, "program": job["ProgramArguments"][0],
             "arguments": job["ProgramArguments"]}
    if job.get("RunAtLoad"):
        spawn(label, entry)
    jobs[label] = entry


def main(arguments):
    command, jobs = arguments[0], load()
    if command in ("print", "bootout", "kickstart"):
        target = arguments[-1]
        # A domain is `gui/<uid>`; a job is that followed by its label.
        if command == "print" and target.count("/") == 1:
            return
        label = target.rsplit("/", 1)[-1]
        entry = jobs.get(label)
        if entry is None:
            sys.exit(f'Could not find service "{label}" in domain')
        if command == "print":
            print(f"\tprogram = {entry['program']}")
            print("\targuments = {")
            for value in entry["arguments"]:
                print(f"\t\t{value}")
            print("\t}")
            if alive(entry["pid"]):
                print(f"\tpid = {entry['pid']}")
            print("\tspawn type = interactive (4)")
            return
        if command == "bootout":
            stop(entry["pid"])
            del jobs[label]
        elif not alive(entry["pid"]):
            spawn(label, entry)
    elif command == "bootstrap":
        bootstrap(jobs, arguments[-1])
    elif command == "login":
        folder = os.path.join(HOME, "Library/LaunchAgents")
        for name in sorted(os.listdir(folder)):
            bootstrap(jobs, os.path.join(folder, name))
    elif command == "shutdown":
        for entry in jobs.values():
            stop(entry["pid"])
        jobs = {}
    elif command != "enable":
        sys.exit(f"This stand-in does not do: {command}")
    save(jobs)


main(sys.argv[1:])
