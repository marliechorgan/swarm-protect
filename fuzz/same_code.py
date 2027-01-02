"""same_code.py ROOT OLD_ROOT: only the guards named in MEANT differ from the last release, and only those in NEW were not in it. The Python in every other guard is the last
release's, byte for byte, and so is lib/unmask.py unless UNMASK says it is meant to change. Exit 1 when that is not so, or when something
named as changed has not: then the list is an old one. MEANT is brought up to date for each release; empty means a release that changes no rule."""
import glob
import os
import sys

GUARDS = "command config credential egress git icloud-walk listen-bind".split()
MEANT = {"command", "git", "listen-bind"}            # 0.9.0: an override that was not accepted says so; a saved alias; --host 0
NEW = {"data"}                 # 0.9.0
UNMASK = True                  # 0.9.0: the variables that say which database a command acts on stay in its plain spelling

def read(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def python(path):
    text = read(path)
    assert text.count("<<'PY'\n") >= 1 and "\nPY\n" in text, path
    return text[text.rindex("<<'PY'\n"):text.rindex("\nPY\n")]


def guards(root):
    return {os.path.basename(f)[:-len("-guard.sh")] for f in glob.glob(root + "/guards/*-guard.sh")}


def main(new, old):
    added, gone = guards(new) - guards(old), guards(old) - guards(new)
    bad = added != NEW or bool(gone)
    print("guards that are new: %s; gone: %s%s" % (", ".join(sorted(added)) or "none", ", ".join(sorted(gone)) or "none", ": NOT AS MEANT" if bad else ", as meant"))
    for g in GUARDS:
        f = "/guards/%s-guard.sh" % g
        a, b = python(new + f), python(old + f)
        same = a == b
        ok = same != (g in MEANT) and len(a) > 10000
        bad += not ok
        print("%-12s guard's Python, %6d characters: %s%s" % (g, len(a), "the same" if same else "differs", ", as meant" if ok else ": NOT AS MEANT"))
    same = read(new + "/lib/unmask.py") == read(old + "/lib/unmask.py")
    bad += same == UNMASK
    print("lib/unmask.py: %s%s" % ("the same" if same else "differs", ", as meant" if same != UNMASK else ": NOT AS MEANT"))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:3]))
