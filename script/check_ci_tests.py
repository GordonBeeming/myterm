#!/usr/bin/env python3
"""Fails when a test that waits is part of the CI packs.

A test waits when it, or a test helper it calls, sleeps, polls or sets a time limit. Those belong in
an offline pack: see "Test packs" in AGENTS.md. A line that only looks like a wait says so with a
`not-a-wait: <reason>` comment.

    script/check_ci_tests.py             check everything
    script/check_ci_tests.py --list      list the offline tests as `<stack> <category> <test>`
    script/check_ci_tests.py <path>...   check only files under these paths
"""
import functools
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CATEGORIES = {"sessions", "conversations", "relay", "app", "phone", "updates"}
SHELL_SLEEP = r"\bsleep \d*\.?\d+|\bsleep \$"
SWIFT = re.compile(
    r"Task\.sleep|Thread\.sleep|\busleep\(|(?<![\w.])sleep\(|\.run\((until|mode:.*before):|asyncAfter|"
    r"\bwait\(for:|\bfulfillment\(|waitForExpectations|waitForExistence|waitForNonExistence|XCTWaiter|"
    r"\.wait\(timeout|wait\(wallTimeout|SO_RCVTIMEO|(?<![\w.])poll\(&|\.now \+ |while .*(Date\(\)|deadline)|"
    r"Task\.yield\(\)|nanosleep|" + SHELL_SLEEP)
RUST = re.compile(
    r"thread::sleep|time::sleep|time::timeout|recv_timeout|wait_timeout|set_read_timeout|\.elapsed\(\)|"
    r"Instant::now\(\)|libc::poll|park_timeout|yield_now|(?<![\w:.])sleep\(|(?<![\w:.])timeout\(|" + SHELL_SLEEP)
SCRIPT = re.compile(r"setTimeout\(|AbortSignal\.timeout|scheduler\.wait|\bwaitFor\w*\(|timers/promises|waitUntil\(")
GO = re.compile(r"time\.(Sleep|After|NewTimer|NewTicker|Tick|Since)\b|WithTimeout|WithDeadline|Set(Read|Write)?Deadline")


def without_comments(text):
    """Blanks comments but keeps the line count, and keeps `not-a-wait` notes."""
    def blank(match):
        found = match.group(0)
        if found[0] in "\"'":
            return found
        return found if "not-a-wait:" in found else re.sub(r"[^\n]", " ", found)
    return re.sub(r'"""[\s\S]*?"""|"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*[\s\S]*?\*/', blank, text)


def body_end(text, start):
    """The offset after the brace block that opens at or after `start`, skipping strings."""
    depth = 0
    token = re.compile(r'r(#+)"[\s\S]*?"\1|"""[\s\S]*?"""|"(?:\\.|[^"\\])*"|//[^\n]*|[{};]')
    for match in token.finditer(text, start):
        if match.group(0) == "{":
            depth += 1
        elif match.group(0) == "}":
            depth -= 1
            if depth == 0:
                return match.end()
        elif match.group(0) == ";" and depth == 0:
            return match.end()
    return len(text)


def parameters_end(text, start):
    """The offset after the parameter list. A default argument there can be a closure with braces."""
    depth = 0
    for match in re.finditer(r'"(?:\\.|[^"\\])*"|[()]', text[start:]):
        if match.group(0) == "(":
            depth += 1
        elif match.group(0) == ")":
            depth -= 1
            if depth == 0:
                return start + match.end()
    return start


class Function:
    def __init__(self, path, text, match, before, pattern):
        self.start, self.is_product = match.start(), False
        # In Swift a helper can be called with only a trailing closure.
        opens = "[({]" if path.suffix == ".swift" else "[(]"
        self.path, self.name, self.before = path, match.group("name"), before
        self.line = text.count("\n", 0, match.start("name")) + 1
        start = parameters_end(text, match.end())
        self.body = text[match.end():body_end(text, start)]
        code = re.sub(r'"(?:\\.|[^"\\])*"', '""', self.body)
        self.calls = {name: False for name in re.findall(r"\.([A-Za-z_]\w*)(?:::<[^>]*>)?\s*" + opens, code)}
        # Called by its own name, so a helper in another file can be the one that is meant.
        self.calls |= {name: True for name in re.findall(r"(?<![\w.])([A-Za-z_]\w*)(?:::<[^>]*>)?\s*" + opens, code)}
        self.why = next((line.strip()[:90] for line in self.body.split("\n")
                         if pattern.search(line) and "not-a-wait:" not in line), None)


def functions(paths, pattern, declaration):
    found = []
    for path in paths:
        text = without_comments(path.read_text())
        previous = 0
        for match in declaration.finditer(text):
            found.append(Function(path, text, match, text[previous:match.start()][-400:], pattern))
            previous = match.end()
    return found


def spread(found):
    """Marks what calls a helper that waits. A helper in the same file wins over its namesakes, and a
    method is only looked for in the same file, as most methods belong to something else."""
    by_name = {}
    for function in found:
        by_name.setdefault(function.name, []).append(function)
    changed = True
    while changed:
        changed = False
        for function in found:
            if function.why or function.is_product:
                continue
            for name in function.calls.keys() & by_name.keys():
                known = by_name[name]
                known = [one for one in known if one.path == function.path] or (
                    [one for one in known if not one.is_product] if function.calls[name] else [])
                if name != function.name and known and all(one.why for one in known):
                    function.why = f"{name}() waits: {known[0].why}"[:140]
                    changed = True
                    break


@functools.lru_cache(maxsize=None)
def sources_text(path):
    return without_comments(path.read_text())


def sources(folder, suffix):
    base = ROOT / folder
    return sorted(path for path in base.rglob("*" + suffix)
                  if not {"node_modules", "target", ".build", ".engine"} & set(path.parts)) if base.is_dir() else []


def swift():
    found = []
    for folders, stack in ((["Tests"], "mac"), (["Packages/MyTermRemote/Tests"], "remote"), (["Companion/Tests"], "phone")):
        paths = [path for folder in folders for path in sources(folder, ".swift")]
        known = functions(paths, SWIFT, re.compile(r"\bfunc (?P<name>\w+)"))
        spread(known)
        for function in known:
            # The attribute has to belong to this function, not to one before it.
            attributes = re.split(r"[};]\s*\n", function.before)[-1]
            if not (function.name.startswith("test") or "@Test" in attributes):
                continue
            if re.search(r"\bprivate\s+$", function.before):
                continue
            parts = function.path.relative_to(ROOT).parts
            category = parts[parts.index("Offline") + 1] if "Offline" in parts else None
            named = function.path.stem.endswith("OfflineTests")
            problem = None
            if category and not named or named and not category:
                problem = "an offline test needs both the Offline/<category> folder and a type ending in OfflineTests"
            elif named and not re.search(r"\b(class|struct|extension|actor) " + function.path.stem + r"\b", function.path.read_text()):
                problem = f"the type has to be called {function.path.stem}"
            suite = function.path.stem if named else ""
            found.append((stack, category, f"{suite}/{function.name}", function, problem))
    return found


def rust():
    found = []
    mark = re.compile(r'not\(feature = "offline-tests"\)\s*,\s*ignore\s*=\s*"offline: ([a-z]+)"')
    for folder in ("Services/local-terminal", "Services/terminal-state"):
        paths = sources(folder + "/src", ".rs") + sources(folder + "/tests", ".rs")
        known = functions(paths, RUST, re.compile(r"\bfn (?P<name>\w+)"))
        for function in known:
            attributes = re.split(r"[};]\s*\n", function.before)[-1]
            function.is_test = bool(re.search(r"#\[(tokio::)?test\b", attributes))
            function.mark = mark.search(attributes)
            function.is_child = "#[ignore" in attributes and not function.mark
            in_tests = "tests" in function.path.stem or "tests" in function.path.parts
            inline = re.search(r"#\[cfg\((all\()?test\b[^\n]*\n\s*(pub(\(\w+\))? )?mod \w+ \{", sources_text(function.path))
            # Product code that waits is for the run-time check: by name it can't be told apart here.
            function.is_product = not (function.is_test or in_tests or inline and function.start > inline.start())
            if function.is_product:
                function.why = None
        spread(known)
        for function in known:
            if function.is_test and not function.is_child:
                found.append(("server", function.mark and function.mark.group(1), function.name, function, None))
    return found


def by_file():
    found = []
    for folder, suffixes, pattern in (
            ("Services/relay-cloudflare/test", (".ts", ".js", ".mjs"), SCRIPT),
            ("Services/relay", (".ts", ".js", ".mjs"), SCRIPT),
            ("Services/relay", ("_test.go",), GO), ("Services/push-gateway", ("_test.go",), GO)):
        for path in sorted({path for suffix in suffixes for path in sources(folder, suffix)}):
            text = without_comments(path.read_text())
            offline = ".offline." in path.name or path.name.endswith("_offline_test.go")
            category = re.search(r"offline: ([a-z]+)", "\n".join(path.read_text().split("\n")[:4])) if offline else None
            one = type("File", (), {})()
            one.path, one.why, one.line = path, None, 1
            for number, line in enumerate(text.split("\n"), 1):
                if pattern.search(line) and "not-a-wait:" not in line:
                    one.why, one.line = line.strip()[:90], number
                    break
            problem = "needs an `offline: <category>` comment at the top" if offline and not category else None
            stack = "go" if path.suffix == ".go" else "script"
            found.append((stack, category and category.group(1), path.name, one, problem))
    # Whatever a workflow runs from script/ that is a test.
    workflows = "\n".join(path.read_text() for path in sources(".github/workflows", ".yml"))
    for name in sorted(set(re.findall(r"script/([\w.-]*test[\w.-]*\.(?:sh|py|mjs|rb))", workflows))):
        path = ROOT / "script" / name
        if name == Path(__file__).name or not path.exists():
            continue
        one = type("File", (), {})()
        one.path, one.why, one.line = path, None, 1
        for number, line in enumerate(path.read_text().split("\n"), 1):
            if re.search(r"(?<![\"'])\bsleep \d|time\.sleep|Thread\.sleep|" + SCRIPT.pattern, line) and "not-a-wait:" not in line:
                one.why, one.line = line.strip()[:90], number
                break
        found.append(("script", None, name, one, None))
    return found


def main(arguments):
    listing = "--list" in arguments
    only = [Path(argument).resolve() for argument in arguments if argument != "--list"]
    problems = offline = 0
    for stack, category, name, function, problem in swift() + rust() + by_file():
        if only and not any(function.path.is_relative_to(path) for path in only):
            continue
        if category:
            offline += 1
            if listing:
                print(stack, category, name)
            if category not in CATEGORIES:
                problem = f"there is no category {category}"
        elif function.why and not problem:
            problem = f"waits, so it belongs in an offline pack: {function.why}"
        if problem and not listing:
            problems += 1
            print(f"{function.path.relative_to(ROOT)}:{function.line} {name}: {problem}")
    if listing:
        return 0
    print(f"{problems} problems. {offline} offline tests.", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
