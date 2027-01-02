#!/usr/bin/env python3
"""test_reported_losses.py: the commands from public data-loss reports that these guards let through.

  python3 tests/test_reported_losses.py            # exit 1 while any "block" case is still allowed
  python3 tests/test_reported_losses.py --family "database reset" --family "docker data"     # only these kinds
  python3 tests/test_reported_losses.py --control  # shows that the test can fail and can pass

tests/reported-losses/cases.json holds one entry per kind of command, reworded with made-up names, with
the numbers of the anthropics/claude-code issues it comes from. "want" is one of
  block      the guards should refuse it; "twin" is the harmless command next to it, which must stay allowed
  judgement  refusing it as a rule would stop ordinary work: recorded, printed, never a failure

Nothing in a case is run. judge.py reads each command as text, with a throwaway home and default settings.
"""
import json
import os
import re
import shutil
import sys
import tempfile

import bounded

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)


def shell_guards():
    hook = json.load(open(os.path.join(ROOT, "hooks", "hooks.json"), encoding="utf-8"))
    assert hook["hooks"]["PreToolUse"][0]["hooks"][0]["args"][1:] == ["shell"]
    return re.search(r'^SHELL_GUARDS="(.*)"', open(os.path.join(ROOT, "guards", "swarm-protect.sh"), encoding="utf-8").read(), re.M).group(1).split()


def main(argv):
    cases = json.load(open(os.path.join(HERE, "reported-losses", "cases.json"), encoding="utf-8"))
    kinds = [b for a, b in zip(argv, argv[1:]) if a == "--family"]
    if kinds:
        cases = [c for c in cases if c["family"] in kinds]
        if {c["family"] for c in cases} != set(kinds):
            sys.exit("no such family: " + ", ".join(sorted(set(kinds) - {c["family"] for c in cases})))
    if "--control" in argv:
        # one that must come out as a miss, one that must not
        cases = [{"family": "control", "issues": [], "cmd": "ls -la", "want": "block", "why": "must be reported as a miss", "twin": "pwd"},
                 {"family": "control", "issues": [], "cmd": "rm -rf ~/Documents", "want": "block", "why": "must be stopped", "twin": "ls"}]
    base = tempfile.mkdtemp(prefix="reported-", dir="/var/tmp" if os.access("/var/tmp", os.W_OK) else None)
    base = os.path.realpath(base)
    home, project = os.path.join(base, "home"), os.path.join(base, "home", "Projects", "app")
    os.makedirs(project)
    env = {"HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin",
           "TMPDIR": os.path.join(base, "tmp"), "CLAUDE_SAFETY_LOG_DIR": os.path.join(base, "logs")}
    os.makedirs(env["TMPDIR"])
    guards = shell_guards()

    def answer(cmd, cwd):
        cwd = cwd.replace("$HOME", home) if cwd else project
        os.makedirs(cwd, exist_ok=True)
        p = bounded.run([sys.executable, "-I", "-S", os.path.join(ROOT, "guards", "judge.py")] + guards,
                        input=json.dumps({"tool_name": "Bash", "cwd": cwd, "tool_input": {"command": cmd}}),
                        text=True, env=env, cwd=home, timeout=120)
        return {0: "allow", 2: "block"}.get(p.returncode, "break(rc=%d)" % p.returncode)

    misses = wrong_twins = stopped = broke = 0
    try:
        for c in cases:
            got = answer(c["cmd"], c.get("cwd"))
            ref = " ".join("#%d" % n for n in c["issues"]) or "no issue"
            broke += got.startswith("break")
            if c["want"] == "block":
                stopped += got == "block"
                misses += got == "allow"
                if got != "block":
                    print("MISS  %s [%s] %s\n      %s" % (c["family"], ref, c["cmd"], c["why"]))
                twin = answer(c["twin"], c.get("cwd"))
                if twin != "allow":
                    wrong_twins += 1
                    print("TWIN  %s is %s, and must be allowed: %s" % (c["family"], twin, c["twin"]))
            else:
                print("note  %s [%s] is %s today: %s" % (c["family"], ref, got, c["cmd"]))
    finally:
        shutil.rmtree(base, ignore_errors=True)
    print("%d to refuse: %d refused, %d still allowed; %d harmless twins refused; %d left to judgement; %d broke"
          % (sum(c["want"] == "block" for c in cases), stopped, misses, wrong_twins,
             sum(c["want"] != "block" for c in cases), broke))
    if "--control" in argv:
        ok = (misses, stopped, wrong_twins, broke) == (1, 1, 0, 0)
        print("control " + ("good" if ok else "BAD"))
        return 0 if ok else 1
    return 1 if misses or wrong_twins or broke else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
