//! guards/data-guard.sh: the Python inside it. The functions keep its names and its order.

use crate::gitguard::{unicode_escape, Fail, Hit, SHELL_C};
use crate::pyutil::{self, basename, chars, strip};
use crate::re::{self, pyre};
use crate::shell::{self, Work, SHELLS};
use std::collections::{HashMap, HashSet};

type R<T> = Result<T, Fail>;
type Vars = HashMap<String, String>;

// ---- reading a command line ----
pyre!(HEREDOC, r##"(?<!<)<<-?\s*(['"]?)\\?([\w.-]+)\1"##);

/// A here-document becomes a here-string on its line: what reads it, a shell or a database client, gets it as one text.
fn unheredoc(w: &mut Work, cmd: &str) -> R<String> {
    w.take(cmd.len())?;
    let lines: Vec<&str> = cmd.split('\n').collect();
    let mut out: Vec<String> = Vec::new();
    let mut i = 0;
    while i < lines.len() {
        let line = lines[i];
        i += 1;
        if line.trim_start_matches(pyutil::isspace).starts_with('#') {
            continue;
        }
        let found = if line.contains("<<") { HEREDOC.caps(line)? } else { None };
        let Some(m) = found else {
            out.push(line.to_string());
            continue;
        };
        let end_word = m.get(2).map_or("", |m| m.as_str());
        let mut body = Vec::new();
        while i < lines.len() && strip(lines[i]) != end_word {
            w.take(lines[i].len())?;
            body.push(lines[i]);
            i += 1;
        }
        i += 1;
        w.take(line.len())?;
        let (from, to) = m.get(0).map_or((0, 0), |m| (m.start(), m.end()));
        out.push(format!("{}<<< '{}'{}", &line[..from], body.join("\n").replace('\'', "'\\''"), &line[to..]));
    }
    Ok(out.join("\n"))
}

/// Where the ) is that closes the bracket opened just before i; none, too, for a `case`, whose patterns have a ) of their own.
fn closing(w: &mut Work, t: &[char], mut i: usize) -> R<Option<usize>> {
    let (from, mut deep, mut quote, mut word) = (i, 1usize, '\0', String::new());
    let mut found = None;
    while i < t.len() {
        let c = t[i];
        if c == '\\' && quote != '\'' {
            i += 2;
            word = "\\".into();
            continue;
        }
        if quote != '\0' {
            if c == quote {
                quote = '\0';
            }
        } else if c == '\'' || c == '"' {
            quote = c;
        } else if c == '#' && " \t\n;&|()".contains(t[i - 1]) {
            match pyutil::find(t, '\n', i) {
                Some(k) => i = k,
                None => break,
            }
        } else if c == '(' {
            deep += 1;
        } else if c == ')' {
            deep -= 1;
            if deep == 0 {
                found = Some(i);
                break;
            }
        }
        if pyutil::isalnum(c) {
            word.push(c);
        } else {
            word.clear();
        }
        if word == "case" && !t.get(i + 1).is_some_and(|c| pyutil::isalnum(*c)) {
            break;
        }
        i += 1;
    }
    w.take(i.min(t.len()) - from.min(t.len()))?;
    Ok(found)
}

/// One line of shell: $'...' decoded, a joined line joined, a new line outside quotes as a ; of its own. What an unquoted $(...),
/// <(...) or `...` runs goes to inner, and a mark with its number stays in the word it is part of.
fn flat(w: &mut Work, text: &str, inner: &mut Vec<String>) -> R<String> {
    w.take(text.len())?;
    let t = chars(text);
    let n = t.len();
    let mut out = String::with_capacity(text.len());
    let (mut i, mut single, mut double) = (0, false, false);
    while i < n {
        let c = t[i];
        let tick = c == '`';
        if !single && !double && (tick || ("$<>".contains(c) && pyutil::at(&t, i + 1) == '(')) {
            let end = if tick { pyutil::find(&t, '`', i + 1) } else { closing(w, &t, i + 2)? };
            if let Some(end) = end {
                inner.push(t[if tick { i + 1 } else { i + 2 }..end].iter().collect());
                w.take(end - i)?;
                out.push_str(&format!("\"{}(\u{1}{}\u{1})\"", if tick { '$' } else { c }, inner.len() - 1));
                i = end + 1;
                continue;
            }
        }
        if c == '\\' && !single && i + 1 < n {
            if t[i + 1] != '\n' {
                out.push(c);
                out.push(t[i + 1]);
            }
            i += 2;
        } else if c == '\'' && !double {
            single = !single;
            out.push(c);
            i += 1;
        } else if c == '"' && !single {
            double = !double;
            out.push(c);
            i += 1;
        } else if c == '#' && !single && !double && (i == 0 || " \t\n;&|()".contains(t[i - 1])) {
            i = pyutil::find(&t, '\n', i).unwrap_or(n);
        } else if c == '$' && pyutil::at(&t, i + 1) == '\'' && !single && !double {
            let mut j = i + 2;
            let mut body = String::new();
            while j < n && t[j] != '\'' {
                let piece = pyutil::sl(&t, j, j + if t[j] == '\\' { 2 } else { 1 });
                body.extend(piece);
                j += piece.len();
            }
            w.take(body.len())?;
            let body = unicode_escape(&body).unwrap_or(body);
            out.push('\'');
            out.push_str(&body.replace('\'', "'\\''"));
            out.push('\'');
            i = j + 1;
        } else {
            if (c == '\n' || c == '`') && !single && !double {
                out.push_str(" ; ");
            } else {
                out.push(c);
            }
            i += 1;
        }
    }
    Ok(out)
}

/// A simple command: its words, the here-string it reads, whether it stands after a pipe, what joins it to the one before ("" or
/// "&" for a new statement, else the && or the like), how many brackets it stands in, the fewest open since the one before, and the
/// texts its $(...) run.
#[derive(Default)]
struct Segment {
    words: Vec<String>,
    given: Option<String>,
    piped: bool,
    joined: String,
    level: usize,
    low: usize,
    runs: Vec<String>,
}

fn segments(w: &mut Work, cmd: &str) -> R<Vec<Segment>> {
    let text = unheredoc(w, cmd)?;
    match lex_segments(w, &text) {
        Err(Fail::Unsure) => {
            let mut out = Vec::new();
            for line in text.split('\n') {
                match lex_segments(w, line) {
                    Ok(mut s) => out.append(&mut s),
                    Err(Fail::Unsure) => {}
                    Err(e) => return Err(e),
                }
            }
            Ok(out)
        }
        r => r,
    }
}

pyre!(MARK, "\u{1}([0-9]{1,6})\u{1}");

fn lex_segments(w: &mut Work, text: &str) -> R<Vec<Segment>> {
    let mut inner = Vec::new();
    let text = flat(w, text, &mut inner)?;
    w.take(text.len() * 4)?;
    let c = chars(&text);
    let mut lex = pyutil::Shlex::new(&c, true);
    let mut out = Vec::new();
    let mut seg = Segment::default();
    let mut skip = String::new();
    let mut inside = 0usize;
    let mut arm = false; // inside `case`, where a pattern comes next: its ) closes no bracket
    while let Some(tok) = lex.token()? {
        let mut tok = tok;
        if tok.contains('\u{1}') {
            let mut more = 0;
            tok = MARK.sub(&tok, |m| match m[1].parse::<usize>().ok().and_then(|k| inner.get(k)) {
                Some(body) => {
                    more += body.len();
                    seg.runs.push(body.clone());
                    body.clone()
                }
                None => m[0].to_string(),
            })?;
            w.take(more * 2)?;
        }
        if !skip.is_empty() {
            if skip == "<<<" {
                seg.given = Some(tok);
            }
            skip.clear();
            continue;
        }
        if !tok.is_empty() && tok.chars().all(|c| "();<>|&".contains(c)) {
            if tok.chars().any(|c| "();|".contains(c)) || tok == "&" || tok == "&&" {
                arm = (arm || seg.words.iter().find(|x| !shell::keyword(x)).is_some_and(|x| x == "case")) && seg.words.first().is_none_or(|x| x != "esac");
                if !seg.words.is_empty() {
                    seg.level = inside;
                    out.push(std::mem::take(&mut seg));
                    seg.low = inside;
                }
                seg.piped = seg.piped || (tok.contains('|') && !tok.contains("||"));
                arm = arm || tok.contains(";;");
                for c in tok.chars() {
                    match c {
                        '&' | '|' => seg.joined.push(c),
                        '(' | ')' if arm => {
                            arm = false;
                            inside += usize::from(c == '(');
                        }
                        '(' | ')' => {
                            inside = if c == '(' { inside + 1 } else { inside.saturating_sub(1) };
                            seg.low = seg.low.min(inside);
                        }
                        _ => {}
                    }
                }
            } else {
                skip = tok;
            }
            continue;
        }
        seg.words.push(tok);
    }
    if !seg.words.is_empty() || !seg.runs.is_empty() {
        if seg.words.is_empty() {
            seg.words.push(":".into());
        }
        seg.level = inside;
        out.push(seg);
    }
    Ok(out)
}

// ---- what a name says ----
pyre!(THROWAWAY, r"\A(?:tests?|testing|tmp|temp|scratch|sandbox|ci|e2e|throwaway|disposable)(?:db|database)?[0-9]*\Z");
pyre!(WHOLE, r"\A(?:\$\{(\w+)(?::?[-=]([^{}]*)|:?\?[^{}]*)?\}|\$(\w+))\Z");
pyre!(SUBSTITUTION, r"\$\([^()]*\)");
pyre!(VARIABLES, r"\$\{(\w+)\}|\$(\w+)");
pyre!(DBNAME, r"\bdbname=(\S+)");
const LIVE: [&str; 8] = ["prod", "production", "prd", "live", "staging", "main", "master", "primary"];
const RUN_IDS: [&str; 6] = ["CI_JOB_ID", "CI_PIPELINE_ID", "CI_PIPELINE_IID", "GITHUB_RUN_ID", "GITHUB_RUN_NUMBER", "BUILD_NUMBER"];

const MOST_VALUE: usize = 4096;
const MOST_FILLED: usize = 65536;

fn either<'t>(m: &fancy_regex::Captures<'t, str>) -> &'t str {
    m.get(1).or_else(|| m.get(2)).map_or("", |m| m.as_str())
}

/// text with the variables this command set filled in; any other stays as written.
fn filled(text: &str, known: &Vars) -> R<String> {
    if known.is_empty() || !text.contains('$') {
        return Ok(text.to_string());
    }
    let mut room = MOST_FILLED;
    Ok(VARIABLES.sub(text, |m| match known.get(either(m)) {
        Some(v) if v.chars().count() <= MOST_VALUE.min(room) => {
            room -= v.chars().count();
            v.clone()
        }
        _ => m[0].to_string(),
    })?)
}

fn throwaway(name: &str) -> R<bool> {
    let name = match WHOLE.caps(name)? {
        Some(m) => {
            // the default of ${TEST_DB:-app} has to be a throwaway too
            if let Some(d) = m.get(2).map(|m| m.as_str()).filter(|d| !d.is_empty()) {
                if !throwaway(&database_of(d)?)? {
                    return Ok(false);
                }
            }
            let n = m.get(1).or_else(|| m.get(3)).map_or("", |m| m.as_str());
            if RUN_IDS.contains(&n) {
                return Ok(true);
            }
            n.strip_prefix("CI_").unwrap_or(n).to_string()
        }
        None => VARIABLES.sub(&SUBSTITUTION.sub(name, |_| String::new())?, |_| String::new())?.replace("$$", ""),
    };
    if name.contains('$') || name.chars().any(pyutil::isspace) {
        return Ok(false);
    }
    let low = name.to_lowercase();
    let mut any = false;
    for p in low.split(|c: char| !(c.is_ascii_lowercase() || c.is_ascii_digit())) {
        any = any || THROWAWAY.has(p)?;
    }
    Ok(any && !says_live(&name))
}

fn all_throwaway<S: AsRef<str>>(names: &[S]) -> R<bool> {
    for n in names {
        if !throwaway(n.as_ref())? {
            return Ok(false);
        }
    }
    Ok(!names.is_empty())
}

/// text with each $(...) as a $$, which says nothing: a test/ in `$(cat /run/test/name)` is no part of the name.
fn unsaid(text: &str) -> R<String> {
    let mut text = text.to_string();
    for _ in 0..4 {
        if !text.contains("$(") {
            return Ok(text);
        }
        text = SUBSTITUTION.sub(&text, |_| "$$".into())?;
    }
    Ok(if text.contains("$(") { "$(".into() } else { text })
}

/// The database a URL, a conninfo string or a plain name points at. ${DATABASE_URL:-postgres://localhost/app_test} stays whole.
fn database_of(target: &str) -> R<String> {
    if WHOLE.has(target)? {
        return Ok(target.to_string());
    }
    let target = unsaid(target)?;
    let target = target.as_str();
    if let Some(m) = DBNAME.caps(target)? {
        return Ok(m[1].to_string());
    }
    let rest = target.split(['?', '#']).next().unwrap_or("");
    if let Some((_, rest)) = rest.split_once("://") {
        return Ok(rest.rsplit_once('/').map_or("", |x| x.1).to_string());
    }
    Ok(basename(rest).to_string())
}

fn base(word: &str) -> String {
    let name = basename(word).to_lowercase();
    let name = name.strip_prefix("npm:").unwrap_or(&name).split('@').next().unwrap_or("");
    name.strip_suffix(".exe").or_else(|| name.strip_suffix(".cmd")).unwrap_or(name).to_string()
}

fn option_values(args: &[String], names: &[&str]) -> Vec<String> {
    let mut out = Vec::new();
    for (i, a) in args.iter().enumerate() {
        if names.contains(&a.as_str()) {
            out.extend(args.get(i + 1).cloned());
        } else if a.starts_with("--") {
            if let Some((k, v)) = a.split_once('=') {
                if names.contains(&k) {
                    out.push(v.to_string());
                }
            }
        } else if let Some(k) = a.char_indices().nth(2).map(|x| x.0) {
            if names.contains(&&a[..k]) {
                out.push(a[k..].trim_start_matches('=').to_string());
            }
        }
    }
    out
}

fn operands<'a>(args: &'a [String], valued: &[&str]) -> Vec<&'a str> {
    let mut out = Vec::new();
    let mut i = 0;
    while i < args.len() {
        let a = args[i].as_str();
        if a.starts_with('-') && a.len() > 1 {
            i += if shell::takes_next(a, valued) { 2 } else { 1 };
        } else {
            out.push(a);
            i += 1;
        }
    }
    out
}

fn cut(s: &str, n: usize) -> String {
    s.chars().take(n).collect()
}

// ---- SQL ----
pyre!(SQL_WORDS, r"(?i)drop|truncate|delete");
pyre!(SQL_NOISE, r"(?s)--[^\n]*|/\*(?!!).*?\*/|'[^']*'|\$(\w*)\$.*?\$\1\$");
pyre!(SQL_NOISE_ESCAPED, r"(?s)--[^\n]*|/\*(?!!).*?\*/|'(?:[^'\\]|\\.)*'|\$(\w*)\$.*?\$\1\$");
pyre!(SQL_MARKS, r"/\*!\d*|\*/");
pyre!(SQL_BUILT, r"(?i)\bDO\s+(?:LANGUAGE\s+\w+\s+)?''|\\gexec|\bEXEC(?:UTE)?\b(?!\s+(?:FUNCTION|PROCEDURE|ON)\b)|\bPREPARE\b");
pyre!(SQL_GONE, r"(?i)\b(?:DROP\s+(?:TABLES?|SCHEMA|DATABASE|OWNED)|TRUNCATE)\b");
pyre!(SQL_ANALYZE, r"(?i)\AEXPLAIN (?:\([^)]*ANALY[SZ]E[^)]*\)|ANALY[SZ]E)(?: VERBOSE)? ");
pyre!(SQL_IF, r"(?i)\b(?:DROP|TRUNCATE) ");
pyre!(SQL_MADE, r"(?i)\ACREATE (?:GLOBAL |LOCAL )?TEMP(?:ORARY)? TABLE (?:IF NOT EXISTS )?([^ (]+)");
pyre!(SQL_DROP, r"(?i)\ADROP (DATABASE|SCHEMA|(?:FOREIGN )?TABLES?|OWNED BY|KEYSPACE|TABLESPACE) (?:IF EXISTS )?(.+)");
pyre!(SQL_LINE, r"(?i)\n(?=[ \t]*(?:DROP|TRUNCATE|DELETE|BEGIN|COMMIT|ROLLBACK)\b)");
pyre!(SQL_DEFINES, r"(?i)\b(?:CREATE|ALTER)\s+(?:PROC|PROCEDURE|TRIGGER|FUNCTION)\b");
pyre!(SQL_BARE, r"(?i)(\A|[;\n])[ \t]*DELETE[ \t]+(?!FROM\b)([\w.\[\]]+)[ \t]*(?=\Z|[;\n])");
pyre!(SQL_BATCH, r"(?i)\n[ \t]*GO[ \t]*(?=\n|\Z)");
pyre!(SQL_MAYBE, r"(?i)\bIF\b(?!\s+(?:NOT\s+)?EXISTS\b)");
pyre!(SQL_ROLLBACK, r"(?i)\bROLLBACK\b");
pyre!(SQL_TRUNCATE, r"(?i)\ATRUNCATE (?:TABLE )?(?:IF EXISTS )?(?:ONLY )?(.+)");
pyre!(SQL_DELETE, r"(?i)DELETE (?:[\w.]+ ){0,3}?FROM (?:ONLY )?([^ ;)]+)(.*)");
pyre!(SQL_AFTER, r"(?i) (?:CASCADE|RESTRICT|WITH|FORCE|PURGE|ON|SYNC|RESTART|CONTINUE)\b.*");
pyre!(SQL_NARROW, r"(?i)\b(?:WHERE|LIMIT|USING|JOIN)\b");
pyre!(SQL_ALWAYS, r"(?i)\bWHERE \(?(?:1 ?= ?1|TRUE|1)\)? ?(?:RETURNING .*)?$");
pyre!(SQL_MOVES, r"(?i)(?:\A|[;\n])\s*(?:\\c(?:onnect)?|USE)\s+([^\s;]+)");
pyre!(SQL_ENDS, r"(?i)\\g\w*|(?:\A|(?<=\n))[ \t]*GO[ \t]*(?=\n|\Z)");
pyre!(SQL_OWN, r"(?:\A|(?<=\n))[ \t]*\\[^\n]*");
pyre!(SQL_ARG, r"(?s)\A(?:-[A-Za-z]*?[ceqQ](.+)|--[\w-]+=(.+))");

fn sql_names(text: &str) -> R<Vec<String>> {
    let text = SQL_AFTER.sub(text, |_| String::new())?;
    Ok(text.split(',').map(|x| x.trim_matches(|c| " \"`[]*".contains(c)).to_string()).collect())
}

/// What the first statement that empties or drops something says, else None.
fn sql_wipe(w: &mut Work, text: &str, safe: bool, undo: bool) -> R<Option<String>> {
    w.take(text.len() * 4)?;
    if !SQL_WORDS.has(text)? {
        return Ok(None);
    }
    let noises: &[&re::Exact] = if text.contains("\\'") { &[&SQL_NOISE, &SQL_NOISE_ESCAPED] } else { &[&SQL_NOISE] };
    for noise in noises {
        let mut held: Vec<String> = Vec::new();
        let plain = noise.sub(text, |m| {
            if m[0].starts_with(['\'', '$']) {
                held.push(m[0].to_string());
                "''".into()
            } else {
                " ".into()
            }
        })?;
        let plain = SQL_MARKS.sub(&plain, |_| " ".into())?;
        if !safe && SQL_BUILT.has(&plain)? && SQL_GONE.has(&held.join("\n"))? {
            return Ok(Some("SQL that builds and runs its own DROP or TRUNCATE".into()));
        }
        let plain = SQL_ENDS.sub(&plain, |_| ";".into())?;
        let plain = SQL_OWN.sub(&plain, |_| ";".into())?;
        let mut found: Vec<String> = Vec::new();
        let mut begun: Option<usize> = None;
        let mut made: Vec<String> = Vec::new();
        for st in plain.split(';') {
            w.take(st.len() * 4)?;
            let st = pyutil::split_ws(st).join(" ");
            let mut st = st.trim_start_matches(['(', ' ']).to_string();
            let up = st.to_uppercase();
            if up.starts_with("BEGIN") || up.starts_with("START TRANSACTION") {
                begun = Some(found.len());
            } else if up.starts_with("COMMIT") || up.starts_with("END") {
                begun = None;
            } else if up.starts_with("ROLLBACK") && !up.contains(" TO ") && undo {
                if let Some(k) = begun.take() {
                    found.truncate(k);
                }
            }
            let analyzed = SQL_ANALYZE.caps(&st)?.and_then(|m| m.get(0).map(|m| m.end()));
            if let Some(k) = analyzed {
                st = st[k..].to_string();
            }
            if up.starts_with("IF ") {
                let from = SQL_IF.caps(&st)?.and_then(|m| m.get(0).map(|m| m.start()));
                if let Some(k) = from {
                    st = st[k..].to_string();
                }
            }
            if let Some(m) = SQL_MADE.caps(&st)? {
                made.push(m[1].to_lowercase());
            }
            // MySQL's shop.orders is a table of the database shop, whichever database the client is in
            let spared = |n: &str| -> R<bool> {
                let other = !undo && n.contains('.');
                Ok(throwaway(n)? || n.starts_with('#') || (!other && (safe || made.contains(&n.to_lowercase()))))
            };
            if let Some(m) = SQL_DROP.caps(&st)? {
                let (kind, names) = (m[1].to_uppercase(), sql_names(&m[2])?);
                w.take(names.len() * (made.len() + 1))?;
                let mut all = true;
                for n in &names {
                    all = all && if kind == "DATABASE" { throwaway(n)? } else { spared(n)? };
                }
                if !all {
                    found.push(format!("`DROP {kind} {}`", cut(&names.join(", "), 80)));
                }
                continue;
            }
            if let Some(m) = SQL_TRUNCATE.caps(&st)? {
                let names = sql_names(&m[1])?;
                w.take(names.len() * (made.len() + 1))?;
                let mut all = true;
                for n in &names {
                    all = all && spared(n)?;
                }
                if !all {
                    found.push(format!("`TRUNCATE {}`", cut(&names.join(", "), 80)));
                }
                continue;
            }
            let first = up.starts_with("DELETE");
            if !first && !up.starts_with("WITH ") {
                continue;
            }
            let Some(m) = SQL_DELETE.caps(&st)? else { continue };
            if first && m.get(0).is_none_or(|m| m.start() > 0) {
                continue;
            }
            let tail = if first { &m[2] } else { m[2].split(')').next().unwrap_or("") };
            let names = sql_names(&m[1])?;
            if (!SQL_NARROW.has(tail)? || SQL_ALWAYS.has(tail)?) && !spared(&names[0])? {
                found.push(format!("`DELETE FROM {}` with no WHERE", cut(&names[0], 80)));
            }
        }
        if let Some(f) = found.into_iter().next() {
            return Ok(Some(f));
        }
    }
    Ok(None)
}

const PG_VALUED: [&str; 22] = [
    "-c", "-d", "-f", "-h", "-p", "-U", "-v", "-o", "-L", "-F", "-R", "-T", "-P", "--command", "--dbname", "--file", "--host",
    "--port", "--username", "--set", "--variable", "--output",
];
const PG_MORE: [&str; 2] = ["--pset", "--maintenance-db"];
const MY_VALUED: [&str; 12] =
    ["-h", "-P", "-u", "-D", "-e", "-S", "--host", "--port", "--user", "--database", "--execute", "--socket"];

fn pg_valued() -> Vec<&'static str> {
    PG_VALUED.iter().chain(&PG_MORE).copied().collect()
}

/// (options that take the next word, the option that names the database, whether ROLLBACK undoes a DROP)
type Client = (Option<Vec<&'static str>>, &'static [&'static str], bool);

fn sql_client_of(name: &str) -> Option<Client> {
    Some(match name {
        "psql" | "pgcli" => (Some(pg_valued()), &["-d", "--dbname"], true),
        "mysql" | "mariadb" | "mycli" => (Some(MY_VALUED.to_vec()), &["-D", "--database"], false),
        "mysqlsh" => (None, &["-D", "--database"], false),
        "sqlcmd" => (None, &["-d", "--database-name"], true),
        "usql" => (None, &[], true),
        "cockroach" => (None, &["-d", "--database"], true),
        "clickhouse-client" | "clickhouse" => (None, &["-d", "--database"], false),
        "cqlsh" => (None, &["-k", "--keyspace"], false),
        _ => return None,
    })
}

/// One batch of sqlcmd, where a statement needs no ; to end the one before.
fn batch(text: &str) -> R<String> {
    let mut text = text.to_string();
    if !SQL_DEFINES.has(&text)? {
        let bare = SQL_BARE.sub(&text, |m| format!("{}DELETE FROM {}", &m[1], &m[2]))?;
        text = SQL_LINE.sub(&bare, |_| "\n;".into())?;
    }
    Ok(if SQL_MAYBE.has(&text)? { SQL_ROLLBACK.sub(&text, |_| " ".into())? } else { text })
}

fn sql_client(w: &mut Work, name: &str, args: &[String], given: Option<&str>, env: &Vars) -> R<Option<Hit>> {
    let Some((valued, named, undo)) = sql_client_of(name) else { return Ok(None) };
    let mut texts: Vec<String> = Vec::new();
    for a in args {
        w.take(a.len())?;
        texts.push(a.clone());
        if let Some(m) = SQL_ARG.caps(a)? {
            texts.push(either(&m).to_string());
        }
    }
    texts.extend(given.filter(|g| !g.is_empty()).map(String::from));
    if name == "sqlcmd" {
        // a statement needs no ; there
        for t in &mut texts {
            w.take(t.len() * 4)?;
            let (mut out, mut from) = (String::new(), 0);
            for m in SQL_BATCH.all(t)? {
                out.push_str(&batch(&t[from..m.start()])?);
                out.push_str(m.as_str());
                from = m.end();
            }
            out.push_str(&batch(&t[from..])?);
            *t = out;
        }
    }
    let mut names = option_values(args, named);
    if let Some(valued) = valued {
        let ops = operands(args, &valued);
        if names.is_empty() {
            names.extend(ops.first().map(|o| o.to_string()));
        } else {
            names.extend(ops.iter().filter(|o| o.contains("://")).map(|o| o.to_string()));
        }
        if names.is_empty() && undo {
            names.extend(env.get("PGDATABASE").filter(|v| !v.is_empty()).cloned());
        }
    }
    let mut names = names.iter().map(|n| database_of(n)).collect::<R<Vec<String>>>()?;
    for t in &texts {
        w.take(t.len())?;
        for m in SQL_MOVES.all_caps(t)? {
            names.push(m[1].trim_matches(['"', '\'', '`']).to_string());
        }
    }
    if undo && texts.iter().any(|t| t.to_lowercase().contains("rollback")) {
        texts = vec![texts.join("\n;\n")];
    }
    let safe = all_throwaway(&names)?;
    for t in &texts {
        if let Some(what) = sql_wipe(w, t, safe, undo)? {
            return wiped(format!("{what}, given to `{name}`,"), "deletes the data");
        }
    }
    Ok(None)
}

// ---- other databases ----
fn has(args: &[String], x: &str) -> bool {
    args.iter().any(|a| a == x)
}

const DROPDB_VALUED: [&str; 7] = ["-h", "-p", "-U", "--host", "--port", "--username", "--maintenance-db"];

fn drop_command(name: &str, args: &[String]) -> R<Option<Hit>> {
    if has(args, "--help") || has(args, "--version") {
        return Ok(None);
    }
    let admin = name != "dropdb";
    let mut ops = operands(args, &if admin { MY_VALUED.to_vec() } else { DROPDB_VALUED.to_vec() });
    if admin {
        let Some(k) = ops.iter().position(|o| *o == "drop") else { return Ok(None) };
        ops = ops[k + 1..].to_vec();
    }
    ops.truncate(1);
    if all_throwaway(&ops)? {
        return Ok(None);
    }
    let drop = if admin { " drop" } else { "" };
    wiped(format!("`{name}{drop} {}`", ops.first().unwrap_or(&"...")), "deletes the whole database")
}

const REDIS_VALUED: [&str; 21] = [
    "-h", "-p", "-s", "-a", "-u", "-r", "-i", "-n", "-d", "-D", "-t", "-X", "--user", "--pass", "--cacert", "--cacertdir", "--cert", "--key",
    "--sni", "--tls-ciphers", "--tls-ciphersuites",
];
pyre!(HERE, r"(?i)\A(?:.*@)?((?:127\.|0\.0\.0\.0)[\d.]*|\[?::1\]?|host\.docker\.internal|[^.:/@$]+)(?:[:/].*)?\Z");

fn says_live(name: &str) -> bool {
    name.to_lowercase().split(|c: char| !(c.is_ascii_lowercase() || c.is_ascii_digit())).any(|p| LIVE.contains(&p.trim_end_matches(|c: char| c.is_ascii_digit())))
}

/// Whether a host is this machine, or a name with no dot, which is a neighbour in Compose, unless it says prod.
fn nearby(host: &str) -> R<bool> {
    if host.starts_with('$') {
        return Ok(false);
    }
    let host = host.split_once("://").map_or(host, |x| x.1);
    Ok(HERE.caps(host)?.is_some_and(|m| !says_live(&m[1])))
}

fn redis(name: &str, args: &[String], given: Option<&str>, env: &Vars) -> R<Option<Hit>> {
    let mut i = 0;
    while i < args.len() && args[i].starts_with('-') {
        i += if REDIS_VALUED.contains(&args[i].as_str()) { 2 } else { 1 };
    }
    let i = i.min(args.len());
    let mut away = env.get(ELSEWHERE).is_some_and(|v| v == "machine");
    for h in option_values(&args[..i], &["-h", "-u"]) {
        away = away || !nearby(&h)?;
    }
    let lines: Vec<Vec<String>> = if i < args.len() {
        vec![args[i..].to_vec()]
    } else {
        given.unwrap_or("").split(['\n', ';']).map(pyutil::split_ws).collect()
    };
    for line in &lines {
        let word = line.first().map_or(String::new(), |x| x.to_lowercase());
        let text = line.join(" ").to_lowercase();
        let eval = word.starts_with("eval");
        if word == "flushall" || (eval && text.contains("flushall")) || (away && (if eval { &text } else { &word }).contains("flushdb")) {
            return Ok(Some(Hit {
                cls: "database-wipe",
                what: format!("`{name} {}` empties the store. It cannot be undone without a backup.", line[0].to_uppercase()),
                instead: format!("look at the keys first (`{name} --scan --pattern '...'`) and delete the ones you mean with DEL.{ASK}"),
            }));
        }
    }
    Ok(None)
}

pyre!(MONGO_DATABASE, r"\.\s*dropDatabase\s*\(");
pyre!(MONGO_DROP, r"\.\s*drop\s*\(");
pyre!(MONGO_DELETE, r"\.\s*(?:deleteMany|remove)\s*\(\s*(?:\{\s*\}\s*)?[,)]");
pyre!(MONGO_COMMAND, r#"[rR]unCommand\s*\(\s*\{\s*['"]?(?:dropDatabase|drop)['"]?\s*:"#);
pyre!(MONGO_NAMES, r#"\b(?:getSiblingDB|getDB)\s*\(\s*['"]([^'"]*)|(?:\A|[;\n])\s*use\s+([\w-]+)"#);
const MONGO_VALUED: [&str; 10] =
    ["--eval", "--host", "--port", "-u", "-p", "--username", "--password", "--authenticationDatabase", "--file", "-f"];

fn mongo(w: &mut Work, name: &str, args: &[String], given: Option<&str>) -> R<Option<Hit>> {
    let mut js = option_values(args, &["--eval"]);
    js.extend(given.filter(|g| !g.is_empty()).map(String::from));
    let js = js.join("\n");
    w.take(js.len() * 6)?;
    let mut names = Vec::new();
    if let Some(n) = operands(args, &MONGO_VALUED).iter().find(|n| !n.ends_with(".js")) {
        names.push(database_of(n)?);
    }
    for m in MONGO_NAMES.all_caps(&js)? {
        let part = |k: usize| m.get(k).map_or("", |m| m.as_str());
        names.push(if part(1).is_empty() { part(2) } else { part(1) }.to_string());
    }
    let safe = all_throwaway(&names)?;
    let gone: [(&re::Exact, &str); 4] =
        [(&MONGO_DATABASE, "dropDatabase()"), (&MONGO_DROP, "drop()"), (&MONGO_DELETE, "deleteMany({})"), (&MONGO_COMMAND, "a drop command")];
    for (rx, what) in gone {
        if rx.has(&js)? && !safe {
            return wiped(format!("`{what}`, given to `{name}`,"), "deletes the data");
        }
    }
    Ok(None)
}

// ---- frameworks and migration tools ----
fn resets(tool: &str) -> &'static [&'static str] {
    match tool {
        "prisma" => &["migrate reset", "db push --force-reset", "db push --accept-data-loss", "db update --confirm"],
        "drizzle-kit" => &["push --force"],
        "artisan" => &["migrate:fresh", "migrate:refresh", "migrate:reset", "db:wipe"],
        "rails" | "rake" => &[
            "db:drop", "db:reset", "db:purge", "db:truncate_all", "db:migrate:reset", "db:seed:replant", "db:schema:load",
            "db:setup", "db:migrate VERSION=0",
        ],
        "supabase" => &["db reset", "stop --no-backup"],
        "manage.py" | "django-admin" | "django" => &["flush", "reset_db", "reset_schema", "migrate * zero"],
        "mix" => &["ecto.drop", "ecto.reset", "ecto.rollback --all", "ash.reset", "ash_postgres.drop"],
        "sequelize" | "sequelize-cli" => &["db:drop", "db:migrate:undo:all"],
        "knex" => &["migrate:rollback --all"],
        "typeorm" | "typeorm-ts-node-commonjs" | "typeorm-ts-node-esm" | "cli.js" => &["schema:drop"],
        "mikro-orm" | "mikro-orm-esm" => &["schema:fresh", "schema:drop --run", "schema:drop -r", "migration:fresh"],
        "console" => &[
            "doctrine:database:drop --force", "doctrine:schema:drop --force", "doctrine:fixtures:load",
            "doctrine:migrations:migrate first",
        ],
        "flyway" => &["clean"],
        "mvn" | "mvnw" => &["flyway:clean", "liquibase:dropall"],
        "gradle" | "gradlew" => &["flywayclean"],
        "liquibase" => &["drop-all", "dropall"],
        "dbmate" => &["drop"],
        "goose" => &["reset", "down-to 0"],
        "migrate" => &["drop -database", "down -all -database"],
        "sqlx" => &["database drop", "database reset"],
        "diesel" => &["database reset", "database drop", "migration revert --all", "migration redo --all"],
        "alembic" => &["downgrade base"],
        "flask" => &["db downgrade base"],
        "atlas" => &["schema clean"],
        "dotnet" => &["ef database drop", "ef database update 0"],
        "dotnet-ef" => &["database drop", "database update 0"],
        "heroku" => &["pg:reset"],
        "wp" => &["db reset", "db drop", "db clean", "site empty"],
        "drush" => &["sql:drop", "sql-drop", "site:install", "site-install", "si"],
        "ace" => &["migration:fresh", "migration:refresh", "migration:reset", "db:wipe", "db:truncate"],
        "payload" => &["migrate:fresh", "migrate:refresh", "migrate:reset"],
        "ddev" => &["delete -O", "delete --omit-snapshot", "stop --remove-data"],
        "lando" => &["destroy"],
        _ => &[],
    }
}
const SEVERAL: [&str; 12] =
    ["rails", "rake", "mix", "mvn", "mvnw", "gradle", "gradlew", "flyway", "goose", "dbmate", "liquibase", "migrate"];
const SHORTENED: [&str; 2] = ["artisan", "console"];
const SAYS_YES: [&str; 3] = ["db push --accept-data-loss", "push --force", "db update --confirm"];
/// Rails: each local database in database.yml, whatever RAILS_ENV says.
const EVERY_ONE: [&str; 2] = ["db:drop:all", "db:purge:all"];
/// Marks among the variables; a real name has no space.
const FROM_FILE: &str = " file";
const IN_CONTAINER: &str = " container";
const ELSEWHERE: &str = " elsewhere";

/// With one of these the tool shows what it would do, or keeps what is there.
fn shows(tool: &str) -> &'static [&'static str] {
    match tool {
        "rails" | "rake" => &["-n", "--dry-run", "-T", "--tasks", "-D", "--describe", "-P", "--prereqs"],
        "artisan" => &["--pretend"],
        "alembic" | "flask" => &["--sql"],
        "atlas" | "dotnet" | "dotnet-ef" => &["--dry-run"],
        "gradle" | "gradlew" => &["--dry-run", "-m"],
        "manage.py" | "django-admin" | "django" => &["--plan", "--fake"],
        "console" => &["--append", "--dry-run"],
        "dbmate" => &["new", "n"],
        "goose" | "migrate" => &["create"],
        _ => &[],
    }
}

/// The variables a tool takes its database from.
fn named_by(tool: &str) -> &'static [&'static str] {
    match tool {
        "prisma" => &["DATABASE_URL", "DIRECT_URL"],
        "drizzle-kit" | "rails" | "rake" | "console" | "sqlx" | "diesel" | "dbmate" => &["DATABASE_URL"],
        "artisan" => &["DB_DATABASE", "DB_URL"],
        "flyway" => &["FLYWAY_URL"],
        "goose" => &["GOOSE_DBSTRING"],
        "ace" => &["DB_DATABASE"],
        "payload" => &["DATABASE_URI", "DATABASE_URL"],
        _ => &[],
    }
}

/// Commands whose words may be SQL.
fn gives_sql(tool: &str) -> &'static [&'static str] {
    match tool {
        "wp" => &["db query"],
        "drush" => &["sql:query", "sql-query", "sqlq"],
        _ => &[],
    }
}

fn test_variables(tool: &str) -> &'static [&'static str] {
    match tool {
        "rails" | "rake" => &["RAILS_ENV", "RACK_ENV"],
        "mix" => &["MIX_ENV"],
        "sequelize" | "sequelize-cli" | "knex" | "ace" => &["NODE_ENV"],
        "console" => &["APP_ENV"],
        _ => &[],
    }
}

fn same_word(tool: &str, word: &str, whole: &str) -> bool {
    let word = word.to_lowercase();
    let word = word.trim_end_matches(',');
    if whole == "*" {
        return true;
    }
    if tool == "rails" || tool == "rake" {
        return word == whole || word.strip_prefix(whole).is_some_and(|r| r.starts_with(':'));
    }
    if tool == "gradle" || tool == "gradlew" {
        return word == whole || word.strip_suffix(whole).is_some_and(|r| r.ends_with(':'));
    }
    if SHORTENED.contains(&tool) && word.contains(':') {
        let (a, b): (Vec<&str>, Vec<&str>) = (word.split(':').collect(), whole.split(':').collect());
        return a.len() == b.len() && a.iter().zip(&b).all(|(x, y)| !x.is_empty() && y.starts_with(x));
    }
    word == whole
}

pyre!(LETTERS, r"\A-[A-Za-z]+\Z");

fn has_flag(tool: &str, args: &[String], flag: &str) -> bool {
    args.iter().any(|a| {
        a == flag
            || ((a.starts_with(&format!("{flag}=")) || a.starts_with(&format!("-{flag}="))) && !a.ends_with("=false"))
            || (SHORTENED.contains(&tool) && (Some(a.as_str()) == flag.get(1..3) || (a.chars().count() > 3 && flag.starts_with(a.as_str()))))
            || (tool == "ddev" && flag.len() == 2 && LETTERS.has(a).unwrap_or(false) && a[1..].contains(&flag[1..]))
    })
}

fn runs(w: &mut Work, tool: &str, args: &[String], spec: &str) -> R<bool> {
    w.take(args.iter().map(|a| a.len() + 4).sum())?;
    let plain = |x: &&str| !x.starts_with('-') && !x.contains('=');
    if !spec.split(' ').filter(|x| !plain(x)).all(|x| has_flag(tool, args, x)) {
        return Ok(false);
    }
    let path: Vec<&str> = spec.split(' ').filter(plain).collect();
    let mut k = 0;
    for (i, a) in args.iter().enumerate() {
        if a.starts_with('-') {
            continue;
        }
        if same_word(tool, a, path[k]) {
            k += 1;
            if k == path.len() {
                return Ok(true);
            }
        } else if shell::assignment(a).is_none() && !(i > 0 && args[i - 1].starts_with('-') && !args[i - 1].contains('=')) {
            if !SEVERAL.contains(&tool) {
                return Ok(false);
            }
            k = 0;
        }
    }
    Ok(false)
}

const ASK: &str = " If the data must go, tell the user what is in it and make a copy. If they agree to this one command, run it on its own with CLAUDE_GUARD_OVERRIDE='<reason>' in front.";

fn framework(w: &mut Work, tool: &str, args: &[String], given: Option<&str>, env: &Vars) -> R<Option<Hit>> {
    if has(args, "--help") || has(args, "-h") || args.first().is_some_and(|a| a == "help") {
        return Ok(None);
    }
    if args.iter().any(|a| shows(tool).contains(&a.as_str())) {
        return Ok(None);
    }
    let kept: Vec<String>;
    let args = if gives_sql(tool).is_empty() {
        args
    } else {
        // drush @prod, wp @staging: which site, not what to do
        kept = args.iter().filter(|a| !a.starts_with('@')).cloned().collect();
        &kept
    };
    let mut what = None;
    for s in resets(tool) {
        if runs(w, tool, args, s)? {
            what = Some(*s);
            break;
        }
    }
    let Some(what) = what else {
        let mut sql = vec![given.unwrap_or("").to_string()];
        let mut words = tool == "heroku";
        for s in gives_sql(tool) {
            words = words || runs(w, tool, args, s)?;
        }
        if words {
            sql.extend(args.iter().cloned());
        }
        for t in &sql {
            if let Some(x) = sql_wipe(w, t, false, true)? {
                return wiped(format!("{x}, given to `{tool}`,"), "deletes the data");
            }
        }
        return Ok(None);
    };
    let mut env = env.clone();
    for (k, v) in args.iter().filter_map(|a| shell::assignment(a)) {
        env.insert(k.into(), v.into());
    }
    let set = |k: &&str| env.get(*k).filter(|v| !v.is_empty()).cloned();
    let mut urls: Vec<String> = named_by(tool).iter().filter_map(set).collect();
    for a in args.iter().filter(|a| a.contains("://") && !(tool == "migrate" && a.contains("file://"))) {
        urls.push(if a.starts_with('-') { a.split_once('=').map_or("", |x| x.1).to_string() } else { a.clone() });
    }
    if tool == "migrate" {
        urls.extend(option_values(args, &["-database", "--database"])); // its file:// is where the migrations are
        urls.extend(args.iter().filter_map(|a| a.strip_prefix("-database=")).map(String::from));
    }
    let mut modes: Vec<String> = test_variables(tool).iter().chain(&[FROM_FILE]).filter_map(set).collect();
    if ["sequelize", "sequelize-cli", "knex", "console"].contains(&tool) {
        modes.extend(option_values(args, &["--env", "-e"]));
    }
    let names = if urls.is_empty() { modes } else { urls.iter().map(|u| database_of(u)).collect::<R<Vec<String>>>()? };
    if !has(args, "--linked") && !args.iter().any(|a| EVERY_ONE.contains(&a.as_str())) && all_throwaway(&names)? {
        return Ok(None);
    }
    if SAYS_YES.contains(&what) {
        return Ok(Some(Hit {
            cls: "database-reset",
            what: format!("`{tool} {what}` says yes in advance to losing every table and column the change drops."),
            instead: format!("run it without that flag and show the user what it says would be lost.{ASK}"),
        }));
    }
    let first = match what {
        "db:schema:load" | "db:setup" => "use `bin/rails db:prepare`: it sets up a new database, and one that is there it only migrates.",
        _ => "if a migration fails, fix that one or write another, and keep the data.",
    };
    let test = match (test_variables(tool).first(), named_by(tool).first()) {
        (Some(k), _) => format!("{k}=test"),
        (None, Some(&"DB_DATABASE")) => "DB_DATABASE=app_test".into(),
        (None, Some(k)) => format!("{k}=postgres://localhost/app_test"),
        (None, None) => String::new(),
    };
    let hint = match (test.is_empty(), env.contains_key(ELSEWHERE)) {
        (true, _) => test,
        (false, false) => format!(" For the test database, say so in the command: `{test} {tool} ...`."),
        (false, true) => format!(
            " For the test database, name it right where `{tool}` runs, inside the container or on the server: `env {test} {tool} ...`. In front of the whole line it does not arrive."
        ),
    };
    Ok(Some(Hit {
        cls: "database-reset",
        what: format!("`{tool} {what}` deletes what is in the database. A local one counts: it may hold the only copy."),
        instead: format!("{first}{ASK}{hint}"),
    }))
}

// ---- Docker ----
const DOCKERS: [&str; 5] = ["docker", "podman", "nerdctl", "docker-compose", "podman-compose"];
const DOCKER_VALUED: [&str; 12] = [
    "-H", "--host", "-c", "--context", "--config", "-l", "--log-level", "--tlscacert", "--tlscert", "--tlskey", "--connection", "--url",
];
const COMPOSE_VALUED: [&str; 10] = [
    "-f", "--file", "-p", "--project-name", "--profile", "--env-file", "--project-directory", "--ansi", "--progress", "--parallel",
];
pyre!(REBUILT, r"(?i)(?:(?:\A|[_.-])(?:node[_-]?modules|pnpm[_-]store|cargo[_-](?:registry|git))|[_.-](?:cache|vendor|build|go[_-]?mod|maven(?:[_-]repo)?|gradle|cargo|npm|yarn|pnpm|pip|bundle|gems))\Z");
pyre!(HOLDS_DATA, r"(?i)\$|postgres|pg|mysql|maria|mongo|sql|(?:^|[_.-])db(?:[_.-]|$)");
pyre!(CLUSTER_V, r"\A-[A-Za-su-z]*v");

fn after_options<'a>(args: &'a [String], valued: &[&str]) -> (&'a [String], &'a [String]) {
    let mut i = 0;
    while i < args.len() && args[i].starts_with('-') {
        i += if valued.contains(&args[i].as_str()) { 2 } else { 1 };
    }
    args.split_at(i.min(args.len()))
}

/// (its options, what follows them) for a Compose command, else None.
fn compose<'a>(name: &str, args: &'a [String]) -> Option<(&'a [String], &'a [String])> {
    if name.ends_with("-compose") {
        return Some(after_options(args, &COMPOSE_VALUED));
    }
    let rest = after_options(args, &DOCKER_VALUED).1;
    rest.first().is_some_and(|a| a == "compose").then(|| after_options(&rest[1..], &COMPOSE_VALUED))
}

/// Whether a Compose command says it acts on a throwaway project.
fn test_project(front: &[String], env: &Vars) -> R<bool> {
    let mut project = option_values(front, &["-p", "--project-name"]);
    if project.is_empty() {
        project.extend(env.get("COMPOSE_PROJECT_NAME").filter(|v| !v.is_empty()).cloned());
    }
    if let Some(p) = project.last() {
        return throwaway(p);
    }
    let last_two = |f: &str| f.rsplitn(3, '/').take(2).collect::<Vec<_>>().into_iter().rev().collect::<Vec<_>>().join("/");
    let folder = option_values(front, &["--project-directory"]).pop().unwrap_or_default();
    let folder = unsaid(&folder)?;
    let parts: Vec<&str> = folder.split('/').filter(|p| !p.is_empty() && *p != ".").collect();
    if let (Some(first), Some(last)) = (parts.first(), parts.last()) {
        // tests/integration, not /home/ci/shop
        let own = ["test", "tests", "e2e"].contains(first) && !folder.starts_with('/') && !parts.contains(&"..");
        if throwaway(last)? || (own && !says_live(&folder)) {
            return Ok(true);
        }
    }
    let mut files = option_values(front, &["-f", "--file"]);
    if files.is_empty() {
        files = env.get("COMPOSE_FILE").map_or("", String::as_str).split(':').filter(|f| !f.is_empty()).map(String::from).collect();
    }
    all_throwaway(&files.iter().map(|f| Ok(last_two(&unsaid(f)?))).collect::<R<Vec<_>>>()?)
}

fn volumes_too(args: &[String]) -> R<bool> {
    for a in args {
        let low = a.to_lowercase();
        let on = a == "--volumes" || (a.starts_with("--volumes=") && low != "--volumes=false" && low != "--volumes=0");
        if on || CLUSTER_V.has(a)? {
            return Ok(true);
        }
    }
    Ok(false)
}

fn docker(name: &str, args: &[String], env: &Vars) -> R<Option<Hit>> {
    if let Some((front, rest)) = compose(name, args) {
        let down = rest.first().is_some_and(|a| a == "down");
        if !down || has(rest, "--help") || has(front, "--dry-run") || has(rest, "--dry-run") || !volumes_too(&rest[1..])? || test_project(front, env)? {
            return Ok(None);
        }
        return gone("`docker compose down -v` also deletes the project's volumes".into(), "run it without -v: the containers go and the data stays.");
    }
    let rest = after_options(args, &DOCKER_VALUED).1;
    let word = |i: usize| rest.get(i).map_or("", String::as_str);
    if has(rest, "--help") || rest.is_empty() {
        return Ok(None);
    }
    match (word(0), word(1)) {
        ("volume", "rm") | ("volume", "remove") => {
            let names: Vec<&str> = rest[2..].iter().map(String::as_str).filter(|a| !a.starts_with('-')).collect();
            let mut spare = !names.is_empty();
            for n in &names {
                spare = spare && (throwaway(n)? || (REBUILT.has(n)? && !HOLDS_DATA.has(n)?));
            }
            if spare {
                return Ok(None);
            }
            let shown = cut(&names.join(" "), 120);
            gone(
                format!("`docker volume rm {}` deletes the volume", if shown.is_empty() { "..." } else { &shown }),
                "leave it in place, or look at what it holds first.",
            )
        }
        ("volume", "prune") => gone(
            "`docker volume prune` deletes every volume no container uses just now, other projects' included".into(),
            "leave the volumes (`docker image prune` and `docker builder prune` free space too), or show the user `docker volume ls` and ask which one can go.",
        ),
        ("system", "prune") if rest.iter().any(|a| a == "--volumes" || (a.starts_with("--volumes=") && !a.ends_with("=false"))) => {
            gone("`docker system prune --volumes` also deletes volumes, other projects' included".into(), "run it without --volumes.")
        }
        ("system", "reset") if name == "podman" => {
            gone("`podman system reset` deletes every container, image and volume".into(), "remove the one thing that is in the way.")
        }
        _ => Ok(None),
    }
}

fn wiped(what: String, does: &str) -> R<Option<Hit>> {
    Ok(Some(Hit {
        cls: "database-wipe",
        what: format!("{what} {does}. It cannot be undone without a backup."),
        instead: format!("read before you delete (SELECT count(*)), and narrow it to the rows or the test database you mean.{ASK}"),
    }))
}

fn gone(what: String, instead: &str) -> R<Option<Hit>> {
    Ok(Some(Hit {
        cls: "docker-volumes",
        what: format!("{what}. A volume is where a database in a container keeps its data."),
        instead: format!("{instead}{ASK}"),
    }))
}

// ---- one command ----
const LAUNCHERS: [&str; 85] = [
    "npx", "bunx", "pnpx", "npm", "pnpm", "yarn", "bun", "node", "deno", "php", "python", "ruby", "bundle", "uv", "uvx", "poetry",
    "pipenv", "pdm", "hatch", "conda", "rye", "pipx", "sail", "ddev", "lando", "kubectl", "oc", "ssh", "autossh", "vagrant", "heroku",
    "flyctl", "fly", "railway", "doppler", "op", "infisical", "chamber", "aws-vault", "direnv", "mise", "asdf", "dotenv", "dotenv-cli",
    "dotenvx", "env-cmd", "turbo", "nx", "su", "runuser", "gosu", "setsid", "watch", "parallel", "script", "find", "arch", "nix",
    "nix-shell", "devbox", "concurrently", "winpty", "gtimeout", "chronic", "ionice", "unbuffer", "noglob", "busybox", "symfony",
    "expect", "tmux", "screen", "flock", "lima", "limactl", "colima", "multipass", "wsl", "cross-env", "rbenv", "pyenv", "volta",
    "corepack", "devcontainer", "kamal",
];
const READERS: [&str; 27] = [
    "grep", "egrep", "fgrep", "rg", "ag", "which", "whereis", "type", "ls", "cat", "head", "tail", "less", "wc", "stat", "file", "man",
    "echo", "sed", "awk", "git", "pytest", "jest", "vitest", "view",
    "readlink", "realpath",
];
const RUN_THIS: [&str; 4] = ["-c", "-C", "--command", "--run"];
const EXECS: [&str; 4] = ["-exec", "-execdir", "-ok", "-okdir"];
const EXEC_VALUED: [&str; 9] = ["-u", "--user", "-e", "--env", "-w", "--workdir", "--index", "--env-file", "--detach-keys"];
const SETS: [&str; 5] = ["export", "readonly", "declare", "typeset", "local"];
const ENV_FILES: [&str; 4] = ["dotenv", "dotenv-cli", "dotenvx", "env-cmd"];
const SAID: [&str; 6] = ["-m", "--message", "--grep", "--title", "--body", "--description"];
const SSH_VALUED: [&str; 20] = [
    "-B", "-b", "-c", "-D", "-E", "-e", "-F", "-I", "-i", "-J", "-L", "-l", "-m", "-O", "-o", "-p", "-Q", "-R", "-S", "-W",
];
const READS_CODE: [&str; 5] = ["node", "deno", "php", "python", "ruby"];
const DROPPERS: [&str; 3] = ["dropdb", "mysqladmin", "mariadb-admin"];
const REDISES: [&str; 3] = ["redis-cli", "valkey-cli", "keydb-cli"];
const MONGOS: [&str; 2] = ["mongosh", "mongo"];
const DEEPEST: usize = 6;

fn launcher(name: &str) -> bool {
    LAUNCHERS.contains(&name)
}

fn tool(name: &str) -> bool {
    !resets(name).is_empty() || DOCKERS.contains(&name) || client(name)
}

/// Launchers that run the command on another machine: a variable set in front of them does not arrive there.
const REMOTE: [&str; 14] = [
    "ssh", "autossh", "kubectl", "oc", "vagrant", "heroku", "flyctl", "fly", "kamal", "lima", "limactl", "colima", "multipass", "devcontainer",
];
/// Tools that run the command in a container of the project, and tools that set the variables themselves.
const BOXED: [&str; 3] = ["sail", "ddev", "lando"];
const SETTERS: [&str; 3] = ["doppler", "railway", "infisical"];
pyre!(WHO, r"\A\$\{?(?:\w+(?:DB|DATABASE)|\w*?(?:NAME|USER|PASSWORD|PASS|PWD|PW|AUTH|PORT|PATH|FILE|DIR))(?::?[-=][^{}]*)?\}?\Z");
pyre!(HOSTED, r"\bhost(?:addr)?=(\S+)");
pyre!(ITSELF, r"(?i)\A(?:localhost|(?:127\.|0\.0\.0\.0)[\d.]*|\[?::1\]?)\Z");
pyre!(SAYS_WHERE, r"(?i)host|ur[il]|dsn|dbname|connection");
pyre!(ADDRESS, r"UR[IL]|DSN|HOST|SERVER|DBSTRING");
pyre!(OF_DATA, r"DATABASE|DATASOURCE|DIRECT|DB|PG|POSTGRES|SQL|MARIA|MONGO|REDIS|JDBC|FLYWAY|CLICKHOUSE|COCKROACH|CASSANDRA|CQLSH");

fn client(name: &str) -> bool {
    sql_client_of(name).is_some() || DROPPERS.contains(&name) || REDISES.contains(&name) || MONGOS.contains(&name)
}

/// Whether an address is that of the test container itself (or one named for tests) or, in a test project, of a neighbour.
fn inside(host: &str, place: &str) -> R<bool> {
    if host.starts_with('/') {
        return Ok(true); // a socket
    }
    if place != "box" {
        return Ok(nearby(host)? && !host.to_lowercase().contains("host.docker.internal"));
    }
    if host.starts_with('$') {
        return Ok(false);
    }
    match HERE.caps(host.split_once("://").map_or(host, |x| x.1))? {
        Some(m) => Ok(ITSELF.has(&m[1])? || throwaway(&m[1])?),
        None => Ok(false),
    }
}

/// Whether a client in a test container or project connects to it or, in a project, to a neighbour.
fn stays_inside(args: &[String], place: &str) -> R<bool> {
    let mut hosts = option_values(args, &["-h", "--host"]);
    for a in args {
        for m in HOSTED.all_caps(a)? {
            hosts.push(m[1].to_string());
        }
    }
    hosts.extend(args.iter().filter(|a| a.contains("://") && !a.chars().any(pyutil::isspace)).cloned());
    for h in &hosts {
        if !inside(h, place)? {
            return Ok(false);
        }
    }
    for a in args {
        let (k, v) = a.split_once('=').unwrap_or((a, ""));
        let v = match k.starts_with("--") {
            false => k,
            true if SAYS_WHERE.has(k)? => v,
            true => "",
        };
        if v.starts_with('$') && (says_live(v) || !WHO.has(v)?) {
            return Ok(false);
        }
    }
    Ok(true)
}

/// Whether a variable set there (docker run -e, env, sh -c 'PGHOST=db ...') is the address of a database that is not one for tests.
fn sent_away(env: &Vars, place: &str) -> R<bool> {
    for (k, v) in env {
        if !v.is_empty() && ADDRESS.has(k)? && OF_DATA.has(k)? && !inside(v, place)? && !throwaway(&database_of(v)?)? {
            return Ok(true);
        }
    }
    Ok(false)
}

/// The shared wrappers, without npx and its likes: here they are launchers.
fn wrappers(name: &str) -> Option<&'static [&'static str]> {
    if matches!(name, "npx" | "bunx" | "pnpx") {
        return None;
    }
    shell::wrappers(name)
}

struct Data {
    w: Work,
    perl_env: bool,
}

impl Data {
    fn judge(&mut self, words: &[String], given: Option<&str>, env: &Vars, depth: usize) -> R<Option<Hit>> {
        self.w.take(words.iter().map(|x| x.len() + 8).sum())?;
        let given = given.filter(|g| !g.is_empty());
        let (name, args) = (base(&words[0]), &words[1..]);
        let name = name.as_str();
        if SHELLS.contains(&name) {
            for j in 0..args.len().saturating_sub(1) {
                if args[j] == "-c" || re::has(&SHELL_C, &args[j])? {
                    return self.scan(&args[j + 1], env, depth + 1, given);
                }
            }
            return match given {
                Some(g) => self.scan(g, env, depth + 1, None),
                None => Ok(None),
            };
        }
        if name == "eval" {
            return self.scan(&args.join(" "), env, depth + 1, given);
        }
        let docks = DOCKERS.contains(&name);
        if let Some(place) = env.get(IN_CONTAINER) {
            let known = !docks && name != "heroku" && if place == "project" { tool(name) } else { client(name) };
            if known && stays_inside(args, place)? && !sent_away(env, place)? {
                return Ok(None);
            }
        }
        if sql_client_of(name).is_some() {
            return sql_client(&mut self.w, name, args, given, env);
        }
        if DROPPERS.contains(&name) {
            return drop_command(name, args);
        }
        if REDISES.contains(&name) {
            return redis(name, args, given, env);
        }
        if MONGOS.contains(&name) {
            return mongo(&mut self.w, name, args, given);
        }
        if docks || name == "sail" {
            let hit = docker(if docks { name } else { "docker-compose" }, args, env)?;
            if hit.is_some() || (docks && !args.iter().any(|a| a == "exec" || a == "run")) {
                return Ok(hit);
            }
        } else if !resets(name).is_empty() {
            let hit = framework(&mut self.w, name, args, given, env)?;
            if hit.is_some() || !launcher(name) {
                return Ok(hit);
            }
        }
        let program = name.trim_end_matches(|c: char| c.is_ascii_digit() || c == '.');
        if !docks && !launcher(program) {
            return Ok(None);
        }
        let mut env = env.clone();
        if ENV_FILES.contains(&name) {
            let files = option_values(args, &["-e", "-f", "--file"]);
            if all_throwaway(&files.iter().map(|f| basename(f)).collect::<Vec<_>>())? {
                env.insert(FROM_FILE.into(), "test".into());
            }
        }
        if docks || REMOTE.contains(&program) {
            let (mut place, mut there) = ("", Vars::new());
            if docks {
                if let Some((front, _)) = compose(name, args) {
                    if test_project(front, &env)? {
                        place = "project";
                    }
                }
                if let (Some(k), "") = (args.iter().position(|a| a == "exec"), place) {
                    // docker exec app_test_db psql ...
                    if all_throwaway(&operands(&args[k + 1..], &EXEC_VALUED).into_iter().take(1).collect::<Vec<_>>())? {
                        place = "box";
                    }
                }
                for k in option_values(args, &["-e", "--env"]) {
                    // docker exec -e RAILS_ENV, --env=RAILS_ENV=test
                    if let Some((k, v)) = shell::assignment(&k) {
                        there.insert(k.into(), v.into());
                    } else if shell::assignment(&format!("{k}=")).is_some() {
                        let v = env.get(&k).cloned().unwrap_or_else(|| format!("${k}"));
                        there.insert(k, v);
                    }
                }
                if let Some(k) = args.iter().position(|a| a == "run") {
                    let files = option_values(&args[k..], &["--env-file", "--env-from-file"]);
                    if all_throwaway(&files.iter().map(|f| basename(f)).collect::<Vec<_>>())? {
                        there.insert(FROM_FILE.into(), "test".into());
                    }
                }
            }
            let machine = !docks || env.get(ELSEWHERE).is_some_and(|v| v == "machine");
            there.insert(ELSEWHERE.into(), if machine { "machine" } else { "container" }.into());
            if !place.is_empty() {
                there.insert(IN_CONTAINER.into(), place.into());
            }
            env = there;
        } else if BOXED.contains(&name) || (SETTERS.contains(&name) && !args.iter().any(|a| a.starts_with("--preserve-env"))) {
            env.retain(|k, _| k == IN_CONTAINER || k == ELSEWHERE);
            env.entry(ELSEWHERE.into()).or_insert_with(|| "container".into());
        }
        let start = match name {
            "find" => args.iter().position(|a| EXECS.contains(&a.as_str())).unwrap_or(args.len()),
            _ => 0,
        };
        let mut reading = false;
        for j in start..args.len() {
            let a = args[j].as_str();
            let before = if j > 0 { args[j - 1].as_str() } else { "" };
            let spaced = a.chars().any(pyutil::isspace);
            let t = if spaced { String::new() } else { base(a) };
            let t = t.as_str();
            let mut hit = None;
            if READERS.contains(&a) && (!before.starts_with('-') || before == "--" || EXECS.contains(&before)) {
                reading = true;
            } else if reading && !RUN_THIS.contains(&before) {
                continue;
            } else if ENV_FILES.contains(&t) || REMOTE.contains(&t) || BOXED.contains(&t) || SETTERS.contains(&t) {
                return self.judge(&args[j..], given, &env, depth);
            } else if tool(t) || SHELLS.contains(&t) {
                hit = self.judge(&args[j..], given, &env, depth)?;
            } else if let (Some((k, v)), false) = (shell::assignment(a), spaced) {
                env.insert(k.into(), v.into());
            } else if spaced && !READS_CODE.contains(&program) && !SAID.contains(&before) {
                hit = self.scan(a, &env, depth + 1, given)?;
            }
            if hit.is_some() {
                return Ok(hit);
            }
        }
        if let (Some(g), "ssh" | "autossh" | "su" | "runuser") = (given, program) {
            let mut valued = SSH_VALUED.to_vec();
            valued.push("-w");
            if operands(args, &valued).iter().filter(|o| **o != "-").count() < 2 {
                return self.scan(g, &env, depth + 1, None);
            }
        }
        Ok(None)
    }

    /// given: what the whole text reads on standard input. A name for tests that is set in brackets, in a chain (A && DB=app_test) or
    /// in a block (if, a loop, a function) counts there and not after it: now and held keep the values from before.
    fn scan(&mut self, cmd: &str, env: &Vars, depth: usize, given: Option<&str>) -> R<Option<Hit>> {
        if depth > DEEPEST {
            return Ok(None);
        }
        let mut s = Scope { env: env.clone(), ..Scope::default() };
        let mut before: Option<String> = None;
        let mut outside: Vec<Scope> = Vec::new();
        for seg in segments(&mut self.w, cmd)? {
            self.w.take(s.now.len() + s.held.len() + 1)?;
            while outside.len() > seg.low {
                // the brackets are closed: nothing set in them is left
                s = outside.pop().unwrap_or_default();
            }
            let joined = seg.joined.as_str();
            let mut fresh = joined.is_empty() || joined == "&";
            if fresh || joined.contains("||") {
                if fresh {
                    s.either.clear();
                } else {
                    s.either.extend(s.now.iter().map(|m| m.name.clone())); // A && DB=ci || DB=app_test: one of the two is set
                }
                for m in std::mem::take(&mut s.now) {
                    s.put_back(m);
                }
                s.asked = s.asked && !fresh;
                s.again = false;
            }
            while outside.len() < seg.level {
                // a script of its own begins
                self.w.take((s.env.len() + s.known.len() + s.held.len()) * 16 + 16)?;
                let own = Scope { env: s.env.clone(), known: s.known.clone(), held: s.held.clone(), deep: s.deep, ..Scope::default() };
                outside.push(std::mem::replace(&mut s, own));
                fresh = true;
            }
            let closes = CLOSES.contains(&seg.words[0].as_str());
            if closes || matches!(seg.words[0].as_str(), "else" | "elif") {
                while s.held.last().is_some_and(|m| m.deep >= s.deep) {
                    if let Some(m) = s.held.pop() {
                        s.put_back(m);
                    }
                }
            }
            s.deep = (s.deep + opened(&seg.words)).saturating_sub(usize::from(closes));
            s.again = s.again || seg.words.iter().find(|x| !shell::keyword(x)).is_some_and(|x| matches!(x.as_str(), "[" | "[[" | "test"));
            s.asked = s.asked || s.again;
            for text in &seg.runs {
                // $(...) and the like run first
                let text = filled(text, &s.known)?;
                let hit = self.scan(&text, &s.env, depth + 1, given)?;
                if hit.is_some() {
                    return Ok(hit);
                }
            }
            let Scope { env, known, deep, asked, again, now, held, either } = &mut s;
            let words = seg.words.iter().map(|x| filled(x, known)).collect::<R<Vec<String>>>()?;
            self.w.take(words.iter().map(|x| x.len() + 1).sum())?;
            let text = match (&seg.given, seg.piped) {
                (Some(g), _) => Some(filled(g, known)?),
                (None, true) => before.take(),
                (None, false) => given.map(String::from),
            };
            self.w.take(text.as_ref().map_or(0, String::len))?;
            before = None;
            if only_asks(&words) {
                continue;
            }
            let (own, words) = match shell::unwrap(&mut self.w, &words, wrappers, self.perl_env) {
                Err(Fail::Unsure) => continue,
                r => r?,
            };
            let mut own: Vars = own.into_iter().collect();
            if words.first().is_some_and(|x| x == "unset") {
                for x in &words[1..] {
                    env.remove(x);
                    known.remove(x);
                }
                continue;
            }
            self.w.take((env.len() + own.len()) * 16)?;
            let sets = words.first().is_some_and(|x| SETS.contains(&x.as_str()));
            if sets {
                own.extend(words[1..].iter().filter_map(|x| shell::assignment(x)).map(|(k, v)| (k.to_string(), v.to_string())));
                own.extend(words[1..].iter().filter_map(|x| known.get(x).map(|v| (x.clone(), v.clone()))));
            }
            if words.is_empty() || sets {
                let exported = words.first().is_some_and(|x| x == "export");
                for (k, v) in own {
                    let sure = fresh || (either.contains(&k) && !*again);
                    let was = known.get(&k).or_else(|| env.get(&k));
                    if (sure && *deep == 0) || !throwaway(&database_of(&v)?)? {
                        now.retain(|m| m.name != k);
                        held.retain(|m| m.name != k); // a real name set under a condition may be the one that is left
                    } else if !now.iter().chain(held.iter()).any(|m| m.name == k) && (*deep > 0 || *asked || was.is_some()) {
                        let real = match was {
                            Some(x) => !throwaway(&database_of(x)?)?,
                            None => true,
                        };
                        if real {
                            let mark = Mark { name: k.clone(), known: known.get(&k).cloned(), env: env.get(&k).cloned(), deep: *deep };
                            if sure { &mut *held } else { &mut *now }.push(mark);
                        }
                    }
                    if exported || env.contains_key(&k) {
                        env.insert(k.clone(), v.clone());
                    }
                    known.insert(k, v);
                }
                continue;
            }
            let mut with = env.clone();
            with.extend(own);
            let hit = self.judge(&words, text.as_deref(), &with, depth)?;
            if hit.is_some() {
                return Ok(hit);
            }
            before = printed(&words, text)?;
        }
        Ok(None)
    }
}

const OPENS: [&str; 7] = ["if", "while", "until", "for", "case", "select", "{"];
const CLOSES: [&str; 4] = ["fi", "done", "esac", "}"];

/// What a variable was before a value that holds only for now.
#[derive(Clone, Default)]
struct Mark {
    name: String,
    known: Option<String>,
    env: Option<String>,
    deep: usize,
}

/// What a script knows at one point. deep: blocks that are open; asked: a [ stands before this in its chain; again: also since
/// the last ||.
#[derive(Default)]
struct Scope {
    env: Vars,
    known: Vars,
    deep: usize,
    asked: bool,
    again: bool,
    now: Vec<Mark>,
    held: Vec<Mark>,
    either: HashSet<String>,
}

impl Scope {
    fn put_back(&mut self, m: Mark) {
        for (vars, value) in [(&mut self.known, m.known), (&mut self.env, m.env)] {
            match value {
                Some(v) => vars.insert(m.name.clone(), v),
                None => vars.remove(&m.name),
            };
        }
    }
}

/// How many blocks a simple command opens: `if {` two, `function f {` one.
fn opened(words: &[String]) -> usize {
    let mut n = 0;
    for x in words {
        n += usize::from(OPENS.contains(&x.as_str()));
        if !shell::keyword(x) {
            break;
        }
    }
    n + usize::from(words[0] == "function" && words.iter().take(3).any(|x| x == "{"))
}

pyre!(ASKS, r"\A-p?[vV]\Z");

/// command -v dropdb: a question whether it is there.
fn only_asks(words: &[String]) -> bool {
    let i = words.iter().take_while(|x| shell::keyword(x) || shell::assignment(x).is_some()).count();
    words.get(i).is_some_and(|x| x == "command") && words.get(i + 1).is_some_and(|x| ASKS.has(x).unwrap_or(false))
}

pyre!(ECHO_OPTIONS, r"\A(?:-[neE]+ )+");

/// What a command before a pipe prints, as far as its text says.
fn printed(words: &[String], given: Option<String>) -> R<Option<String>> {
    let name = base(&words[0]);
    Ok(match name.as_str() {
        "echo" => Some(ECHO_OPTIONS.sub(&words[1..].join(" "), |_| String::new())?.replace("\\n", "\n")),
        "printf" => Some(words[1..].join("\n;\n").replace("\\n", "\n")),
        n if sql_client_of(n).is_some() => Some(format!("\\gexec {}", words[1..].join(" "))),
        _ => given,
    })
}

pub fn find(cmd: &str, perl_env: bool) -> R<Option<Hit>> {
    Data { w: Work::default(), perl_env }.scan(cmd, &Vars::new(), 0, None)
}
