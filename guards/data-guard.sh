#!/bin/bash
# data-guard.sh: PreToolUse(Bash) guard against wiping a database or the Docker volumes one lives in.
#
# A reset is one short command, it is everyday advice in every framework's manual, and it asks nothing when an agent adds
# the flag that says yes. In public reports agents ran one to clear an error, on a database that held real data and had no
# copy. A local database counts: several of the reported ones were on the user's own machine.
#
# Blocks:
#   database-reset  prisma migrate reset and db push --force-reset; artisan migrate:fresh, :refresh, :reset and db:wipe;
#                   rails and rake db:drop, db:reset, db:schema:load and the like; supabase db reset; manage.py flush;
#                   mix ecto.reset; and the same command of some twenty other tools (RESETS below)
#   database-wipe   dropdb; mysqladmin drop; DROP DATABASE, SCHEMA or TABLE, TRUNCATE, and DELETE with no WHERE, given to
#                   psql, mysql and other SQL clients as an argument or on standard input; redis FLUSHALL; mongosh
#                   dropDatabase(), drop() and deleteMany({})
#   docker-volumes  docker volume rm and prune, compose down -v, system prune --volumes; podman and nerdctl too
#
# Allowed: anything that names a throwaway database, volume or project in the command itself (app_test, ci-42, tmp_import),
# the test environment of Rails, Mix, Sequelize, Knex and Symfony, one row or a DELETE with a WHERE, migrations forward,
# `compose down` without -v. SQL given to a database that is a file (sqlite3, duckdb) is not judged; deleting the file is
# command-guard's business. docs/limits.md says what this guard cannot see: a script, a SQL file, a hosted database's own
# command line.
#
# Contract (CONTRACT.md): exit 0 allows, exit 2 blocks with a message on stderr. A command
# it cannot parse is allowed. CLAUDE_GUARD_OVERRIDE='reason' lets one command through when
# a person is present; it is refused when CLAUDE_SAFETY_UNATTENDED=1.
HOOK_INPUT="$(cat)"
# The payload goes on fd 3 so a large command never hits the argument-size limit.
# Only a command that is easily misread is judged once more in pieces (lib/extras.py). Any other runs as it always has.
JUDGE=-
case "$HOOK_INPUT" in
  *'<<'* | *'$('* | *'`'* | *'${'* | *'<('* | *'>('* | *'#'* | *'\u'* | *[\'\"\\][\<\>\;\&\|\(\)]*) JUDGE="$(dirname "$0")/../lib/extras.py" ;;
esac
DIGITS='["'\''\][0-9]+[<>]'                       # a quoted 2> or 10>: a glob cannot say "any number of digits"
[[ $HOOK_INPUT =~ $DIGITS ]] && JUDGE="$(dirname "$0")/../lib/extras.py"
if [ "$JUDGE" != - ] && [ "$(tail -n 1 "$JUDGE" 2>/dev/null)" != "# guard-end" ]; then
  echo "BLOCKED by data-guard [library-incomplete]: the safety plugin's library 'extras.py' is missing, empty or cut off, so this command cannot be judged and is refused." >&2
  echo "DO THIS INSTEAD: stop and tell the user: the guards' files need repair (reinstall or update the plugin)." >&2
  exit 2
fi
python3 -I -S "$JUDGE" "$0" 3< <(printf '%s' "$HOOK_INPUT") <<'PY'
import os, re, shlex, sys

# ---- Budget: the one place a guard fails closed (CONTRACT.md, "Time and size budget") ----
# Claude Code lets a command run when its hook passes the hook timeout, and a short
# command can be shaped to make a parser slow, so a timeout is a bypass anyone can force.
# The judging runs in a child process; this parent waits BUDGET_SECONDS at most and then
# refuses the command. Waiting from outside also stops a child stuck in one long C call (a
# regex, a huge string), which no timer inside the child could interrupt.
def _limit(name, default):
    # Tests may lower a limit through the environment; nothing can raise one past its default.
    try:
        v = float(os.environ.get(name) or default)
    except ValueError:
        return default
    return min(v, default) if v > 0 else default


BUDGET_SECONDS = _limit("CLAUDE_SAFETY_BUDGET_SECONDS", 5.0)
MAX_COMMAND = int(_limit("CLAUDE_SAFETY_MAX_INPUT_BYTES", 262144))   # bytes in one Bash command


def too_complex(why):
    sys.stderr.write(
        "BLOCKED by data-guard [TOO_COMPLEX]: %s, so it cannot be checked within the hook's time limit "
        "and is refused rather than let through unchecked.\n"
        "DO THIS INSTEAD: split it into smaller commands (put long data in a file first and refer "
        "to the file), or ask the person to run it themselves.\n" % why)
    sys.stderr.flush()
    os._exit(2)


def check_size(data):
    ti = data.get("tool_input") if isinstance(data, dict) else None
    c = ti.get("command") if isinstance(ti, dict) and data.get("tool_name") in ("Bash", "Monitor") else None
    if isinstance(c, str) and len(c) > MAX_COMMAND // 4:
        n = len(c.encode("utf-8", "replace"))
        if n > MAX_COMMAND:
            too_complex("this command is %d bytes long, over the %d this guard reads" % (n, MAX_COMMAND))


def start_budget():
    import signal
    try:
        pid = os.fork()
    except OSError:
        return                    # no child: judge in this process, without the budget
    if pid == 0:
        # Test seam: CLAUDE_SAFETY_TEST_DELAY_SECONDS makes this child wait before it judges, so a
        # test can run past a lowered budget on any machine. It only ever runs in the child the
        # parent is timing, so it can make a guard block, never allow.
        try:
            delay = float(os.environ.get("CLAUDE_SAFETY_TEST_DELAY_SECONDS") or 0)
        except ValueError:
            delay = 0
        if 0 < delay:
            import time
            time.sleep(min(delay, 60.0))
        return                    # the child judges the command

    class Late(Exception):
        pass

    def late(signum, frame):
        raise Late()
    signal.signal(signal.SIGALRM, late)
    signal.setitimer(signal.ITIMER_REAL, BUDGET_SECONDS)
    try:
        status = os.waitpid(pid, 0)[1]
        signal.setitimer(signal.ITIMER_REAL, 0)
    except Late:
        status = None
    if status is None:
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
        too_complex("judging it took longer than %g seconds" % BUDGET_SECONDS)
    if os.WIFEXITED(status):
        os._exit(os.WEXITSTATUS(status))
    too_complex("the check stopped on signal %d before it finished" % os.WTERMSIG(status))


start_budget()

SHELLS = {"bash", "sh", "zsh", "dash", "ksh"}
KEYWORDS = {"if", "then", "else", "elif", "do", "while", "until", "!", "{", "}", "time", "coproc"}
# wrapper -> options of that wrapper that consume the next word. npx and its likes are LAUNCHERS here.
WRAPPERS = {
    "sudo": {"-a", "-c", "-u", "-g", "-h", "-p", "-C", "-D", "-R", "-r", "-t", "-U", "-T", "--user", "--group",
             "--host", "--prompt", "--chdir", "--chroot", "--role", "--type", "--other-user", "--close-from",
             "--login-class", "--auth-type", "--command-timeout"},
    "doas": {"-a", "-u", "-C"},
    "env": {"-u", "-C", "-P", "--unset", "--chdir"}, "command": set(), "exec": {"-a"},
    "nohup": set(), "builtin": set(), "nice": {"-n"}, "caffeinate": {"-t", "-w"},
    "stdbuf": {"-i", "-o", "-e"}, "timeout": {"-s", "-k", "--signal", "--kill-after"},
    "xargs": {"-I", "-n", "-P", "-L", "-s", "-d", "-E", "-a"},
}
ASSIGN = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")
HEREDOC = re.compile(r"(?<!<)<<-?\s*(['\"]?)\\?([\w.-]+)\1")


def unheredoc(cmd):
    """A here-document becomes a here-string on its line (<<< 'body'): what reads it, a shell or a database client, gets it
    as one text."""
    out, lines, i = [], cmd.split("\n"), 0
    while i < len(lines):
        line = lines[i]
        i += 1
        if line.lstrip().startswith("#"):
            continue  # a whole-line comment runs nothing
        m = HEREDOC.search(line)
        if not m:
            out.append(line)
            continue
        body = []
        while i < len(lines) and lines[i].strip() != m.group(2):
            body.append(lines[i])
            i += 1
        i += 1
        out.append(line[:m.start()] + "<<< '" + "\n".join(body).replace("'", "'\\''") + "'" + line[m.end():])
    return "\n".join(out)


def closing(text, i):
    """Where the ) is that closes the bracket opened just before i, or -1: none, or a `case`, whose patterns have a ) of their own."""
    deep, quote, word = 1, "", ""
    while i < len(text):
        c = text[i]
        if c == "\\" and quote != "'":
            i, word = i + 2, "\\"
            continue
        if quote:
            quote = "" if c == quote else quote
        elif c in "'\"":
            quote = c
        elif c == "#" and text[i - 1] in " \t\n;&|()":
            i = text.find("\n", i)
            if i < 0:
                return -1
        elif c in "()":
            deep += 1 if c == "(" else -1
            if not deep:
                return i
        word = word + c if c.isalnum() else ""
        if word == "case" and not text[i + 1:i + 2].isalnum():
            return -1
        i += 1
    return -1


def flat(text, inner):
    """One line of shell: $'...' as the single-quoted word it decodes to, a joined line joined, a comment left out, and a new
    line outside quotes as a ; of its own. Quoted text is left alone: SQL has new lines and backticks in it. What an unquoted
    $(...), <(...) or `...` runs goes to inner, and a mark with its number stays in the word it is part of."""
    out, i, n, single, double = [], 0, len(text), False, False
    while i < n:
        if not single and not double and (text[i] == "`" or (text[i] in "$<>" and text[i + 1:i + 2] == "(")):
            tick = text[i] == "`"
            end = text.find("`", i + 1) if tick else closing(text, i + 2)
            if end > 0:
                inner.append(text[i + 1 if tick else i + 2:end])
                out.append('"%s(\1%d\1)"' % ("$" if tick else text[i], len(inner) - 1))
                i = end + 1
                continue
        c = text[i]
        if c == "\\" and not single and i + 1 < n:
            if text[i + 1] != "\n":
                out.append(text[i:i + 2])
            i += 2
        elif c == "'" and not double:
            single = not single
            out.append(c)
            i += 1
        elif c == '"' and not single:
            double = not double
            out.append(c)
            i += 1
        elif c == "#" and not single and not double and (i == 0 or text[i - 1] in " \t\n;&|()"):
            i = text.find("\n", i)
            i = n if i < 0 else i
        elif c == "$" and text[i + 1:i + 2] == "'" and not single and not double:
            j, buf = i + 2, []
            while j < n and text[j] != "'":
                buf.append(text[j:j + 2] if text[j] == "\\" else text[j])
                j += len(buf[-1])
            body = "".join(buf)
            try:
                body = body.encode("latin-1", "backslashreplace").decode("unicode_escape")
            except Exception:
                pass
            out.append("'" + body.replace("'", "'\\''") + "'")
            i = j + 1
        else:
            out.append(" ; " if c in "\n`" and not single and not double else c)
            i += 1
    return "".join(out)


def segments(cmd):
    """The simple commands of a command line, dequoted like the shell would: (words, here-string, after a pipe, what joins it to
    the one before: "" or "&" for a new statement, else the && or the like, how many brackets it stands in, and the fewest
    that were open since the one before, and the texts its $(...) run)."""
    text = unheredoc(cmd)
    try:
        return list(lex_segments(text))
    except ValueError:
        # The shell runs complete lines before it reaches a broken one, so judge line by line.
        out = []
        for line in text.split("\n"):
            try:
                out += list(lex_segments(line))
            except ValueError:
                pass
        return out


MARK = re.compile("\1([0-9]{1,6})\1")


def lex_segments(text):
    inner, runs = [], []
    text = flat(text, inner)

    def told(m):
        k = int(m.group(1))
        if k >= len(inner):
            return m.group(0)
        runs.append(inner[k])
        return inner[k]
    lex = shlex.shlex(text, posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    lex.commenters = ""
    seg, skip, given, piped, before, inside, low = [], "", None, False, "", 0, 0
    arm = False                             # inside `case`, where a pattern comes next: its ) closes no bracket
    for tok in lex:
        tok = MARK.sub(told, tok)
        if skip:
            if skip == "<<<":
                given = tok
            skip = ""
            continue
        if tok and all(c in "();<>|&" for c in tok):
            if any(c in "();|" for c in tok) or tok in ("&", "&&"):
                arm = (arm or next((w for w in seg if w not in KEYWORDS), "") == "case") and seg[:1] != ["esac"]
                if seg:
                    yield seg, given, piped, before, inside, low, runs
                    seg, given, piped, before, low, runs = [], None, False, "", inside, []
                piped = piped or ("|" in tok and "||" not in tok)
                arm = arm or ";;" in tok
                for c in tok:
                    if c in "&|":
                        before += c
                    elif c in "()" and arm:
                        arm = False
                        inside += c == "("
                    elif c in "()":
                        inside = max(0, inside + (1 if c == "(" else -1))
                        low = min(low, inside)
            else:
                skip = tok  # a redirection and its target
            continue
        seg.append(tok)
    if seg or runs:
        yield seg or [":"], given, piped, before, inside, low, runs


def takes_next(opt, takes):
    """Read a wrapper option as getopt reads it. In a cluster the first letter that takes a value
    uses the rest of the word (-uroot), or the next word when nothing is left (-nu root)."""
    if opt in takes:
        return True
    if re.fullmatch(r"-[A-Za-z0-9]+", opt):
        for k, c in enumerate(opt[1:], 1):
            if "-" + c in takes:
                return k == len(opt) - 1
    return False


# The perl timeout idiom. macOS has no `timeout`, so scripts write perl -e 'alarm 30; exec @ARGV' CMD ARGS...,
# which runs CMD ARGS. It is read as CMD ARGS only when it is exactly this grammar; anything else is judged
# as perl, as before (not unwrapping is never a reason to allow):
#   the word perl or perl5[.N...] (any directory, any case); then switch words, each a dash and only switches
#   that leave exec alone (w W X T t U, l or 0 with octal digits, C with digits only), the last of them ending in
#   e or E, whose code is the rest of that word or else the next word; then more such switch words, without
#   e; then an optional `--`; then argv, whose first word must not start with a dash. Any other switch (-n,
#   -p, -i, -c, -M, -I, -s, -x, a second -e, ...) changes what runs, so the command is not unwrapped.
#   code  := [ALARM ;] EXEC [;]       read as perl tokens, so spacing between tokens is free
#   ALARM := alarm N | alarm(N) | alarm shift | alarm(shift)     N is ASCII digits; shift takes argv's first word
#   EXEC  := exec @ARGV | exec(@ARGV) | exec { $ARGV[0] } @ARGV
# perl's exec of one word runs it through /bin/sh -c (or splits it at spaces). So when the first argv word
# holds a space or a shell character and every word after it may expand to nothing (it holds $ or a
# backtick: $EMPTY, $(true)), the words are read as sh -c 'WORD REST...', which covers both what perl gets
# when they vanish and what it gets when they do not. The exec { ... } form never uses a shell.
# A PERL* variable (PERL5OPT, PERL5DB, PERL5LIB, PERLIO ...) can make perl run code of its own before exec,
# so nothing is unwrapped in a command that names one anywhere: the caller sets PERL_ENV[0].
# No regular expression: the same text is in every Bash guard and in lib/unmask.py, which uses none on
# shell text.
PERL_WORD_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_"
PERL_SH_CHARS = " \t\n\r\f\v;&|<>()$`\\\"'*?[]{}~#=%!^"
PERL_ENV = [False]


def perl_env_named(text):
    """True when text holds PERL followed by a digit, a capital letter or _, as a PERL* variable's name does."""
    i = text.find("PERL")
    while i >= 0:
        if i + 4 < len(text) and text[i + 4] in "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ_":
            return True
        i = text.find("PERL", i + 1)
    return False


def perl_code_tokens(code):
    """perl code as tokens (words, $name, @name and single ; ( ) { } [ ]), or None for anything else."""
    toks, i, n = [], 0, len(code)
    while i < n:
        c = code[i]
        if c in " \t\n\r\f":
            i += 1
        elif c in ";(){}[]":
            toks.append(c)
            i += 1
        elif c in PERL_WORD_CHARS or c in "$@":
            j = i + 1
            while j < n and code[j] in PERL_WORD_CHARS:
                j += 1
            if j == i + 1 and c in "$@":
                return None
            toks.append(code[i:j])
            i = j
        else:
            return None
        if len(toks) > 16:
            return None
    return toks


def perl_switch_word(w):
    """("code", rest) for a safe switch word ending in e or E; ("ok", None) for one without; else None."""
    if len(w) < 2 or w[0] != "-":
        return None
    i = 1
    while i < len(w):
        c = w[i]
        i += 1
        if c in "eE":
            return "code", w[i:]
        if c in "l0":
            while i < len(w) and w[i] in "01234567":
                i += 1
        elif c == "C":
            while i < len(w) and w[i] in "0123456789":
                i += 1
            if i < len(w) and w[i].isalpha():
                return None     # -CSDE...: the letters are -C's own, so an E here is not -E
        elif c not in "wWXTtU":
            return None
    return "ok", None


def perl_timeout_skip(words):
    """(how many words at the front of words are the perl timeout idiom, whether the words after them go to
    sh -c as one text), else None. words are the plain texts of a command's words."""
    if not words or PERL_ENV[0]:
        return None
    name = words[0].replace("\\", "/").rsplit("/", 1)[-1].lower()
    if name != "perl" and not (name.startswith("perl5") and all(c in "0123456789." for c in name[5:])):
        return None
    i, code = 1, None
    while i < len(words) and code is None:
        s = perl_switch_word(words[i])
        if s is None:
            return None
        i += 1
        if s[0] == "code":
            if s[1]:
                code = s[1]
            elif i < len(words):
                code, i = words[i], i + 1
            else:
                return None
    t = perl_code_tokens(code) if code is not None else None
    if not t:
        return None
    shift = False
    if t[0] == "alarm":
        if t[1:2] == ["("] and t[3:4] == [")"]:
            arg, t = t[2], t[4:]
        elif len(t) > 1:
            arg, t = t[1], t[2:]
        else:
            return None
        if not (arg == "shift" or (arg and all(c in "0123456789" for c in arg))) or t[:1] != [";"]:
            return None
        shift, t = arg == "shift", t[1:]
    if t[-1:] == [";"]:
        t = t[:-1]
    if t in (["exec", "@ARGV"], ["exec", "(", "@ARGV", ")"]):
        via_shell = True
    elif t == ["exec", "{", "$ARGV", "[", "0", "]", "}", "@ARGV"]:
        via_shell = False
    else:
        return None
    while i < len(words) and (perl_switch_word(words[i]) or ("", None))[0] == "ok":
        i += 1
    if i < len(words) and words[i] == "--":
        i += 1
    if shift:
        i += 1
    if i >= len(words) or words[i].startswith("-"):
        return None
    lone = (via_shell and any(c in PERL_SH_CHARS for c in words[i])
            and all("$" in w or "`" in w for w in words[i + 1:]))
    return i, lone


def perl_timeout_rest(words):
    """The command a perl timeout idiom at the front of words runs (a new list), else None."""
    r = perl_timeout_skip(words)
    if r is None:
        return None
    return ["sh", "-c", " ".join(words[r[0]:])] if r[1] else list(words[r[0]:])


def unwrap(words):
    """Strip env assignments, keywords and wrapper commands. Returns (assignments, words)."""
    env, i = {}, 0
    while i < len(words):
        w = words[i]
        if ASSIGN.match(w):
            k, _, v = w.partition("=")
            env[k] = v
            i += 1
        elif w in KEYWORDS:
            i += 1
        elif os.path.basename(w) in WRAPPERS:
            takes = WRAPPERS[os.path.basename(w)]
            name = os.path.basename(w)
            i += 1
            while i < len(words) and words[i].startswith("-") and words[i] != "--":
                w = words[i]
                if name == "env" and w.startswith("--split-string="):
                    words = words[:i] + shlex.split(w.split("=", 1)[1]) + words[i + 1:]
                    break
                if name == "env" and (w == "--split-string" or re.fullmatch(r"-[A-Za-z]*S.*", w)):
                    tail = "" if w.startswith("--") else w[w.index("S") + 1:]
                    words = words[:i] + shlex.split(tail or (words[i + 1] if i + 1 < len(words) else "")) \
                        + words[i + (1 if tail else 2):]
                    break
                i += 2 if takes_next(w, takes) else 1
            if i < len(words) and words[i] == "--":
                i += 1
            if name == "timeout" and i < len(words):
                i += 1  # the duration
        else:
            rest = perl_timeout_rest(words[i:])
            if rest is None:
                break
            words = words[:i] + rest
    return env, words[i:]


# ---- what a name says ----
THROWAWAY = re.compile(r"(?:tests?|testing|tmp|temp|scratch|sandbox|ci|e2e|throwaway|disposable)(?:db|database)?[0-9]*")
LIVE = {"prod", "production", "prd", "live", "staging", "main", "master", "primary"}
RUN_IDS = {"CI_JOB_ID", "CI_PIPELINE_ID", "CI_PIPELINE_IID", "GITHUB_RUN_ID", "GITHUB_RUN_NUMBER", "BUILD_NUMBER"}      # new in every run
VARIABLE = re.compile(r"\$\{(\w+)\}|\$(\w+)")
WHOLE = re.compile(r"\$\{(\w+)(?::?[-=]([^{}]*)|:?\?[^{}]*)?\}|\$(\w+)")                 # $X, ${X:-default}, ${X:?message}
MOST_VALUE, MOST_FILLED = 4096, 65536


def filled(text, known):
    """text with the variables this command set filled in (DB=app_test; dropdb "$DB"); any other stays as written."""
    if not known or "$" not in text:
        return text
    room = [MOST_FILLED]

    def value(m):
        v = known.get(m.group(1) or m.group(2))
        if v is None or len(v) > min(MOST_VALUE, room[0]):
            return m.group(0)
        room[0] -= len(v)
        return v
    return VARIABLE.sub(value, text)


def throwaway(name):
    """True when a name says that what it names may go: app_test, ci-42, tmp_import. One that also says prod does not. A
    variable that is the whole name counts by its own ($TEST_DATABASE_URL, not $CI_PROJECT_NAME: CI_ says who set it); in
    part of one the rest speaks (ci_$ID, app_test_$(date +%s)). The default of ${TEST_DB:-app} has to be a throwaway too."""
    m = WHOLE.fullmatch(name)
    if m:
        if m.group(2) and not throwaway(database_of(m.group(2))):
            return False
        name = m.group(1) or m.group(3)
        if name in RUN_IDS:
            return True
        name = re.sub(r"\ACI_", "", name)
    else:
        name = VARIABLE.sub("", re.sub(r"\$\([^()]*\)", "", name)).replace("$$", "")
    if "$" in name or re.search(r"\s", name):
        return False
    return any(THROWAWAY.fullmatch(p) for p in re.split(r"[^a-z0-9]+", name.lower())) and not says_live(name)


def says_live(name):
    return any(p.rstrip("0123456789") in LIVE for p in re.split(r"[^a-z0-9]+", name.lower()))


def all_throwaway(names):
    return bool(names) and all(throwaway(n) for n in names)


def unsaid(text):
    """text with each $(...) as a $$, which says nothing: a test/ in `$(cat /run/test/name)` is no part of the name."""
    for _ in range(4):
        if "$(" not in text:
            return text
        text = re.sub(r"\$\([^()]*\)", "$$", text)
    return "$(" if "$(" in text else text


def database_of(target):
    """The database a URL, a conninfo string or a plain name points at. ${DATABASE_URL:-postgres://localhost/app_test} stays whole:
    the default is used only when the variable is not set."""
    if WHOLE.fullmatch(target):
        return target
    target = unsaid(target)
    m = re.search(r"\bdbname=(\S+)", target)
    if m:
        return m.group(1)
    rest = re.split(r"[?#]", target)[0]
    if "://" in rest:
        rest = rest.split("://", 1)[1]
        return rest.rsplit("/", 1)[1] if "/" in rest else ""
    return rest.rsplit("/", 1)[-1]


def base(word):
    """The program a word names: prisma@5, npm:prisma and prisma.cmd are prisma, and macOS finds PSQL as well as psql."""
    name = os.path.basename(word).lower()
    name = (name[4:] if name.startswith("npm:") else name).split("@")[0]
    return name[:-4] if name.endswith((".exe", ".cmd")) else name


def option_values(args, names):
    """The values of an option: `-d app`, `-dapp`, `--dbname app`, `--dbname=app`."""
    out = []
    for i, a in enumerate(args):
        if a in names:
            out += args[i + 1:i + 2]
        elif a.startswith("--"):
            k, eq, v = a.partition("=")
            out += [v] if eq and k in names else []
        elif a[:2] in names:
            out.append(a[2:].lstrip("="))
    return out


def operands(args, valued):
    """The words that are neither an option nor the value of one in `valued`."""
    out, i = [], 0
    while i < len(args):
        if args[i].startswith("-") and len(args[i]) > 1:
            i += 2 if takes_next(args[i], valued) else 1
        else:
            out.append(args[i])
            i += 1
    return out


# ---- SQL ----
STRING = r"|\$(\w*)\$.*?\$\1\$"
SQL_NOISE = re.compile(r"--[^\n]*|/\*(?!!).*?\*/|'[^']*'" + STRING, re.S)
SQL_NOISE_ESCAPED = re.compile(r"--[^\n]*|/\*(?!!).*?\*/|'(?:[^'\\]|\\.)*'" + STRING, re.S)      # MySQL: \' stays inside
# SQL that runs text it holds: a DO block, EXECUTE '...', psql's \gexec. Not EXECUTE FUNCTION in a trigger, or GRANT EXECUTE ON.
SQL_BUILT = re.compile(r"\bDO\s+(?:LANGUAGE\s+\w+\s+)?''|\\gexec|\bEXEC(?:UTE)?\b(?!\s+(?:FUNCTION|PROCEDURE|ON)\b)|\bPREPARE\b", re.I)
SQL_GONE = re.compile(r"\b(?:DROP\s+(?:TABLES?|SCHEMA|DATABASE|OWNED)|TRUNCATE)\b", re.I)
SQL_ANALYZE = re.compile(r"EXPLAIN (?:\([^)]*ANALY[SZ]E[^)]*\)|ANALY[SZ]E)(?: VERBOSE)? ", re.I)
SQL_MADE = re.compile(r"CREATE (?:GLOBAL |LOCAL )?TEMP(?:ORARY)? TABLE (?:IF NOT EXISTS )?([^ (]+)", re.I)
SQL_LINE = re.compile(r"\n(?=[ \t]*(?:DROP|TRUNCATE|DELETE|BEGIN|COMMIT|ROLLBACK)\b)", re.I)      # sqlcmd: a statement needs no ;
SQL_DEFINES = re.compile(r"\b(?:CREATE|ALTER)\s+(?:PROC|PROCEDURE|TRIGGER|FUNCTION)\b", re.I)      # its lines run later, if ever
SQL_BARE = re.compile(r"(\A|[;\n])[ \t]*DELETE[ \t]+(?!FROM\b)([\w.\[\]]+)[ \t]*(?=\Z|[;\n])", re.I)         # sqlcmd: DELETE users
SQL_BATCH = re.compile(r"(\n[ \t]*GO[ \t]*(?=\n|\Z))", re.I)
SQL_MAYBE = re.compile(r"\bIF\b(?!\s+(?:NOT\s+)?EXISTS\b)", re.I)          # IF @@ERROR <> 0 ROLLBACK: mostly it does not
SQL_DROP = re.compile(r"DROP (DATABASE|SCHEMA|(?:FOREIGN )?TABLES?|OWNED BY|KEYSPACE|TABLESPACE) (?:IF EXISTS )?(.+)", re.I)
SQL_TRUNCATE = re.compile(r"TRUNCATE (?:TABLE )?(?:IF EXISTS )?(?:ONLY )?(.+)", re.I)
SQL_DELETE = re.compile(r"DELETE (?:[\w.]+ ){0,3}?FROM (?:ONLY )?([^ ;)]+)(.*)", re.I)
SQL_AFTER = re.compile(r" (?:CASCADE|RESTRICT|WITH|FORCE|PURGE|ON|SYNC|RESTART|CONTINUE)\b.*", re.I)
SQL_NARROW = re.compile(r"\b(?:WHERE|LIMIT|USING|JOIN)\b", re.I)
SQL_ALWAYS = re.compile(r"\bWHERE \(?(?:1 ?= ?1|TRUE|1)\)? ?(?:RETURNING .*)?$", re.I)
SQL_MOVES = re.compile(r"(?:\A|[;\n])\s*(?:\\c(?:onnect)?|USE)\s+([^\s;]+)", re.I)
SQL_ENDS = re.compile(r"\\g\w*|(?:\A|(?<=\n))[ \t]*GO[ \t]*(?=\n|\Z)", re.I)          # psql's \g, mysql's \G, sqlcmd's GO
SQL_OWN = re.compile(r"(?:\A|(?<=\n))[ \t]*\\[^\n]*")                                    # psql's own commands


def sql_names(text):
    return [x.strip(" \"`[]*") for x in SQL_AFTER.sub("", text).split(",")]


def sql_wipe(text, safe, undo=True):
    """What the first statement that empties or drops something says, else None. safe: the database is a throwaway one,
    so only the loss of another database counts. undo: ROLLBACK takes a DROP back (MySQL's does not)."""
    if not re.search(r"drop|truncate|delete", text, re.I):
        return None
    for noise in (SQL_NOISE, SQL_NOISE_ESCAPED) if "\\'" in text else (SQL_NOISE,):
        held = []

        def blank(m):
            if m.group(0)[0] not in "'$":
                return " "
            held.append(m.group(0))
            return "''"
        plain = re.sub(r"/\*!\d*|\*/", " ", noise.sub(blank, text))
        if not safe and SQL_BUILT.search(plain) and SQL_GONE.search("\n".join(held)):
            return "SQL that builds and runs its own DROP or TRUNCATE"
        plain = SQL_OWN.sub(";", SQL_ENDS.sub(";", plain))
        found, begun, made = [], None, set()

        def spared(name):
            # MySQL's shop.orders is a table of the database shop, whichever database the client is in
            other = not undo and "." in name
            return throwaway(name) or name.startswith("#") or (not other and (safe or name.lower() in made))     # #t: SQL Server's temporary table
        for st in plain.split(";"):
            st = " ".join(st.split()).lstrip("( ")
            up = st.upper()
            if up.startswith(("BEGIN", "START TRANSACTION")):
                begun = len(found)
            elif up.startswith(("COMMIT", "END")):
                begun = None
            elif up.startswith("ROLLBACK") and " TO " not in up and undo and begun is not None:
                del found[begun:]
                begun = None
            m = SQL_ANALYZE.match(st)
            if m:
                st = st[m.end():]
            if up.startswith("IF "):
                m = re.search(r"\b(?:DROP|TRUNCATE) ", st, re.I)
                st = st[m.start():] if m else st
            m = SQL_MADE.match(st)
            if m:
                made.add(m.group(1).lower())
            m = SQL_DROP.match(st)
            if m:
                kind, names = m.group(1).upper(), sql_names(m.group(2))
                if not all(throwaway(n) if kind == "DATABASE" else spared(n) for n in names):
                    found.append("`DROP %s %s`" % (kind, ", ".join(names)[:80]))
                continue
            m = SQL_TRUNCATE.match(st)
            if m:
                names = sql_names(m.group(1))
                if not all(spared(n) for n in names):
                    found.append("`TRUNCATE %s`" % ", ".join(names)[:80])
                continue
            m = SQL_DELETE.match(st) if up.startswith("DELETE") else SQL_DELETE.search(st) if up.startswith("WITH ") else None
            if m:
                tail = m.group(2) if up.startswith("DELETE") else m.group(2).split(")")[0]
                names = sql_names(m.group(1))
                if (not SQL_NARROW.search(tail) or SQL_ALWAYS.search(tail)) and not spared(names[0]):
                    found.append("`DELETE FROM %s` with no WHERE" % names[0][:80])
        if found:
            return found[0]
    return None


PG_VALUED = {"-c", "-d", "-f", "-h", "-p", "-U", "-v", "-o", "-L", "-F", "-R", "-T", "-P", "--command", "--dbname", "--file",
             "--host", "--port", "--username", "--set", "--variable", "--output", "--pset", "--maintenance-db"}
MY_VALUED = {"-h", "-P", "-u", "-D", "-e", "-S", "--host", "--port", "--user", "--database", "--execute", "--socket"}
# SQL client -> the options that take the next word, the option that names the database, and whether ROLLBACK undoes a DROP
SQL_CLIENTS = {
    "psql": (PG_VALUED, ("-d", "--dbname"), True), "pgcli": (PG_VALUED, ("-d", "--dbname"), True),
    "mysql": (MY_VALUED, ("-D", "--database"), False), "mariadb": (MY_VALUED, ("-D", "--database"), False),
    "mycli": (MY_VALUED, ("-D", "--database"), False), "mysqlsh": (None, ("-D", "--database"), False),
    "sqlcmd": (None, ("-d", "--database-name"), True), "usql": (None, (), True), "cockroach": (None, ("-d", "--database"), True),
    "clickhouse-client": (None, ("-d", "--database"), False), "clickhouse": (None, ("-d", "--database"), False),
    "cqlsh": (None, ("-k", "--keyspace"), False),
}


def batch(text):
    """One batch of sqlcmd, where a statement needs no ; to end the one before."""
    if not SQL_DEFINES.search(text):
        text = SQL_LINE.sub("\n;", SQL_BARE.sub(r"\1DELETE FROM \2", text))
    return re.sub(r"(?i)\bROLLBACK\b", " ", text) if SQL_MAYBE.search(text) else text


def sql_client(name, args, given, env):
    """Every argument is looked at as SQL, whatever option it belongs to: a statement is one from its first word on."""
    valued, named, undo = SQL_CLIENTS[name]
    texts = []
    for a in args:
        texts.append(a)
        m = re.match(r"-[A-Za-z]*?[ceqQ](.+)|--[\w-]+=(.+)", a, re.S)
        texts += [m.group(1) or m.group(2)] if m else []
    texts += [given] if given else []
    if name == "sqlcmd":
        texts = ["".join(batch(b) for b in SQL_BATCH.split(t)) for t in texts]
    names, ops = option_values(args, named), operands(args, valued) if valued else []
    names += [o for o in ops if "://" in o] if names else ops[:1]
    if not names and undo and valued and env.get("PGDATABASE"):
        names = [env["PGDATABASE"]]
    names = [database_of(n) for n in names] + [m.strip("\"'`") for t in texts for m in SQL_MOVES.findall(t)]
    if undo and any("rollback" in t.lower() for t in texts):
        texts = ["\n;\n".join(texts)]               # -c BEGIN -c DELETE... -c ROLLBACK is one session
    for t in texts:
        what = sql_wipe(t, all_throwaway(names), undo)
        if what:
            return wiped("%s, given to `%s`," % (what, name), "deletes the data")
    return None


# ---- other databases ----
DROPDB_VALUED = {"-h", "-p", "-U", "--host", "--port", "--username", "--maintenance-db"}          # its -f is --force


def drop_command(name, args):
    """dropdb NAME and mysqladmin drop NAME."""
    if "--help" in args or "--version" in args:
        return None
    ops = operands(args, DROPDB_VALUED if name == "dropdb" else MY_VALUED)
    if name != "dropdb":
        if "drop" not in ops:
            return None
        ops = ops[ops.index("drop") + 1:]
    if all_throwaway(ops[:1]):
        return None
    return wiped("`%s %s`" % (name + ("" if name == "dropdb" else " drop"), ops[0] if ops else "..."), "deletes the whole database")


REDIS_VALUED = {"-h", "-p", "-s", "-a", "-u", "-r", "-i", "-n", "-d", "-D", "-t", "-X", "--user", "--pass", "--cacert", "--cacertdir", "--cert", "--key",
                "--sni", "--tls-ciphers", "--tls-ciphersuites"}
HERE = re.compile(r"(?:.*@)?((?:127\.|0\.0\.0\.0)[\d.]*|\[?::1\]?|host\.docker\.internal|[^.:/@$]+)(?:[:/].*)?", re.I)


def nearby(host):
    """Whether a host is this machine, or a name with no dot, which is a neighbour in Compose, unless it says prod. A variable
    says neither, also one with a default."""
    m = None if host.startswith("$") else HERE.fullmatch(host.split("://", 1)[-1])
    return m is not None and not says_live(m.group(1))


def redis(name, args, given, env):
    """FLUSHALL empties every project's store on the server. FLUSHDB empties one, on this machine mostly a cache: only one
    on another machine is refused."""
    i = 0
    while i < len(args) and args[i].startswith("-"):
        i += 2 if args[i] in REDIS_VALUED else 1
    away = env.get(ELSEWHERE) == "machine" or not all(nearby(h) for h in option_values(args[:i], ("-h", "-u")))
    for line in [args[i:]] if args[i:] else [x.split() for x in re.split(r"[\n;]", given or "")]:
        word, text = line[0].lower() if line else "", " ".join(line).lower()
        if word == "flushall" or (word.startswith("eval") and "flushall" in text) or (away and "flushdb" in (word if not word.startswith("eval") else text)):
            return ("database-wipe", "`%s %s` empties the store. It cannot be undone without a backup." % (name, line[0].upper()),
                    "look at the keys first (`%s --scan --pattern '...'`) and delete the ones you mean with DEL." % name + ASK)
    return None


MONGO_GONE = (
    (re.compile(r"\.\s*dropDatabase\s*\("), "dropDatabase()"),
    (re.compile(r"\.\s*drop\s*\("), "drop()"),
    (re.compile(r"\.\s*(?:deleteMany|remove)\s*\(\s*(?:\{\s*\}\s*)?[,)]"), "deleteMany({})"),
    (re.compile(r"[rR]unCommand\s*\(\s*\{\s*['\"]?(?:dropDatabase|drop)['\"]?\s*:"), "a drop command"),
)
MONGO_VALUED = {"--eval", "--host", "--port", "-u", "-p", "--username", "--password", "--authenticationDatabase", "--file", "-f"}
MONGO_NAMES = re.compile(r"\b(?:getSiblingDB|getDB)\s*\(\s*['\"]([^'\"]*)|(?:\A|[;\n])\s*use\s+([\w-]+)")


def mongo(name, args, given):
    js = "\n".join(option_values(args, ("--eval",)) + ([given] if given else []))
    names = [database_of(n) for n in operands(args, MONGO_VALUED) if not n.endswith(".js")][:1]
    names += [a or b for a, b in MONGO_NAMES.findall(js)]
    for rx, what in MONGO_GONE:
        if rx.search(js) and not all_throwaway(names):
            return wiped("`%s`, given to `%s`," % (what, name), "deletes the data")
    return None


# ---- frameworks and migration tools ----
RAILS = ("db:drop", "db:reset", "db:purge", "db:truncate_all", "db:migrate:reset", "db:seed:replant", "db:schema:load", "db:setup", "db:migrate VERSION=0")
EVERY_ONE = {"db:drop:all", "db:purge:all"}             # Rails: each local database in database.yml, whatever RAILS_ENV says
DJANGO = ("flush", "reset_db", "reset_schema", "migrate * zero")
TYPEORM = ("schema:drop",)
MIKRO = ("schema:fresh", "schema:drop --run", "schema:drop -r", "migration:fresh")
SEQUELIZE = ("db:drop", "db:migrate:undo:all")
# tool -> the commands that empty its database. The plain words must follow each other (* is any word); a word with a dash or a =
# must be somewhere.
RESETS = {
    "prisma": ("migrate reset", "db push --force-reset", "db push --accept-data-loss", "db update --confirm"),
    "drizzle-kit": ("push --force",),
    "artisan": ("migrate:fresh", "migrate:refresh", "migrate:reset", "db:wipe"),
    "rails": RAILS, "rake": RAILS,
    "supabase": ("db reset", "stop --no-backup"),
    "manage.py": DJANGO, "django-admin": DJANGO, "django": DJANGO,
    "mix": ("ecto.drop", "ecto.reset", "ecto.rollback --all", "ash.reset", "ash_postgres.drop"),
    "sequelize": SEQUELIZE, "sequelize-cli": SEQUELIZE,
    "knex": ("migrate:rollback --all",),
    "typeorm": TYPEORM, "typeorm-ts-node-commonjs": TYPEORM, "typeorm-ts-node-esm": TYPEORM, "cli.js": TYPEORM,
    "mikro-orm": MIKRO, "mikro-orm-esm": MIKRO,
    "console": ("doctrine:database:drop --force", "doctrine:schema:drop --force", "doctrine:fixtures:load", "doctrine:migrations:migrate first"),
    "flyway": ("clean",), "mvn": ("flyway:clean", "liquibase:dropall"), "mvnw": ("flyway:clean", "liquibase:dropall"),
    "gradle": ("flywayclean",), "gradlew": ("flywayclean",),
    "liquibase": ("drop-all", "dropall"), "dbmate": ("drop",), "goose": ("reset", "down-to 0"),
    "migrate": ("drop -database", "down -all -database"),
    "sqlx": ("database drop", "database reset"),
    "diesel": ("database reset", "database drop", "migration revert --all", "migration redo --all"),
    "alembic": ("downgrade base",), "flask": ("db downgrade base",), "atlas": ("schema clean",),
    "dotnet": ("ef database drop", "ef database update 0"), "dotnet-ef": ("database drop", "database update 0"),
    "heroku": ("pg:reset",), "wp": ("db reset", "db drop", "db clean", "site empty"),
    "drush": ("sql:drop", "sql-drop", "site:install", "site-install", "si"),
    "ace": ("migration:fresh", "migration:refresh", "migration:reset", "db:wipe", "db:truncate"), "payload": ("migrate:fresh", "migrate:refresh", "migrate:reset"),
    "ddev": ("delete -O", "delete --omit-snapshot", "stop --remove-data"), "lando": ("destroy",),
}
SAYS_YES = {"db push --accept-data-loss", "push --force", "db update --confirm"}          # these lose only what the change drops
SEVERAL = {"rails", "rake", "mix", "mvn", "mvnw", "gradle", "gradlew", "flyway", "goose", "dbmate", "liquibase", "migrate"}   # the command need not come first
SHORTENED = {"artisan", "console"}          # Symfony's command line: migrate:fre, d:d:d and --forc are read as the whole word
RAKE_ASKS = ("-n", "--dry-run", "-T", "--tasks", "-D", "--describe", "-P", "--prereqs")
# With one of these the tool shows what it would do, or keeps what is there. A tool that does not know the flag stops at it.
SHOWS = {"rails": RAKE_ASKS, "rake": RAKE_ASKS, "artisan": ("--pretend",), "alembic": ("--sql",), "flask": ("--sql",), "atlas": ("--dry-run",),
         "gradle": ("--dry-run", "-m"), "gradlew": ("--dry-run", "-m"), "dotnet": ("--dry-run",), "dotnet-ef": ("--dry-run",),
         "manage.py": ("--plan", "--fake"), "django-admin": ("--plan", "--fake"), "django": ("--plan", "--fake"), "console": ("--append", "--dry-run"),
         "dbmate": ("new", "n"), "goose": ("create",), "migrate": ("create",)}
TEST_VARIABLE = {"rails": ("RAILS_ENV", "RACK_ENV"), "rake": ("RAILS_ENV", "RACK_ENV"), "mix": ("MIX_ENV",), "sequelize": ("NODE_ENV",),
                 "sequelize-cli": ("NODE_ENV",), "knex": ("NODE_ENV",), "ace": ("NODE_ENV",), "console": ("APP_ENV",)}
# The variables a tool takes its database from. One that a tool does not read says nothing about what the tool will hit.
NAMED_BY = {"prisma": ("DATABASE_URL", "DIRECT_URL"), "drizzle-kit": ("DATABASE_URL",), "rails": ("DATABASE_URL",), "rake": ("DATABASE_URL",),
            "artisan": ("DB_DATABASE", "DB_URL"), "console": ("DATABASE_URL",), "sqlx": ("DATABASE_URL",), "diesel": ("DATABASE_URL",),
            "dbmate": ("DATABASE_URL",), "flyway": ("FLYWAY_URL",), "goose": ("GOOSE_DBSTRING",), "ace": ("DB_DATABASE",),
            "payload": ("DATABASE_URI", "DATABASE_URL")}
GIVES_SQL = {"wp": ("db query",), "drush": ("sql:query", "sql-query", "sqlq")}          # their words may be SQL
# Marks among the variables; a real name has no space. IN_CONTAINER: "project" in a Compose project named for tests, "box" in one
# container or service that is. ELSEWHERE: the command runs in a "container" or on another "machine", or a tool in between sets the
# variables itself, so what stands in front of the whole line does not count.
FROM_FILE, IN_CONTAINER, ELSEWHERE = " file", " container", " elsewhere"


def same_word(tool, word, whole):
    word = word.lower().rstrip(",")
    if whole == "*":
        return True
    if tool in ("rails", "rake"):
        return word == whole or word.startswith(whole + ":")               # db:drop:primary
    if tool in ("gradle", "gradlew"):
        return word == whole or word.endswith(":" + whole)
    if tool in SHORTENED and ":" in word:
        a, b = word.split(":"), whole.split(":")
        return len(a) == len(b) and all(x and y.startswith(x) for x, y in zip(a, b))
    return word == whole


def has_flag(tool, args, flag):
    for a in args:
        if a == flag or (a.startswith((flag + "=", "-" + flag + "=")) and not a.endswith("=false")):
            return True
        if tool in SHORTENED and (a == flag[1:3] or (len(a) > 3 and flag.startswith(a))):
            return True
        if tool == "ddev" and len(flag) == 2 and re.fullmatch(r"-[A-Za-z]+", a) and flag[1] in a:           # ddev delete -Oy
            return True
    return False


def runs(tool, args, spec):
    """Whether args run the command spec names. A word after an option may be that option's value, so it is stepped over."""
    path = [w for w in spec.split() if not w.startswith("-") and "=" not in w]
    if not all(has_flag(tool, args, w) for w in spec.split() if w not in path):
        return False
    k = 0
    for i, a in enumerate(args):
        if a.startswith("-"):
            continue
        if same_word(tool, a, path[k]):
            k += 1
            if k == len(path):
                return True
        elif not ASSIGN.match(a) and not (i and args[i - 1].startswith("-") and "=" not in args[i - 1]):
            if tool not in SEVERAL:
                return False
            k = 0
    return False


def framework(tool, args, given, env):
    if "--help" in args or "-h" in args or args[:1] == ["help"] or any(a in SHOWS.get(tool, ()) for a in args):
        return None
    if tool in GIVES_SQL:
        args = [a for a in args if not a.startswith("@")]              # drush @prod, wp @staging: which site, not what to do
    what = next((s for s in RESETS[tool] if runs(tool, args, s)), None)
    if not what:
        # `prisma db execute --stdin`, `manage.py dbshell`, `heroku pg:psql -c`, `wp db query`: SQL by way of the tool
        sql = [given or ""] + (args if tool == "heroku" or any(runs(tool, args, s) for s in GIVES_SQL.get(tool, ())) else [])
        what = next(filter(None, (sql_wipe(t, False) for t in sql)), None)
        return wiped("%s, given to `%s`," % (what, tool), "deletes the data") if what else None
    env = dict(env, **{a.partition("=")[0]: a.partition("=")[2] for a in args if ASSIGN.match(a)})      # rails db:drop RAILS_ENV=test
    urls = [env[k] for k in NAMED_BY.get(tool, ()) if env.get(k)]
    urls += [a.partition("=")[2] if a.startswith("-") else a for a in args if "://" in a and not (tool == "migrate" and "file://" in a)]
    if tool == "migrate":                       # its file:// is where the migrations are
        urls += option_values(args, ("-database", "--database")) + [a.partition("=")[2] for a in args if a.startswith("-database=")]
    modes = [env[k] for k in TEST_VARIABLE.get(tool, ()) + (FROM_FILE,) if env.get(k)]
    if tool in ("sequelize", "sequelize-cli", "knex", "console"):
        modes += option_values(args, ("--env", "-e"))
    if "--linked" not in args and not EVERY_ONE & set(args) and all_throwaway([database_of(u) for u in urls] if urls else modes):
        return None
    if what in SAYS_YES:
        return ("database-reset", "`%s %s` says yes in advance to losing every table and column the change drops." % (tool, what),
                "run it without that flag and show the user what it says would be lost." + ASK)
    test = [k + "=test" for k in TEST_VARIABLE.get(tool, ())[:1]] or \
        [k + ("=app_test" if k == "DB_DATABASE" else "=postgres://localhost/app_test") for k in NAMED_BY.get(tool, ())[:1]]
    say = " For the test database, say so in the command: `%s %s ...`." % (test[0], tool) if test else ""
    if test and env.get(ELSEWHERE):             # in front of the whole line it would not arrive, and the real one would go
        say = " For the test database, name it right where `%s` runs, inside the container or on the server: `env %s %s ...`. In front " \
              "of the whole line it does not arrive." % (tool, test[0], tool)
    first = "use `bin/rails db:prepare`: it sets up a new database, and one that is there it only migrates." \
        if what in ("db:schema:load", "db:setup") else "if a migration fails, fix that one or write another, and keep the data."
    return ("database-reset", "`%s %s` deletes what is in the database. A local one counts: it may hold the only copy." % (tool, what),
            first + ASK + say)


# ---- Docker ----
DOCKERS = {"docker", "podman", "nerdctl", "docker-compose", "podman-compose"}
DOCKER_VALUED = {"-H", "--host", "-c", "--context", "--config", "-l", "--log-level", "--tlscacert", "--tlscert", "--tlskey", "--connection", "--url"}
COMPOSE_VALUED = {"-f", "--file", "-p", "--project-name", "--profile", "--env-file", "--project-directory", "--ansi", "--progress", "--parallel"}
REBUILT = re.compile(r"(?:(?:\A|[_.-])(?:node[_-]?modules|pnpm[_-]store|cargo[_-](?:registry|git))|[_.-](?:cache|vendor|build|go[_-]?mod|maven(?:[_-]repo)?|gradle|cargo|npm|yarn|pnpm|pip|bundle|gems))\Z", re.I)
HOLDS_DATA = re.compile(r"\$|postgres|pg|mysql|maria|mongo|sql|(?:^|[_.-])db(?:[_.-]|$)", re.I)


def after_options(args, valued):
    i = 0
    while i < len(args) and args[i].startswith("-"):
        i += 2 if args[i] in valued else 1
    return args[:i], args[i:]


def compose(name, args):
    """(its options, what follows them) for a Compose command, else None."""
    if name.endswith("-compose"):
        return after_options(args, COMPOSE_VALUED)
    rest = after_options(args, DOCKER_VALUED)[1]
    return after_options(rest[1:], COMPOSE_VALUED) if rest[:1] == ["compose"] else None


def test_project(front, env):
    """Whether a Compose command says it acts on a throwaway project. A project name decides; else the folder, or a file named
    for tests: its own volumes are usually its own, though Compose names the project after the folder (docs/limits.md)."""
    project = option_values(front, ("-p", "--project-name")) or [env[k] for k in ("COMPOSE_PROJECT_NAME",) if env.get(k)]
    if project:
        return throwaway(project[-1])
    folder = unsaid((option_values(front, ("--project-directory",)) or [""])[-1])
    parts = [p for p in folder.split("/") if p not in ("", ".")]
    if parts and (throwaway(parts[-1]) or (parts[0] in ("test", "tests", "e2e") and folder[0] != "/" and ".." not in parts and not says_live(folder))):
        return True                         # tests/integration, not /home/ci/shop
    files = option_values(front, ("-f", "--file")) or [f for f in env.get("COMPOSE_FILE", "").split(":") if f]
    return all_throwaway(["/".join(unsaid(f).split("/")[-2:]) for f in files])


def volumes_too(args):
    """down -v, -v in a cluster of short options, or --volumes; not --volumes=false."""
    return any(a == "--volumes" or (a.startswith("--volumes=") and a.lower() not in ("--volumes=false", "--volumes=0"))
               or re.match(r"-[A-Za-su-z]*v", a) is not None for a in args)


def docker(name, args, env):
    """The volumes a docker command deletes, as a finding."""
    parts = compose(name, args)
    if parts:
        front, rest = parts
        if rest[:1] != ["down"] or "--help" in rest or "--dry-run" in front + rest or not volumes_too(rest[1:]) or test_project(front, env):
            return None
        return gone("`docker compose down -v` also deletes the project's volumes", "run it without -v: the containers go and the data stays.")
    rest = after_options(args, DOCKER_VALUED)[1]
    what = rest[:2]
    if "--help" in rest or not what:
        return None
    if what in (["volume", "rm"], ["volume", "remove"]):
        names = [a for a in rest[2:] if not a.startswith("-")]
        if names and all(throwaway(n) or (REBUILT.search(n) and not HOLDS_DATA.search(n)) for n in names):
            return None
        return gone("`docker volume rm %s` deletes the volume" % (" ".join(names)[:120] or "..."), "leave it in place, or look at what it holds first.")
    if what == ["volume", "prune"]:
        return gone("`docker volume prune` deletes every volume no container uses just now, other projects' included",
                    "leave the volumes (`docker image prune` and `docker builder prune` free space too), or show the user `docker volume ls` and "
                    "ask which one can go.")
    if what == ["system", "prune"] and any(a == "--volumes" or (a.startswith("--volumes=") and not a.endswith("=false")) for a in rest):
        return gone("`docker system prune --volumes` also deletes volumes, other projects' included", "run it without --volumes.")
    if name == "podman" and what == ["system", "reset"]:
        return gone("`podman system reset` deletes every container, image and volume", "remove the one thing that is in the way.")
    return None


ASK = " If the data must go, tell the user what is in it and make a copy. If they agree to this one command, run it on its own with " \
      "CLAUDE_GUARD_OVERRIDE='<reason>' in front."


def wiped(what, does):
    return ("database-wipe", "%s %s. It cannot be undone without a backup." % (what, does),
            "read before you delete (SELECT count(*)), and narrow it to the rows or the test database you mean." + ASK)


def gone(what, instead):
    return ("docker-volumes", what + ". A volume is where a database in a container keeps its data.", instead + ASK)


# ---- one command ----
# Programs that run the command after them, or a command inside one of their words.
LAUNCHERS = {
    "npx", "bunx", "pnpx", "npm", "pnpm", "yarn", "bun", "node", "deno", "php", "python", "ruby", "bundle", "uv", "uvx", "poetry", "pipenv", "pdm",
    "hatch", "conda", "rye", "pipx", "sail", "ddev", "lando", "kubectl", "oc", "ssh", "autossh", "vagrant", "heroku", "flyctl", "fly", "railway", "doppler",
    "op", "infisical", "chamber", "aws-vault", "direnv", "mise", "asdf", "dotenv", "dotenv-cli", "dotenvx", "env-cmd", "turbo", "nx", "su", "runuser",
    "gosu", "setsid", "watch", "parallel", "script", "find", "arch", "nix", "nix-shell", "devbox", "concurrently", "winpty", "gtimeout", "chronic", "ionice",
    "unbuffer", "noglob", "busybox", "symfony", "expect", "tmux", "screen", "flock", "lima", "limactl", "colima", "multipass", "wsl", "cross-env",
    "rbenv", "pyenv", "volta", "corepack", "devcontainer", "kamal",
}
READS_CODE = {"node", "deno", "php", "python", "ruby"}          # their quoted words are programs of their own, not shell text
# A launched program that only reads: a tool's name after it is a word to look for. Only the bare word counts, and not as the
# value of an option (docker exec -u git), and a text to run after it still does (su git -c '...').
READERS = {"grep", "egrep", "fgrep", "rg", "ag", "which", "whereis", "type", "ls", "cat", "head", "tail", "less", "wc", "stat", "file", "man", "echo",
           "sed", "awk", "git", "pytest", "jest", "vitest", "view", "readlink", "realpath"}
RUN_THIS = {"-c", "-C", "--command", "--run"}
EXECS = {"-exec", "-execdir", "-ok", "-okdir"}
EXEC_VALUED = {"-u", "--user", "-e", "--env", "-w", "--workdir", "--index", "--env-file", "--detach-keys"}
ENV_FILES = {"dotenv", "dotenv-cli", "dotenvx", "env-cmd"}
SAID = {"-m", "--message", "--grep", "--title", "--body", "--description"}                    # the word after one is text for people
SSH_VALUED = {"-" + c for c in "BbcDEeFIiJLlmOopQRSWw"}
DROPPERS, REDISES, MONGOS = {"dropdb", "mysqladmin", "mariadb-admin"}, {"redis-cli", "valkey-cli", "keydb-cli"}, {"mongosh", "mongo"}
CLIENTS = set(SQL_CLIENTS) | DROPPERS | REDISES | MONGOS
TOOLS = set(RESETS) | DOCKERS | CLIENTS
DEEPEST = 6


# Launchers that run the command on another machine: a variable set in front of them does not arrive there.
REMOTE = {"ssh", "autossh", "kubectl", "oc", "vagrant", "heroku", "flyctl", "fly", "kamal", "lima", "limactl", "colima", "multipass", "devcontainer"}
# Tools that run the command in a container of the project, and tools that set the variables themselves: one in front does not count.
BOXED, SETTERS = {"sail", "ddev", "lando"}, {"doppler", "railway", "infisical"}
# A variable that says no address: $POSTGRES_USER, ${DB_NAME:-app}. A bare $DB may well hold a URL.
WHO = re.compile(r"\$\{?(?:\w+(?:DB|DATABASE)|\w*?(?:NAME|USER|PASSWORD|PASS|PWD|PW|AUTH|PORT|PATH|FILE|DIR))(?::?[-=][^{}]*)?\}?")
HOSTED = re.compile(r"\bhost(?:addr)?=(\S+)")
ITSELF = re.compile(r"localhost|(?:127\.|0\.0\.0\.0)[\d.]*|\[?::1\]?", re.I)
SAYS_WHERE = re.compile(r"host|ur[il]|dsn|dbname|connection", re.I)


def inside(host, where):
    """Whether an address is that of the test container itself (or one named for tests) or, in a test project, of a neighbour."""
    if host.startswith("/"):
        return True                         # a socket
    if where != "box":
        return nearby(host) and "host.docker.internal" not in host.lower()
    m = None if host.startswith("$") else HERE.fullmatch(host.split("://", 1)[-1])
    return m is not None and (ITSELF.fullmatch(m.group(1)) is not None or throwaway(m.group(1)))


def stays_inside(args, where):
    """Whether a client in a test container or project connects to it or, in a project, to a neighbour: no address elsewhere, or
    in a variable. The neighbour of one container named for tests is often the real database."""
    hosts = option_values(args, ("-h", "--host")) + [m.group(1) for a in args for m in HOSTED.finditer(a)]
    hosts += [a for a in args if "://" in a and not re.search(r"\s", a)]
    if not all(inside(h, where) for h in hosts):
        return False
    values = [a.partition("=") for a in args]
    values = [k if not k.startswith("--") else v if SAYS_WHERE.search(k) else "" for k, _, v in values]
    return not any(v.startswith("$") and (says_live(v) or not WHO.fullmatch(v)) for v in values)


ADDRESS = re.compile(r"UR[IL]|DSN|HOST|SERVER|DBSTRING")
OF_DATA = re.compile(r"DATABASE|DATASOURCE|DIRECT|DB|PG|POSTGRES|SQL|MARIA|MONGO|REDIS|JDBC|FLYWAY|CLICKHOUSE|COCKROACH|CASSANDRA|CQLSH")


def sent_away(env, where):
    """Whether a variable set there (docker run -e, env, sh -c 'PGHOST=db ...') is the address of a database that is not one for tests."""
    return any(v and ADDRESS.search(k) and OF_DATA.search(k) and not inside(v, where) and not throwaway(database_of(v)) for k, v in env.items())


def judge(words, given, env, depth):
    name, args = base(words[0]), words[1:]
    if name in SHELLS:
        for j in range(len(args) - 1):
            if args[j] == "-c" or re.fullmatch(r"-[a-z]*c[a-z]*", args[j]):
                return scan(args[j + 1], env, depth + 1, given)
        return scan(given, env, depth + 1) if given else None
    if name == "eval":
        return scan(" ".join(args), env, depth + 1, given)
    docks = name in DOCKERS
    where = env.get(IN_CONTAINER)
    if name in (TOOLS if where == "project" else CLIENTS) and not docks and name != "heroku" and where and stays_inside(args, where) \
            and not sent_away(env, where):
        return None
    if name in SQL_CLIENTS:
        return sql_client(name, args, given, env)
    if name in DROPPERS:
        return drop_command(name, args)
    if name in REDISES:
        return redis(name, args, given, env)
    if name in MONGOS:
        return mongo(name, args, given)
    hit = None
    if docks or name == "sail":
        hit = docker("docker-compose" if name == "sail" else name, args, env)
        if hit or (docks and not {"exec", "run"} & set(args)):
            return hit
    elif name in RESETS:
        hit = framework(name, args, given, env)
        if hit or name not in LAUNCHERS:
            return hit
    program = name.rstrip("0123456789.")
    if not docks and program not in LAUNCHERS:
        return None
    if name in ENV_FILES:
        files = [os.path.basename(f) for f in option_values(args, ("-e", "-f", "--file"))]
        if all_throwaway(files):
            env = dict(env, **{FROM_FILE: "test"})              # dotenv -e .env.test -- names the test database
    if docks or program in REMOTE:
        parts = compose(name, args) if docks else None
        box = operands(args[args.index("exec") + 1:], EXEC_VALUED)[:1] if docks and "exec" in args else []       # docker exec app_test_db psql ...
        where = "project" if parts and test_project(parts[0], env) else "box" if all_throwaway(box) else ""
        handed = {}
        for v in option_values(args, ("-e", "--env")) if docks else []:                         # docker exec -e RAILS_ENV, --env=RAILS_ENV=test
            if ASSIGN.match(v):
                handed[v.partition("=")[0]] = v.partition("=")[2]
            elif ASSIGN.match(v + "="):
                handed[v] = env.get(v, "$" + v)
        if docks and "run" in args:
            files = option_values(args[args.index("run"):], ("--env-file", "--env-from-file"))
            if all_throwaway([os.path.basename(f) for f in files]):
                handed[FROM_FILE] = "test"
        env = {ELSEWHERE: "container" if docks and env.get(ELSEWHERE) != "machine" else "machine"}
        env.update(handed, **({IN_CONTAINER: where} if where else {}))
    elif name in BOXED or (name in SETTERS and not any(a.startswith("--preserve-env") for a in args)):
        env = {k: v for k, v in env.items() if k in (IN_CONTAINER, ELSEWHERE)}
        env.setdefault(ELSEWHERE, "container")
    start, reading = 0, False
    if name == "find":
        start = next((j for j, a in enumerate(args) if a in EXECS), len(args))
    for j in range(start, len(args)):
        a, before = args[j], args[j - 1] if j else ""
        spaced = re.search(r"\s", a)
        tool = "" if spaced else base(a)
        if a in READERS and (not before.startswith("-") or before == "--" or before in EXECS):
            reading = True
        elif reading and before not in RUN_THIS:
            continue
        elif tool in ENV_FILES or tool in REMOTE or tool in BOXED or tool in SETTERS:
            return judge(args[j:], given, env, depth)
        elif tool in TOOLS or tool in SHELLS:
            hit = judge(args[j:], given, env, depth)
        elif ASSIGN.match(a) and not spaced:
            env = dict(env, **{a.partition("=")[0]: a.partition("=")[2]})       # cross-env NODE_ENV=test, docker exec app env A=b
        elif spaced and program not in READS_CODE and before not in SAID:
            hit = scan(a, env, depth + 1, given)
        if hit:
            return hit
    if given and program in ("ssh", "autossh", "su", "runuser") and len([o for o in operands(args, SSH_VALUED) if o != "-"]) < 2:
        return scan(given, env, depth + 1)                      # no command of its own: a shell there reads the text
    return None


def printed(words, given):
    """What a command before a pipe prints, as far as its text says: echo, printf, a client asked to write SQL, or
    whatever it was handed itself (cat, tee, sed)."""
    name = base(words[0]) if words else ""
    if name == "echo":
        return re.sub(r"^(?:-[neE]+ )+", "", " ".join(words[1:])).replace("\\n", "\n")
    if name == "printf":
        return "\n;\n".join(words[1:]).replace("\\n", "\n")
    if name in SQL_CLIENTS:
        return "\\gexec " + " ".join(words[1:])
    return given


def only_asks(words):
    """command -v dropdb: a question whether it is there."""
    i = 0
    while i < len(words) and (words[i] in KEYWORDS or ASSIGN.match(words[i])):
        i += 1
    return words[i:i + 1] == ["command"] and re.fullmatch(r"-p?[vV]", (words[i + 1:i + 2] or [""])[0]) is not None


SETS = {"export", "readonly", "declare", "typeset", "local"}
OPENS, CLOSES = {"if", "while", "until", "for", "case", "select", "{"}, {"fi", "done", "esac", "}"}
ENDS, ASKS = CLOSES | {"else", "elif"}, {"[", "[[", "test"}


def opened(words):
    """How many blocks a simple command opens: `if {` two, `function f {` one."""
    n = 0
    for w in words:
        n += w in OPENS
        if w not in KEYWORDS:
            break
    return n + (words[0] == "function" and "{" in words[:3])


def put_back(marks, known, env):
    """What was set only for now is over: the values are again what they were."""
    for k, was, was_env in marks:
        for held, value in ((known, was), (env, was_env)):
            if value is None:
                held.pop(k, None)
            else:
                held[k] = value


def scan(cmd, env, depth, given=None):
    """given: what the whole text reads on standard input. A name for tests that is set in brackets, in a chain (A && DB=app_test)
    or in a block (if, a loop, a function) counts there and not after it: now[k] and held[k] keep the values from before."""
    if depth > DEEPEST:
        return None
    env, known, before = dict(env), {}, None
    # deep: open blocks; asked: a [ stands before this in its chain; again: also since the last ||
    deep, asked, again, now, held, either, outside = 0, False, False, {}, {}, set(), []
    for words, own_text, piped, joined, level, low, runs in segments(cmd):
        while len(outside) > low:                               # the brackets are closed: nothing set in them is left
            env, known, deep, asked, again, now, held, either = outside.pop()
        fresh = joined in ("", "&")
        if fresh or "||" in joined:
            either = set() if fresh else either | set(now)      # A && DB=ci || DB=app_test: one of the two is set
            put_back([(k,) + v for k, v in now.items()], known, env)
            now, asked, again = {}, asked and not fresh, False
        while len(outside) < level:                             # a script of its own begins
            outside.append((env, known, deep, asked, again, now, held, either))
            env, known, now, held, either, asked, again, fresh = dict(env), dict(known), {}, dict(held), set(), False, False, True
        if words[0] in ENDS:
            while held and held[list(held)[-1]][2] >= deep:
                k, v = held.popitem()
                put_back([(k,) + v[:2]], known, env)
        deep = max(0, deep + opened(words) - (words[0] in CLOSES))
        again = again or next((w for w in words if w not in KEYWORDS), "") in ASKS
        asked = asked or again
        for text in runs:                                       # $(...) and the like run first
            hit = scan(filled(text, known), env, depth + 1, given)
            if hit:
                return hit
        words = [filled(w, known) for w in words]
        text = filled(own_text, known) if own_text is not None else before if piped else given
        before = None
        if only_asks(words):
            continue
        try:
            own, words = unwrap(words)
        except ValueError:
            continue                    # env -S with an open quote: that command fails, and the ones after it still run
        if words[:1] == ["unset"]:
            for w in words[1:]:
                env.pop(w, None)
                known.pop(w, None)
            continue
        if words and words[0] in SETS:
            own.update((w.partition("=")[0], w.partition("=")[2]) for w in words[1:] if ASSIGN.match(w))
            own.update((w, known[w]) for w in words[1:] if w in known)
        if not words or words[0] in SETS:
            for k, v in own.items():
                sure = fresh or (k in either and not again)
                was = known.get(k, env.get(k))
                if (sure and not deep) or not throwaway(database_of(v)):
                    now.pop(k, None)
                    held.pop(k, None)                       # a real name set under a condition may be the one that is left
                elif k not in now and k not in held and (deep or asked or was is not None) and (was is None or not throwaway(database_of(was))):
                    if sure:
                        held[k] = known.get(k), env.get(k), deep
                    else:
                        now[k] = known.get(k), env.get(k)
                known[k] = v
                if k in env or words[:1] == ["export"]:
                    env[k] = v          # otherwise only this shell sees it
            continue
        hit = judge(words, text, dict(env, **own), depth)
        if hit:
            return hit
        before = printed(words, text)
    return None


def find(cmd, cwd=""):
    return scan(cmd, {}, 0)


OVERRIDE = re.compile(r"""\s*CLAUDE_GUARD_OVERRIDE=(?:'([^']*)'|"([^"]*)"|([^\s;&|]+))\s+\S""")


def log_override(guard, cls, reason, data):
    import json, time
    logdir = (os.environ.get("CLAUDE_SAFETY_LOG_DIR") or os.environ.get("CLAUDE_PLUGIN_DATA")
              or os.path.expanduser("~/.local/state/claude-safety"))
    row = {"ts": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "guard": guard, "verdict": "override",
           "class": cls, "reason": " ".join(reason.split())[:200], "cwd": str(data.get("cwd") or ""),
           "unattended": "0"}
    try:
        os.makedirs(logdir, exist_ok=True)
        with open(os.path.join(logdir, "ledger.jsonl"), "a", encoding="utf-8") as fh:
            fh.write(json.dumps(row, ensure_ascii=False) + "\n")
    except OSError:
        pass


def run(guard, find):
    import json
    try:
        data = json.loads(os.fdopen(3, "rb").read().decode("utf-8", "replace") or "{}")
        if not isinstance(data, dict):
            raise ValueError("not an object")
    except Exception:               # RecursionError too: Python 3.9 stops at about 1,000 levels of nesting
        sys.stderr.write("BLOCKED by data-guard [UNREADABLE]: this tool call could not be read, so it is refused rather than let "
                         "through unchecked.\n"
                         "DO THIS INSTEAD: send the call again in its usual form, or ask the person to run it themselves.\n")
        sys.exit(2)
    try:
        check_size(data)
        if data.get("tool_name") not in ("Bash", "Monitor"):
            return 0
        cmd = (data.get("tool_input") or {}).get("command") or ""
        if not isinstance(cmd, str) or not cmd.strip():
            return 0
        PERL_ENV[0] = perl_env_named(cmd)     # a PERL* variable: perl may run code before exec
        hit = find(cmd, str(data.get("cwd") or ""))
    except RecursionError:
        too_complex("it is nested too deeply to judge")
    except Exception:
        return 0  # unsure what the command does: allow it
    if not hit:
        return 0
    cls, what, instead = hit
    m = OVERRIDE.match(cmd)
    reason = next((g for g in m.groups() if g), "").strip() if m else ""
    if reason:
        if os.environ.get("CLAUDE_SAFETY_UNATTENDED") != "1":
            log_override(guard, cls, reason, data)
            return 0
        what += " CLAUDE_GUARD_OVERRIDE is refused in unattended mode, because nobody is there to mean it."
    sys.stderr.write("BLOCKED by %s [%s]: %s\nDO THIS INSTEAD: %s\n" % (guard, cls, what, instead))
    return 2


sys.exit(run("data-guard", find))
PY
RC=$?
if [ "$JUDGE" != - ]; then
  # extras.py says 10 when it allows. A 0 is not its answer: a damaged copy can end that way.
  if [ "$RC" = 10 ]; then exit 0; fi
  if [ "$RC" = 0 ]; then
    echo "BLOCKED by data-guard [library-incomplete]: the safety plugin's library 'extras.py' gave no answer, so this command cannot be judged and is refused." >&2
    echo "DO THIS INSTEAD: stop and tell the user: the guards' files need repair (reinstall or update the plugin)." >&2
    exit 2
  fi
fi
exit "$RC"
