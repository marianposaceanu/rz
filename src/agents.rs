use std::{
    collections::{BTreeMap, BTreeSet, HashMap, HashSet},
    fs,
    path::{Path, PathBuf},
    sync::LazyLock,
    time::{SystemTime, UNIX_EPOCH},
};

use anyhow::Result;
use regex::Regex;
use serde::Deserialize;

use crate::{
    command,
    model::{Agent, AgentSession, CaptureRow, SessionKey, Snapshot},
    pi,
};

static PROCESS_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^\s*(\d+)\s+(\d+)\s+(\S+)\s+(.+)$").expect("valid process regex")
});
static UUID_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
        .expect("valid UUID regex")
});
static CODEX_RESUME_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(r"(?i)\bresume\s+({})", UUID_PATTERN.as_str()))
        .expect("valid Codex resume regex")
});
static CODEX_CD_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"(?:^|\s)(?:-C|--cd)(?:=|\s+)("[^"]+"|'[^']+'|\S+)"#)
        .expect("valid Codex cd regex")
});
static AMP_THREAD_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(r"(?i)T-{}", UUID_PATTERN.as_str())).expect("valid Amp thread regex")
});
static SHELL_PROMPT_PATTERN: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^[^\s@]+@[^\s:]+:").expect("valid shell prompt regex"));
static CODEX_ROLLOUT_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(
        r"\s(/.*rollout-[^ ]+-({})\.jsonl)\s*$",
        UUID_PATTERN.as_str()
    ))
    .expect("valid Codex rollout regex")
});

#[derive(Debug, Clone)]
struct Process {
    pid: u32,
    ppid: u32,
    tty: String,
    command: String,
}

const CODEX_START_TOLERANCE_SECONDS: i64 = 10;

pub fn running_sessions(
    home: &Path,
    warning_ttys: Option<&HashSet<String>>,
) -> Result<(Vec<AgentSession>, Vec<String>)> {
    let output = command::run("ps", &["-axwwo", "pid=,ppid=,tty=,command="])?;
    let processes = parse_processes(&output);
    let codex_threads = codex_assignments(home, &processes, process_cwd);
    let mut pi_sessions = HashMap::new();
    let mut warnings = Vec::new();
    let agent_dir = pi::config_dir(home);
    for process in ghostty_attached(&processes)
        .into_iter()
        .filter(|process| executable_named(&process.command, "pi"))
    {
        match process_started_at(process.pid)
            .and_then(|started_at| pi::session_for_process(&agent_dir, process.pid, started_at))
        {
            Some(session) => {
                pi_sessions.insert(process.pid, session);
            }
            None if warning_ttys.is_none_or(|ttys| ttys.contains(&process.tty)) => {
                let action = if agent_dir.join("extensions/rz-session-tracker.ts").is_file() {
                    "Run /reload in Pi, then save again. Ephemeral sessions cannot resume."
                } else {
                    "Run rz --install-pi-extension, then /reload in Pi and save again."
                };
                warnings.push(format!("Pi on {} was not saved. {action}", process.tty));
            }
            None => {}
        }
    }
    let mut sessions = discover_sessions(
        &output,
        |pid| {
            pi_sessions
                .get(&pid)
                .map(|session| session.cwd.clone())
                .or_else(|| process_cwd(pid))
        },
        |pid, agent, command, _| match agent {
            Agent::Codex => CODEX_RESUME_PATTERN
                .captures(command)
                .and_then(|captures| captures.get(1))
                .map(|id| id.as_str().to_owned())
                .or_else(|| codex_threads.get(&pid).map(|thread| thread.id.clone()))
                .or_else(|| newest_open_codex_session(pid)),
            Agent::Amp => AMP_THREAD_PATTERN
                .find(command)
                .map(|id| id.as_str().to_owned())
                .or_else(|| open_amp_thread(pid)),
            Agent::Claude => claude_session_for_process(home, pid),
            Agent::Pi => pi_sessions
                .get(&pid)
                .map(|session| session.session_id.clone()),
        },
    );
    // A thread resumed from another directory is attached by that directory's name in the terminal
    // title, not by the shell's directory, so the session carries the thread's directory.
    for session in &mut sessions {
        if let Some(directory) = codex_threads
            .get(&session.pid)
            .and_then(|thread| thread.directory.clone())
        {
            session.cwd = directory;
        }
        if let Some(tracked) = pi_sessions.get(&session.pid) {
            session.session_file = Some(tracked.session_file.clone());
        }
    }
    warnings.extend(missing_codex_warnings(&processes, &sessions, warning_ttys));
    Ok((sessions, warnings))
}

fn missing_codex_warnings(
    processes: &[Process],
    sessions: &[AgentSession],
    warning_ttys: Option<&HashSet<String>>,
) -> Vec<String> {
    let saved_ttys = sessions
        .iter()
        .filter(|session| session.agent == Agent::Codex)
        .map(|session| session.tty.as_str())
        .collect::<HashSet<_>>();
    ghostty_attached(processes)
        .into_iter()
        .filter(|process| codex_process(&process.command))
        .filter(|process| !saved_ttys.contains(process.tty.as_str()))
        .filter(|process| warning_ttys.is_none_or(|ttys| ttys.contains(&process.tty)))
        .map(|process| process.tty.as_str())
        .collect::<BTreeSet<_>>()
        .into_iter()
        .map(|tty| {
            format!(
                "Codex on {tty} was not saved: no active conversation could be identified. Finish startup prompts or resume a conversation, then save again."
            )
        })
        .collect()
}

fn discover_sessions(
    ps_output: &str,
    mut cwd_for_pid: impl FnMut(u32) -> Option<PathBuf>,
    mut id_for_process: impl FnMut(u32, Agent, &str, &Path) -> Option<String>,
) -> Vec<AgentSession> {
    let processes = parse_processes(ps_output);
    ghostty_attached(&processes)
        .into_iter()
        .filter_map(|process| {
            let agent = if codex_process(&process.command) {
                Agent::Codex
            } else if amp_process(&process.command) {
                Agent::Amp
            } else if claude_process(&process.command) {
                Agent::Claude
            } else if executable_named(&process.command, "pi") {
                Agent::Pi
            } else {
                return None;
            };
            let cwd = cwd_for_pid(process.pid)?;
            let session_id = id_for_process(process.pid, agent, &process.command, &cwd)?;
            Some(AgentSession {
                agent,
                pid: process.pid,
                tty: process.tty.clone(),
                cwd,
                session_id,
                command: process.command.clone(),
                session_file: None,
            })
        })
        .collect()
}

/// Interactive processes that live in a Ghostty terminal: they have a tty and, when Ghostty is
/// running, descend from it.
fn ghostty_attached(processes: &[Process]) -> Vec<&Process> {
    let by_pid = processes
        .iter()
        .map(|process| (process.pid, process))
        .collect::<HashMap<_, _>>();
    let ghostty_pids = processes
        .iter()
        .filter(|process| ghostty_process(&process.command))
        .map(|process| process.pid)
        .collect::<HashSet<_>>();
    processes
        .iter()
        .filter(|process| {
            process.tty != "??"
                && (ghostty_pids.is_empty() || descends_from(process, &ghostty_pids, &by_pid))
        })
        .collect()
}

fn parse_processes(output: &str) -> Vec<Process> {
    output
        .lines()
        .filter_map(|line| {
            let captures = PROCESS_PATTERN.captures(line)?;
            Some(Process {
                pid: captures[1].parse().ok()?,
                ppid: captures[2].parse().ok()?,
                tty: captures[3].to_owned(),
                command: captures[4].to_owned(),
            })
        })
        .collect()
}

fn codex_process(command: &str) -> bool {
    executable_named(command, "codex")
        && !matches!(
            command.split_whitespace().nth(1),
            Some("exec" | "e" | "app-server" | "mcp-server" | "debug" | "login" | "logout")
        )
}

fn amp_process(command: &str) -> bool {
    executable_named(command, "amp")
}

fn claude_process(command: &str) -> bool {
    executable_named(command, "claude")
}

fn executable_named(command: &str, name: &str) -> bool {
    command
        .split_whitespace()
        .next()
        .and_then(|program| Path::new(program).file_name())
        .is_some_and(|program| program == name)
}

fn ghostty_process(command: &str) -> bool {
    command.contains("/Ghostty.app/Contents/MacOS/ghostty")
}

fn descends_from(
    process: &Process,
    ancestors: &HashSet<u32>,
    processes: &HashMap<u32, &Process>,
) -> bool {
    let mut seen = HashSet::new();
    let mut parent = process.ppid;
    while parent > 0 && seen.insert(parent) {
        if ancestors.contains(&parent) {
            return true;
        }
        let Some(process) = processes.get(&parent) else {
            return false;
        };
        parent = process.ppid;
    }
    false
}

fn process_cwd(pid: u32) -> Option<PathBuf> {
    let output = command::try_run(
        "lsof",
        &["-nP", "-a", "-p", &pid.to_string(), "-d", "cwd", "-Fn"],
    )?;
    output.lines().find_map(|line| {
        line.strip_prefix("n/")
            .map(|path| PathBuf::from(format!("/{path}")))
    })
}

fn newest_open_codex_session(pid: u32) -> Option<String> {
    let output = command::try_run("lsof", &["-nP", "-p", &pid.to_string()])?;
    output
        .lines()
        .filter_map(|line| {
            let captures = CODEX_ROLLOUT_PATTERN.captures(line)?;
            let path = PathBuf::from(captures.get(1)?.as_str());
            let modified = fs::metadata(&path).ok()?.modified().ok()?;
            let id = captures.get(2)?.as_str().to_owned();
            Some((modified, id))
        })
        .max_by_key(|(modified, _)| *modified)
        .map(|(_, id)| id)
}

fn open_amp_thread(pid: u32) -> Option<String> {
    let output = command::try_run("lsof", &["-nP", "-p", &pid.to_string(), "-Fn"])?;
    amp_thread_from_lsof(&output)
}

fn amp_thread_from_lsof(output: &str) -> Option<String> {
    let ids = output
        .lines()
        .filter(|line| {
            line.contains("/.cache/amp/logs/threads/") && line.trim_end().ends_with(".log")
        })
        .filter_map(|line| {
            AMP_THREAD_PATTERN
                .find(line)
                .map(|id| id.as_str().to_owned())
        })
        .collect::<BTreeSet<_>>();
    (ids.len() == 1).then(|| ids.into_iter().next()).flatten()
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ClaudeSessionFile {
    pid: u32,
    session_id: String,
    #[serde(default)]
    kind: String,
    #[serde(default)]
    entrypoint: String,
}

fn claude_session_for_process(home: &Path, pid: u32) -> Option<String> {
    let path = home.join(".claude/sessions").join(format!("{pid}.json"));
    let session =
        serde_json::from_str::<ClaudeSessionFile>(&fs::read_to_string(path).ok()?).ok()?;
    let interactive_cli = session.pid == pid
        && session.kind == "interactive"
        && session.entrypoint == "cli"
        && UUID_PATTERN
            .find(&session.session_id)
            .is_some_and(|matched| matched.as_str() == session.session_id);
    interactive_cli.then_some(session.session_id)
}

#[derive(Debug, Deserialize)]
struct CodexThread {
    id: String,
    #[serde(default)]
    cwd: String,
    #[serde(default)]
    created_at: Option<i64>,
    #[serde(default)]
    updated_at: Option<i64>,
    #[serde(default)]
    originator: Option<String>,
    #[serde(default)]
    source: Option<String>,
    /// Modification time of a writer lock currently open by Codex.
    /// A daemon may retain locks briefly after the TUI disconnects.
    #[serde(skip)]
    writer_lock_at: Option<i64>,
}

impl CodexThread {
    fn cwd(&self) -> &Path {
        Path::new(&self.cwd)
    }

    /// A thread a person drives in a terminal: not a subagent spawned by another thread (its
    /// `source` is a JSON object), not a `codex exec` run, and started by the TUI.
    fn interactive(&self) -> bool {
        let source = self.source.as_deref().unwrap_or("");
        !source.starts_with('{')
            && source != "exec"
            && self
                .originator
                .as_deref()
                .is_none_or(|originator| originator.is_empty() || originator == "codex-tui")
    }

    fn updated_since(&self, moment: i64) -> bool {
        self.updated_at
            .is_some_and(|updated_at| updated_at >= moment)
    }

    fn eligible_since(&self, moment: i64) -> bool {
        self.updated_since(moment)
            || self.writer_lock_at.is_some_and(|lock_at| {
                lock_at >= moment.saturating_sub(CODEX_START_TOLERANCE_SECONDS)
            })
    }
}

/// The thread a running Codex TUI was matched with; `directory` is set when the match crossed
/// directories and the thread's own directory must be used to find its terminal.
#[derive(Debug, Clone, PartialEq, Eq)]
struct CodexMatch {
    id: String,
    directory: Option<PathBuf>,
}

/// A running Codex TUI whose thread id is not on its command line.
#[derive(Debug, Clone)]
struct CodexProcess {
    pid: u32,
    cwd: PathBuf,
    started_at: i64,
}

/// Which thread each running Codex TUI is driving, decided for all of them at once so that two
/// sessions in the same directory cannot claim the same thread.
fn codex_assignments(
    home: &Path,
    processes: &[Process],
    mut cwd_for_pid: impl FnMut(u32) -> Option<PathBuf>,
) -> HashMap<u32, CodexMatch> {
    let attached = ghostty_attached(processes)
        .into_iter()
        .filter(|process| codex_process(&process.command))
        .collect::<Vec<_>>();
    // A thread named on a command line belongs to that process and to nobody else.
    let reserved = attached
        .iter()
        .filter_map(|process| CODEX_RESUME_PATTERN.captures(&process.command))
        .filter_map(|captures| captures.get(1).map(|id| id.as_str().to_lowercase()))
        .collect::<HashSet<_>>();
    let codex = attached
        .into_iter()
        .filter(|process| !CODEX_RESUME_PATTERN.is_match(&process.command))
        .filter_map(|process| {
            let shell_cwd = cwd_for_pid(process.pid)?;
            let cwd = codex_cd_argument(&process.command)
                .map(|dir| shell_cwd.join(dir))
                .unwrap_or(shell_cwd);
            Some(CodexProcess {
                pid: process.pid,
                cwd,
                started_at: process_started_at(process.pid)?,
            })
        })
        .collect::<Vec<_>>();
    let Some(earliest) = codex.iter().map(|process| process.started_at).min() else {
        return HashMap::new();
    };
    let live_locks = open_codex_writer_locks(home);
    match load_codex_threads(home, earliest - CODEX_START_TOLERANCE_SECONDS, &live_locks) {
        Some(mut threads) => {
            threads.retain(|thread| !reserved.contains(&thread.id.to_lowercase()));
            assign_codex_threads(&codex, &threads)
        }
        None => HashMap::new(),
    }
}

/// `-C dir` or `--cd dir` on the command line moves the thread's directory away from the shell's.
fn codex_cd_argument(command: &str) -> Option<PathBuf> {
    let raw = CODEX_CD_PATTERN.captures(command)?.get(1)?.as_str();
    let dir = raw.trim_matches(|c| c == '"' || c == '\'');
    (!dir.is_empty()).then(|| PathBuf::from(dir))
}

/// The shared Codex app server may own a conversation without the terminal
/// process holding its rollout file open. Only consider locks open by Codex,
/// not old lock files that happen to exist after a crash.
fn open_codex_writer_locks(home: &Path) -> BTreeMap<String, i64> {
    let Ok(directory) = home.join(".codex/thread-writer-locks").canonicalize() else {
        return BTreeMap::new();
    };
    // lsof can return status 1 when a directory contains files nobody
    // has open, even while stdout contains valid records for other files.
    // Read those records rather than discarding the entire result.
    let Ok(output) = std::process::Command::new("lsof")
        .args(["-nP", "-a", "-c", "codex", "-Fn", "+d"])
        .arg(&directory)
        .output()
    else {
        return BTreeMap::new();
    };
    codex_writer_ids_from_lsof(&String::from_utf8_lossy(&output.stdout), &directory)
        .into_iter()
        .filter_map(|id| {
            let modified = fs::metadata(directory.join(format!("{id}.lock")))
                .ok()?
                .modified()
                .ok()?
                .duration_since(UNIX_EPOCH)
                .ok()?;
            Some((id, i64::try_from(modified.as_secs()).ok()?))
        })
        .collect()
}

fn codex_writer_ids_from_lsof(output: &str, directory: &Path) -> BTreeSet<String> {
    output
        .lines()
        .filter_map(|line| {
            let path = Path::new(line.strip_prefix('n')?);
            if path.parent() != Some(directory) {
                return None;
            }
            let id = path.file_name()?.to_str()?.strip_suffix(".lock")?;
            UUID_PATTERN
                .find(id)
                .filter(|matched| matched.as_str() == id)
                .map(|matched| matched.as_str().to_owned())
        })
        .collect()
}

fn load_codex_threads(
    home: &Path,
    updated_since: i64,
    live_locks: &BTreeMap<String, i64>,
) -> Option<Vec<CodexThread>> {
    let database = codex_state_database(home)?;
    // A resumed, idle conversation may not have changed its updated_at timestamp
    // since before this TUI process started. Include threads with open writer locks.
    let live_filter = if live_locks.is_empty() {
        String::new()
    } else {
        // Lock file names are checked against the UUID pattern above.
        let ids = live_locks
            .keys()
            .map(|id| format!("'{id}'"))
            .collect::<Vec<_>>()
            .join(",");
        format!(" OR id IN ({ids})")
    };
    let query = format!(
        "SELECT id, cwd, created_at, updated_at, originator, source FROM threads WHERE archived = 0 AND (updated_at >= {updated_since}{live_filter})"
    );
    let database = database.to_string_lossy();
    let output = command::try_run(
        "/usr/bin/sqlite3",
        &[
            "-readonly",
            "-json",
            "-cmd",
            ".timeout 1500",
            database.as_ref(),
            query.as_str(),
        ],
    )?;
    let mut threads = parse_codex_threads(&output)?;
    for thread in &mut threads {
        thread.writer_lock_at = live_locks.get(&thread.id).copied();
    }
    Some(threads)
}

fn codex_state_database(home: &Path) -> Option<PathBuf> {
    fs::read_dir(home.join(".codex"))
        .ok()?
        .flatten()
        .filter_map(|entry| {
            let path = entry.path();
            let version = path
                .file_name()?
                .to_str()?
                .strip_prefix("state_")?
                .strip_suffix(".sqlite")?
                .parse::<u32>()
                .ok()?;
            Some((version, path))
        })
        .max_by_key(|(version, _)| *version)
        .map(|(_, path)| path)
}

fn parse_codex_threads(output: &str) -> Option<Vec<CodexThread>> {
    let output = output.trim();
    if output.is_empty() {
        return Some(Vec::new());
    }
    serde_json::from_str(output).ok()
}

/// Three passes, each only over threads nobody has claimed yet:
/// 1. a thread created within a few seconds of the process, in its directory: a fresh session;
/// 2. per directory, the processes in start order take the most recently updated threads there in
///    creation order: resumed sessions sharing a directory;
/// 3. a process still without a thread takes the most recently updated thread anywhere that has
///    been touched since the process started: a session resumed from another directory.
fn assign_codex_threads(
    processes: &[CodexProcess],
    threads: &[CodexThread],
) -> HashMap<u32, CodexMatch> {
    let mut processes = processes.to_vec();
    processes.sort_by_key(|process| (process.started_at, process.pid));
    let interactive = threads
        .iter()
        .filter(|thread| thread.interactive())
        .collect::<Vec<_>>();
    let mut claims = Claims::default();

    for process in &processes {
        // A thread created at startup can already have been replaced by
        // /resume. Do not prefer that stale thread over a live one.
        let has_live_thread = interactive.iter().any(|thread| {
            claims.is_free(thread)
                && thread.cwd() == process.cwd
                && thread.writer_lock_at.is_some()
                && thread.eligible_since(process.started_at)
        });
        let fresh = interactive
            .iter()
            .filter(|thread| {
                claims.is_free(thread)
                    && thread.cwd() == process.cwd
                    && (!has_live_thread || thread.writer_lock_at.is_some())
                    && thread.created_at.is_some_and(|created_at| {
                        (created_at - process.started_at).abs() <= CODEX_START_TOLERANCE_SECONDS
                    })
            })
            .collect::<Vec<_>>();
        if let [thread] = fresh.as_slice() {
            claims.claim(process.pid, thread, false);
        }
    }

    let mut by_directory = BTreeMap::<&Path, Vec<&CodexProcess>>::new();
    for process in processes.iter().filter(|process| !claims.has(process.pid)) {
        by_directory
            .entry(process.cwd.as_path())
            .or_default()
            .push(process);
    }
    for (directory, group) in by_directory {
        let earliest = group[0].started_at;
        let mut candidates = interactive
            .iter()
            .filter(|thread| {
                claims.is_free(thread)
                    && thread.cwd() == directory
                    && thread.eligible_since(earliest)
            })
            .copied()
            .collect::<Vec<_>>();
        candidates.sort_by_key(|thread| {
            std::cmp::Reverse((thread.writer_lock_at.is_some(), thread.updated_at))
        });
        candidates.truncate(group.len());
        candidates.sort_by_key(|thread| thread.created_at);
        for (process, thread) in group.iter().zip(candidates) {
            claims.claim(process.pid, thread, false);
        }
    }

    let leftovers = processes
        .iter()
        .filter(|process| !claims.has(process.pid))
        .collect::<Vec<_>>();
    for process in leftovers {
        let newest = interactive
            .iter()
            .filter(|thread| claims.is_free(thread) && thread.updated_since(process.started_at))
            .max_by_key(|thread| (thread.writer_lock_at.is_some(), thread.updated_at))
            .copied();
        if let Some(thread) = newest {
            claims.claim(process.pid, thread, true);
        }
    }
    claims.assigned
}

/// Which process took which thread, and which threads are still free.
#[derive(Default)]
struct Claims<'a> {
    claimed: HashSet<&'a str>,
    assigned: HashMap<u32, CodexMatch>,
}

impl<'a> Claims<'a> {
    fn is_free(&self, thread: &CodexThread) -> bool {
        !self.claimed.contains(thread.id.as_str())
    }

    fn has(&self, pid: u32) -> bool {
        self.assigned.contains_key(&pid)
    }

    fn claim(&mut self, pid: u32, thread: &'a CodexThread, crossed_directories: bool) {
        if self.claimed.insert(thread.id.as_str()) {
            let directory = crossed_directories.then(|| thread.cwd().to_path_buf());
            self.assigned.insert(
                pid,
                CodexMatch {
                    id: thread.id.clone(),
                    directory,
                },
            );
        }
    }
}

fn process_started_at(pid: u32) -> Option<i64> {
    let output = command::try_run("ps", &["-o", "etime=", "-p", &pid.to_string()])?;
    let elapsed = parse_elapsed_seconds(output.trim())?;
    let now = SystemTime::now().duration_since(UNIX_EPOCH).ok()?.as_secs();
    Some(i64::try_from(now).ok()? - elapsed)
}

fn parse_elapsed_seconds(value: &str) -> Option<i64> {
    let (days, clock) = match value.split_once('-') {
        Some((days, clock)) => (days.parse::<i64>().ok()?, clock),
        None => (0, value),
    };
    let parts = clock
        .split(':')
        .map(|part| part.parse::<i64>().ok())
        .collect::<Option<Vec<_>>>()?;
    let (hours, minutes, seconds) = match parts.as_slice() {
        [minutes, seconds] => (0, *minutes, *seconds),
        [hours, minutes, seconds] => (*hours, *minutes, *seconds),
        _ => return None,
    };
    Some(((days * 24 + hours) * 60 + minutes) * 60 + seconds)
}

pub fn assign_sessions(
    rows: &[CaptureRow],
    sessions: &[AgentSession],
    snapshots_dir: &Path,
    warn_for_all_sessions: bool,
) -> (HashMap<String, AgentSession>, Vec<String>) {
    let mut assignments = HashMap::new();
    let mut remaining = sessions.to_vec();

    for (row, tty) in rows
        .iter()
        .filter_map(|row| row_tty(row).map(|tty| (row, tty)))
    {
        let candidates = remaining
            .iter()
            .filter(|session| {
                session.tty == tty
                    && (session.agent == Agent::Pi
                        || (session.agent == Agent::Codex
                            && (row.working_directory == session.cwd
                                || title_names_directory(&row.terminal_name, &session.cwd)
                                || (row.working_directory.as_os_str().is_empty()
                                    && title_matches_cwd(
                                        &row.terminal_name,
                                        &session.cwd,
                                        session.agent,
                                    )))))
            })
            .collect::<Vec<_>>();
        if let [session] = candidates.as_slice() {
            let session = (*session).clone();
            assignments.insert(row.terminal_id.clone(), session.clone());
            remove_session(&mut remaining, &session.key());
        }
    }

    let mut ordered = remaining
        .iter()
        .filter(|session| session.agent != Agent::Pi)
        .cloned()
        .collect::<Vec<_>>();
    ordered.sort_by_key(|session| (session.agent, tty_number(&session.tty)));
    for session in ordered {
        let candidate = rows.iter().find(|row| {
            !assignments.contains_key(&row.terminal_id)
                && codex_tty_compatible(row, &session)
                && row.working_directory == session.cwd
                && agent_title(&row.terminal_name, &session.cwd, session.agent)
        });
        if let Some(row) = candidate {
            assignments.insert(row.terminal_id.clone(), session.clone());
            remove_session(&mut remaining, &session.key());
        }
    }

    let directories = remaining
        .iter()
        .filter(|session| session.agent != Agent::Pi)
        .map(|session| session.cwd.clone())
        .collect::<BTreeSet<_>>();
    for cwd in directories {
        let mut cwd_sessions = remaining
            .iter()
            .filter(|session| session.cwd == cwd && session.agent != Agent::Pi)
            .cloned()
            .collect::<Vec<_>>();
        if cwd_sessions
            .iter()
            .map(|session| session.agent)
            .collect::<HashSet<_>>()
            .len()
            > 1
        {
            continue;
        }
        cwd_sessions.sort_by_key(|session| tty_number(&session.tty));
        let matching_codex = cwd_sessions
            .first()
            .is_some_and(|session| session.agent == Agent::Codex);
        let candidates = rows
            .iter()
            .filter(|row| {
                !assignments.contains_key(&row.terminal_id)
                    // Codex panes with a known matching TTY were already
                    // handled above. Never assign a different Codex to them.
                    && (!matching_codex || row_tty(row).is_none())
                    && row.working_directory == cwd
                    && !shell_title(&row.terminal_name)
            })
            .collect::<Vec<_>>();
        for (session, row) in cwd_sessions.into_iter().zip(candidates) {
            assignments.insert(row.terminal_id.clone(), session.clone());
            remove_session(&mut remaining, &session.key());
        }
    }

    let groups = remaining
        .iter()
        .filter(|session| session.agent != Agent::Pi)
        .map(|session| (session.agent, session.cwd.clone()))
        .collect::<BTreeSet<_>>();
    for (agent, cwd) in groups {
        let grouped = remaining
            .iter()
            .filter(|session| session.agent == agent && session.cwd == cwd)
            .cloned()
            .collect::<Vec<_>>();
        if grouped.len() != 1 {
            continue;
        }
        let candidates = rows
            .iter()
            .filter(|row| {
                !assignments.contains_key(&row.terminal_id)
                    && codex_tty_compatible(row, &grouped[0])
                    && if row.working_directory.as_os_str().is_empty() {
                        title_matches_cwd(&row.terminal_name, &cwd, agent)
                    } else {
                        title_names_directory(&row.terminal_name, &cwd)
                    }
            })
            .collect::<Vec<_>>();
        if candidates.len() == 1 {
            let session = &grouped[0];
            assignments.insert(candidates[0].terminal_id.clone(), session.clone());
            remove_session(&mut remaining, &session.key());
        }
    }

    let historical_names = historical_terminal_names(&remaining, snapshots_dir);
    for session in remaining.clone() {
        if session.agent == Agent::Pi {
            continue;
        }
        let Some(previous_name) = historical_names.get(&session.key()) else {
            continue;
        };
        let candidates = rows
            .iter()
            .filter(|row| {
                !assignments.contains_key(&row.terminal_id)
                    && codex_tty_compatible(row, &session)
                    && row.working_directory.as_os_str().is_empty()
                    && stable_title(&row.terminal_name) == stable_title(previous_name)
            })
            .collect::<Vec<_>>();
        if candidates.len() == 1 {
            assignments.insert(candidates[0].terminal_id.clone(), session.clone());
            remove_session(&mut remaining, &session.key());
        }
    }

    let mut warnings = Vec::new();
    for session in &remaining {
        let available = rows
            .iter()
            .filter(|row| !assignments.contains_key(&row.terminal_id))
            .collect::<Vec<_>>();
        let title_candidates = available
            .iter()
            .filter(|row| {
                row.working_directory.as_os_str().is_empty()
                    && codex_tty_compatible(row, session)
                    && title_matches_cwd(&row.terminal_name, &session.cwd, session.agent)
            })
            .collect::<Vec<_>>();
        let tty_matches = rows
            .iter()
            .any(|row| row_tty(row) == Some(session.tty.as_str()));
        if !warn_for_all_sessions && title_candidates.is_empty() && !tty_matches {
            continue;
        }
        let exact_cwd_exists = available
            .iter()
            .any(|row| row.working_directory == session.cwd);
        let ambiguous_agents = remaining.iter().any(|other| {
            other.key() != session.key() && other.cwd == session.cwd && other.agent != session.agent
        });
        let reason = if session.agent == Agent::Pi {
            "Ghostty did not expose a unique matching TTY; Pi requires Ghostty terminal TTY support"
        } else if session.agent == Agent::Codex
            && !tty_matches
            && rows.iter().any(|row| row_tty(row).is_some())
        {
            "Ghostty exposed no terminal with the matching TTY"
        } else if ambiguous_agents && exact_cwd_exists {
            "multiple agent types share this directory and terminal titles do not identify them"
        } else if title_candidates.len() > 1 {
            "multiple blank-directory Ghostty terminals have matching project titles"
        } else {
            "Ghostty exposed no terminal with that directory, a unique matching project title, or a unique prior session title"
        };
        warnings.push(format!(
            "{} {} {} on {} in {} was not matched: {reason}; it will not auto-resume",
            session.agent.label(),
            session.agent.unit(),
            session.session_id,
            session.tty,
            session.cwd.display()
        ));
    }

    (assignments, warnings)
}

/// Directory/title fallback is for Ghostty versions without a terminal TTY.
/// A known but different TTY belongs to a different terminal.
fn codex_tty_compatible(row: &CaptureRow, session: &AgentSession) -> bool {
    session.agent != Agent::Codex || row_tty(row).is_none_or(|tty| tty == session.tty)
}

fn row_tty(row: &CaptureRow) -> Option<&str> {
    let tty = row.tty.trim_start_matches("/dev/");
    (!matches!(tty, "" | "??" | "missing value")).then_some(tty)
}

fn remove_session(sessions: &mut Vec<AgentSession>, key: &SessionKey) {
    sessions.retain(|session| session.key() != *key);
}

fn historical_terminal_names(
    sessions: &[AgentSession],
    snapshots_dir: &Path,
) -> HashMap<SessionKey, String> {
    let mut wanted = sessions
        .iter()
        .map(AgentSession::key)
        .collect::<HashSet<_>>();
    let mut names = HashMap::new();
    if wanted.is_empty() {
        return names;
    }
    let Ok(entries) = fs::read_dir(snapshots_dir) else {
        return names;
    };
    let mut paths = entries
        .flatten()
        .map(|entry| entry.path().join("state.json"))
        .filter(|path| path.is_file())
        .collect::<Vec<_>>();
    paths.sort_by_key(|path| {
        fs::metadata(path)
            .and_then(|metadata| metadata.modified())
            .ok()
    });
    paths.reverse();
    for path in paths {
        let Ok(content) = fs::read_to_string(path) else {
            continue;
        };
        let Ok(snapshot) = serde_json::from_str::<Snapshot>(&content) else {
            continue;
        };
        for terminal in snapshot.terminals() {
            let Some(session) = terminal.session() else {
                continue;
            };
            let key = session.key();
            if wanted.contains(&key) && !terminal.name.is_empty() {
                names.insert(key.clone(), terminal.name.clone());
                wanted.remove(&key);
            }
        }
        if wanted.is_empty() {
            break;
        }
    }
    names
}

/// The terminal title is exactly the directory's name, as Codex sets it for the thread it runs.
fn title_names_directory(title: &str, cwd: &Path) -> bool {
    cwd.file_name()
        .and_then(|name| name.to_str())
        .is_some_and(|basename| title.trim() == basename)
}

fn title_matches_cwd(title: &str, cwd: &Path, agent: Agent) -> bool {
    let basename = cwd
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or_default();
    let title = title.trim();
    let starts_with_braille = title
        .chars()
        .next()
        .is_some_and(|character| ('\u{2800}'..='\u{28ff}').contains(&character));
    title == basename
        || title.ends_with(&format!("| {basename}"))
        || (starts_with_braille && title.ends_with(&format!(" {basename}")))
        || (agent == Agent::Codex
            && title.to_ascii_lowercase().contains("codex")
            && title.contains(basename))
        || (agent == Agent::Amp && amp_title(title) && title.contains(basename))
        || (title.contains("Action Required") && title.contains(basename))
}

fn agent_title(title: &str, cwd: &Path, agent: Agent) -> bool {
    if agent == Agent::Amp {
        return amp_title(title);
    }
    if agent == Agent::Claude {
        return claude_title(title);
    }
    let basename = cwd
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or_default();
    let starts_with_braille = title
        .chars()
        .next()
        .is_some_and(|character| ('\u{2800}'..='\u{28ff}').contains(&character));
    title.contains("Action Required")
        || title.to_ascii_lowercase().contains("codex")
        || title == basename
        || title.ends_with(&format!("| {basename}"))
        || (starts_with_braille && !amp_title(title))
}

fn amp_title(title: &str) -> bool {
    let normalized = title.trim().to_ascii_lowercase();
    normalized == "amp" || normalized.contains(" - amp - ") || normalized.ends_with(" - amp")
}

fn claude_title(title: &str) -> bool {
    let title = title.trim();
    let normalized = title.to_ascii_lowercase();
    normalized == "claude"
        || normalized.starts_with("claude ")
        || normalized.contains(" - claude")
        || title.starts_with("✳ ")
        || title.starts_with("◑ ")
}

fn shell_title(title: &str) -> bool {
    let normalized = title.trim();
    normalized.starts_with('~')
        || normalized.starts_with('/')
        || normalized.starts_with("…/")
        || SHELL_PROMPT_PATTERN.is_match(normalized)
}

fn stable_title(title: &str) -> &str {
    let title = title.trim();
    match title.chars().next() {
        Some(character) if ('\u{2800}'..='\u{28ff}').contains(&character) => {
            title[character.len_utf8()..].trim_start()
        }
        _ => title,
    }
}

fn tty_number(tty: &str) -> u32 {
    let digits = tty
        .chars()
        .rev()
        .take_while(char::is_ascii_digit)
        .collect::<String>()
        .chars()
        .rev()
        .collect::<String>();
    digits.parse().unwrap_or(1_000_000)
}

#[cfg(test)]
mod tests {
    use tempfile::TempDir;

    use super::*;

    const AMP_ID: &str = "T-01a023e2-3f9d-7705-98ed-4ea63108e87e";
    const CLAUDE_ID: &str = "b1fa0daa-ce10-446e-9648-e838f1b192b2";
    const CODEX_ID: &str = "019f7eb7-dc72-75b3-b042-91599cdd90ac";

    fn session(agent: Agent, tty: &str, cwd: &str, id: &str) -> AgentSession {
        AgentSession {
            agent,
            pid: 300,
            tty: tty.into(),
            cwd: cwd.into(),
            session_id: id.into(),
            command: agent.to_string(),
            session_file: None,
        }
    }

    fn row(id: &str, title: &str, cwd: &str) -> CaptureRow {
        CaptureRow {
            window_index: 1,
            window_id: "window".into(),
            window_name: "Work".into(),
            window_x: None,
            window_y: None,
            window_width: None,
            window_height: None,
            tab_index: 1,
            tab_id: "tab".into(),
            tab_name: "Project".into(),
            tab_selected: true,
            terminal_index: 1,
            terminal_id: id.into(),
            tty: String::new(),
            frame: None,
            terminal_name: title.into(),
            terminal_focused: true,
            working_directory: cwd.into(),
            scrollback_path: None,
            scrollback_file: None,
            agent_session: None,
        }
    }

    #[test]
    fn extracts_exactly_one_amp_thread_from_lsof() {
        let output = format!(
            "p19089\nn/opt/homebrew/bin/amp\nn/Users/me/.cache/amp/logs/threads/{AMP_ID}.log\n"
        );
        assert_eq!(amp_thread_from_lsof(&output).as_deref(), Some(AMP_ID));
        let ambiguous = format!(
            "{output}n/Users/me/.cache/amp/logs/threads/T-01a0263b-7c89-7367-9e24-c78e3c0daedc.log\n"
        );
        assert_eq!(amp_thread_from_lsof(&ambiguous), None);
    }

    #[test]
    fn reads_only_interactive_cli_claude_sessions() {
        let temp = TempDir::new().unwrap();
        let sessions = temp.path().join(".claude/sessions");
        fs::create_dir_all(&sessions).unwrap();
        for (file, pid, kind, entrypoint) in [
            (300, 300, "interactive", "cli"),
            (301, 301, "bg", "cli"),
            (302, 302, "interactive", "sdk"),
            (303, 999, "interactive", "cli"),
        ] {
            let content = format!(
                r#"{{"pid":{pid},"sessionId":"{CLAUDE_ID}","kind":"{kind}","entrypoint":"{entrypoint}"}}"#
            );
            fs::write(sessions.join(format!("{file}.json")), content).unwrap();
        }
        let ids = (300..=304)
            .map(|pid| claude_session_for_process(temp.path(), pid))
            .collect::<Vec<_>>();
        assert_eq!(ids, vec![Some(CLAUDE_ID.into()), None, None, None, None]);
    }

    fn thread(id: &str, cwd: &str, created_at: i64, updated_at: i64, source: &str) -> CodexThread {
        CodexThread {
            id: id.into(),
            cwd: cwd.into(),
            created_at: Some(created_at),
            updated_at: Some(updated_at),
            originator: Some("codex-tui".into()),
            source: Some(source.into()),
            writer_lock_at: None,
        }
    }

    fn process(pid: u32, cwd: &str, started_at: i64) -> CodexProcess {
        CodexProcess {
            pid,
            cwd: cwd.into(),
            started_at,
        }
    }

    #[test]
    fn parses_codex_threads_from_query_output() {
        let rows = format!(
            r#"[{{"id":"{CODEX_ID}","cwd":"/Users/me/project","created_at":1001,"updated_at":5000,"originator":"codex-tui","source":"cli"}},
                {{"id":"sub","cwd":"/Users/me/project","created_at":100,"updated_at":5000,"originator":null,"source":"{{\"subagent\":{{}}}}"}}]"#
        );
        let threads = parse_codex_threads(&rows).unwrap();
        assert_eq!(threads.len(), 2);
        assert!(threads[0].interactive());
        assert!(!threads[1].interactive());
        assert!(parse_codex_threads(" \n").unwrap().is_empty());
        assert!(parse_codex_threads("Error: unable to open database").is_none());
        assert_eq!(
            parse_elapsed_seconds("03-07:25:55"),
            Some(3 * 86_400 + 7 * 3_600 + 25 * 60 + 55)
        );
    }

    #[test]
    fn only_accepts_thread_writer_lock_uuids_from_lsof() {
        let dir = "/Users/me/.codex/thread-writer-locks";
        let output = format!(
            "p300\nf4\nn{dir}/{CODEX_ID}.lock\nf5\nn{dir}/{CODEX_ID}.lock\n\
             n{dir}/.coordination.lock\nn{dir}/not-a-uuid.lock\n\
             n{dir}/{CODEX_ID}.jsonl\nn/tmp/other/{CLAUDE_ID}.lock\n\
             n{dir}/nested/{CLAUDE_ID}.lock"
        );
        assert_eq!(
            codex_writer_ids_from_lsof(&output, Path::new(dir)),
            BTreeSet::from([CODEX_ID.to_owned()])
        );
    }

    #[test]
    fn loads_idle_threads_with_open_writer_locks_from_the_state_database() {
        let temp = TempDir::new().unwrap();
        let dir = temp.path().join(".codex");
        fs::create_dir_all(&dir).unwrap();
        let database = dir.join("state_5.sqlite");
        let archived = "01a0263b-7c89-7367-9e24-c78e3c0daedc";
        let sql = format!(
            "CREATE TABLE threads (id TEXT, cwd TEXT, created_at INTEGER, updated_at INTEGER, \
             originator TEXT, source TEXT, archived INTEGER); \
             INSERT INTO threads VALUES \
             ('{CODEX_ID}', '/p', 100, 500, 'codex-tui', 'vscode', 0), \
             ('recent', '/p', 100, 2000, 'codex-tui', 'cli', 0), \
             ('stale', '/p', 100, 500, 'codex-tui', 'cli', 0), \
             ('{archived}', '/p', 100, 500, 'codex-tui', 'cli', 1);"
        );
        command::run("/usr/bin/sqlite3", &[database.to_str().unwrap(), &sql]).unwrap();
        let locks = BTreeMap::from([(CODEX_ID.to_owned(), 1005), (archived.to_owned(), 1005)]);
        let threads = load_codex_threads(temp.path(), 1000, &locks).unwrap();
        assert_eq!(threads.len(), 2);
        let idle = threads.iter().find(|thread| thread.id == CODEX_ID).unwrap();
        assert_eq!(idle.writer_lock_at, Some(1005));
        let recent = threads.iter().find(|thread| thread.id == "recent").unwrap();
        assert_eq!(recent.writer_lock_at, None);
    }

    #[test]
    fn prefers_the_currently_resumed_thread_to_the_stale_startup_thread() {
        let mut resumed = thread("resumed", "/p", 100, 500, "vscode");
        resumed.writer_lock_at = Some(1_500);
        let threads = [
            thread("stale-startup", "/p", 1_002, 1_400, "vscode"),
            resumed,
        ];
        let assigned = assign_codex_threads(&[process(1, "/p", 1_000)], &threads);
        assert_eq!(assigned.get(&1).map(|m| m.id.as_str()), Some("resumed"));
    }

    #[test]
    fn pairs_idle_resumed_and_live_fresh_threads_in_one_directory() {
        let mut resumed = thread("resumed", "/p", 100, 500, "vscode");
        resumed.writer_lock_at = Some(1_500);
        let mut fresh = thread("fresh", "/p", 2_002, 2_100, "vscode");
        fresh.writer_lock_at = Some(2_002);
        let threads = [
            thread("stale-startup", "/p", 1_002, 1_400, "vscode"),
            resumed,
            fresh,
        ];
        let processes = [process(1, "/p", 1_000), process(2, "/p", 2_000)];
        let assigned = assign_codex_threads(&processes, &threads);
        assert_eq!(assigned.get(&1).map(|m| m.id.as_str()), Some("resumed"));
        assert_eq!(assigned.get(&2).map(|m| m.id.as_str()), Some("fresh"));
    }

    #[test]
    fn does_not_resume_a_stale_daemon_lock_from_before_the_process_started() {
        let mut stale = thread("stale", "/p", 100, 500, "cli");
        stale.writer_lock_at = Some(600);
        let assigned = assign_codex_threads(&[process(1, "/p", 1_000)], &[stale]);
        assert!(assigned.is_empty());
    }

    #[test]
    fn assigns_fresh_sessions_by_start_time() {
        let threads = vec![
            thread("fresh", "/p", 1_003, 1_003, "cli"),
            thread("older", "/p", 100, 9_000, "cli"),
        ];
        let assigned = assign_codex_threads(&[process(1, "/p", 1_000)], &threads);
        assert_eq!(assigned.get(&1).map(|m| m.id.as_str()), Some("fresh"));
        assert_eq!(assigned.get(&1).and_then(|m| m.directory.clone()), None);
    }

    #[test]
    fn pairs_resumed_sessions_in_one_directory_in_start_order() {
        let threads = vec![
            thread("first", "/p", 900, 9_000, "vscode"),
            thread("second", "/p", 4_500, 9_500, "vscode"),
            thread("subagent", "/p", 4_600, 9_999, r#"{"subagent":{}}"#),
            thread("exec", "/p", 4_700, 9_999, "exec"),
            thread("stale", "/p", 50, 500, "cli"),
        ];
        let processes = [process(2, "/p", 5_000), process(1, "/p", 1_000)];
        let assigned = assign_codex_threads(&processes, &threads);
        assert_eq!(assigned.get(&1).map(|m| m.id.as_str()), Some("first"));
        assert_eq!(assigned.get(&2).map(|m| m.id.as_str()), Some("second"));
    }

    #[test]
    fn leftover_takes_the_newest_thread_touched_since_it_started() {
        let threads = vec![
            thread("elsewhere", "/elsewhere", 2_000, 8_000, "vscode"),
            thread("newer", "/x", 2_500, 8_500, "cli"),
            thread("before-start", "/y", 100, 2_500, "cli"),
        ];
        let processes = [process(3, "/home", 3_000), process(4, "/none", 9_999)];
        let assigned = assign_codex_threads(&processes, &threads);
        assert_eq!(
            assigned.get(&3),
            Some(&CodexMatch {
                id: "newer".into(),
                directory: Some("/x".into())
            })
        );
        assert_eq!(assigned.get(&4), None);
    }

    #[test]
    fn two_processes_never_share_a_thread() {
        let threads = vec![thread("only", "/p", 100, 9_000, "cli")];
        let processes = [process(1, "/p", 1_000), process(2, "/p", 2_000)];
        let assigned = assign_codex_threads(&processes, &threads);
        assert_eq!(assigned.len(), 1);
        assert_eq!(assigned.get(&1).map(|m| m.id.as_str()), Some("only"));
    }

    #[test]
    fn a_thread_named_on_a_command_line_is_not_offered_to_other_processes() {
        // Only the leftover pass could hand a reserved thread to the second process; the database
        // is absent in tests, so exercise the reservation through the same filter the assignment uses.
        let threads = vec![
            thread("named", "/p", 100, 9_500, "cli"),
            thread("other", "/p", 200, 9_000, "cli"),
        ];
        let reserved = HashSet::from(["named".to_owned()]);
        let offered = threads
            .into_iter()
            .filter(|thread| !reserved.contains(&thread.id.to_lowercase()))
            .collect::<Vec<_>>();
        let assigned = assign_codex_threads(&[process(7, "/home", 1_000)], &offered);
        assert_eq!(assigned.get(&7).map(|m| m.id.as_str()), Some("other"));
    }

    #[test]
    fn a_session_resumed_from_elsewhere_attaches_only_to_a_terminal_titled_with_its_directory() {
        let snapshots = TempDir::new().unwrap();
        let scraper = session(Agent::Codex, "ttys000", "/Users/me/work/scraper", CODEX_ID);
        let rows = vec![
            row("home-shell", "marian", "/Users/me"),
            row("scraper-tab", "scraper", "/Users/me"),
        ];
        let (assigned, _) = assign_sessions(
            &rows,
            std::slice::from_ref(&scraper),
            snapshots.path(),
            false,
        );
        assert_eq!(
            assigned.get("scraper-tab").map(|s| s.session_id.as_str()),
            Some(CODEX_ID)
        );
        assert!(!assigned.contains_key("home-shell"));

        let fresh_but_misattributed =
            session(Agent::Codex, "ttys001", "/Users/me/work/fws-cms", "wrong");
        let rows = vec![row("home-shell", "marian", "/Users/me")];
        let (assigned, _) =
            assign_sessions(&rows, &[fresh_but_misattributed], snapshots.path(), false);
        assert!(assigned.is_empty());
    }

    #[test]
    fn reads_the_cd_argument() {
        assert_eq!(
            codex_cd_argument("codex -C /tmp/x"),
            Some(PathBuf::from("/tmp/x"))
        );
        assert_eq!(
            codex_cd_argument("codex --cd=/y/z resume"),
            Some(PathBuf::from("/y/z"))
        );
        assert_eq!(
            codex_cd_argument(r#"codex --cd "/a b""#),
            Some(PathBuf::from("/a b"))
        );
        assert_eq!(codex_cd_argument("codex resume"), None);
    }

    #[test]
    fn matches_pi_sessions_by_tty_even_with_identical_titles_and_directories() {
        let temp = TempDir::new().unwrap();
        let mut first = row("first", "π - project", "/tmp/project");
        first.tty = "/dev/ttys002".into();
        let mut second = row("second", "π - project", "/tmp/project");
        second.tty = "/dev/ttys001".into();
        let sessions = [
            session(Agent::Pi, "ttys001", "/tmp/project", "one"),
            session(Agent::Pi, "ttys002", "/tmp/project", "two"),
        ];
        let (assigned, warnings) = assign_sessions(&[first, second], &sessions, temp.path(), true);
        assert!(warnings.is_empty());
        assert_eq!(assigned["first"].session_id, "two");
        assert_eq!(assigned["second"].session_id, "one");

        let rows = [row("unknown-tty", "π - project", "/tmp/project")];
        let (assigned, warnings) = assign_sessions(&rows, &sessions, temp.path(), true);
        assert!(assigned.is_empty());
        assert_eq!(warnings.len(), 2);
        assert!(warnings[0].contains("TTY"));
    }

    #[test]
    fn matches_codex_sessions_by_tty_instead_of_tab_order() {
        let temp = TempDir::new().unwrap();
        let mut first = row("first", "project", "/tmp/project");
        first.tty = "/dev/ttys002".into();
        let mut second = row("second", "project", "/tmp/project");
        second.tty = "/dev/ttys001".into();
        let sessions = [
            session(Agent::Codex, "ttys001", "/tmp/project", "one"),
            session(Agent::Codex, "ttys002", "/tmp/project", "two"),
        ];
        let (assigned, warnings) = assign_sessions(&[first, second], &sessions, temp.path(), true);
        assert!(warnings.is_empty());
        assert_eq!(assigned["first"].session_id, "two");
        assert_eq!(assigned["second"].session_id, "one");
    }

    #[test]
    fn does_not_attach_codex_from_another_window_to_a_pane_with_a_different_tty() {
        let temp = TempDir::new().unwrap();
        let mut pane = row("other", "project", "/tmp/project");
        pane.tty = "/dev/ttys002".into();
        let sessions = [session(Agent::Codex, "ttys001", "/tmp/project", CODEX_ID)];
        let (assigned, warnings) = assign_sessions(&[pane], &sessions, temp.path(), false);
        assert!(assigned.is_empty());
        assert!(warnings.is_empty());
    }

    #[test]
    fn still_requires_directory_evidence_for_a_cross_directory_codex_match() {
        let temp = TempDir::new().unwrap();
        let mut pane = row("pane", "other", "/tmp/other");
        pane.tty = "/dev/ttys001".into();
        let sessions = [session(Agent::Codex, "ttys001", "/tmp/project", CODEX_ID)];
        let (assigned, warnings) =
            assign_sessions(std::slice::from_ref(&pane), &sessions, temp.path(), true);
        assert!(assigned.is_empty());
        assert_eq!(warnings.len(), 1);
        pane.terminal_name = "project".into();
        let (assigned, warnings) = assign_sessions(&[pane], &sessions, temp.path(), true);
        assert_eq!(assigned["pane"].session_id, CODEX_ID);
        assert!(warnings.is_empty());
    }

    #[test]
    fn discovers_interactive_pi_but_not_rpc_or_background_pi() {
        let ps = "100 1 ?? /Applications/Ghostty.app/Contents/MacOS/ghostty\n\
                  200 100 ttys001 /bin/zsh -l\n\
                  300 200 ttys001 pi\n\
                  400 200 ttys002 pi-rpc\n\
                  500 200 ?? pi\n\
                  600 1 ttys003 pi";
        let sessions = discover_sessions(
            ps,
            |_| Some("/tmp/project".into()),
            |_, _, _, _| Some("pi-session".into()),
        );
        assert_eq!(sessions.len(), 1);
        assert_eq!(sessions[0].pid, 300);
    }

    #[test]
    fn discovery_only_inspects_supported_ghostty_agents() {
        let ps = " 100 1 ?? /Applications/Ghostty.app/Contents/MacOS/ghostty\n\
                  200 100 ttys016 /bin/zsh -l\n\
                  300 200 ttys016 amp\n\
                  310 300 ?? /opt/homebrew/Cellar/ampcode/0.0.1/bin/amp run /tmp/plugin-runtime.ts\n\
                  350 200 ttys017 claude\n\
                  360 350 ?? claude bg-pty-host --bg-pty-host /tmp/spare.pty.sock\n\
                  400 200 ttys016 /usr/bin/sleep 60\n\
                  600 1 ?? /Users/me/.local/bin/claude daemon run\n\
                  700 200 ttys018 /opt/homebrew/lib/node_modules/@openai/codex/vendor/bin/codex\n\
                  800 1 ?? /Users/me/.codex/packages/app-server-daemon/bin/codex app-server daemon";
        let mut inspected = Vec::new();
        let sessions = discover_sessions(
            ps,
            |pid| {
                inspected.push(pid);
                Some("/Users/me/project".into())
            },
            |_, agent, _, _| {
                Some(match agent {
                    Agent::Amp => AMP_ID.into(),
                    Agent::Claude => CLAUDE_ID.into(),
                    Agent::Codex => CODEX_ID.into(),
                    Agent::Pi => "pi-session".into(),
                })
            },
        );
        assert_eq!(inspected, vec![300, 350, 700]);
        assert_eq!(
            sessions
                .iter()
                .map(|session| session.agent)
                .collect::<Vec<_>>(),
            vec![Agent::Amp, Agent::Claude, Agent::Codex]
        );
    }

    #[test]
    fn detects_native_codex_with_restore_flags_and_ignores_noninteractive_helpers() {
        let command = format!(
            "/opt/homebrew/bin/codex -c check_for_update_on_startup=false resume {CODEX_ID}"
        );
        assert!(codex_process(&command));
        assert!(CODEX_RESUME_PATTERN.is_match(&command));
        assert!(codex_process("codex"));
        assert!(!codex_process("node /opt/homebrew/bin/codex"));
        assert!(!codex_process("/opt/homebrew/bin/codex-code-mode-host"));
        assert!(!codex_process("/opt/homebrew/bin/codex app-server"));
        assert!(!codex_process("/opt/homebrew/bin/codex exec"));
    }

    #[test]
    fn warns_for_visible_codex_processes_when_no_session_was_found() {
        let processes = parse_processes(
            "100 1 ?? /Applications/Ghostty.app/Contents/MacOS/ghostty\n\
             200 100 ttys001 /bin/zsh -l\n\
             300 200 ttys001 /opt/homebrew/bin/codex\n\
             400 100 ttys002 codex\n\
             500 100 ttys003 codex exec\n\
             600 100 ?? codex app-server daemon\n\
             700 1 ttys004 codex",
        );
        let sessions = [session(Agent::Codex, "ttys001", "/p", CODEX_ID)];
        let warnings = missing_codex_warnings(&processes, &sessions, None);
        assert_eq!(warnings.len(), 1);
        assert!(warnings[0].contains("ttys002"));
        assert!(warnings[0].contains("no active conversation"));
        let scope = HashSet::from(["ttys001".to_owned()]);
        assert!(missing_codex_warnings(&processes, &sessions, Some(&scope)).is_empty());
    }

    #[test]
    fn skips_shell_titled_terminals_when_pairing_by_directory() {
        let cwd = "/Users/me/fws-cms";
        let rows = vec![
            row("shell", "marian@MBAM4:~/work/fws-cms", cwd),
            row("path", "~/work/fws-cms", cwd),
            row("agent", "set-default-model", cwd),
        ];
        let session = session(Agent::Claude, "ttys013", cwd, CLAUDE_ID);
        let temp = TempDir::new().unwrap();
        let (assigned, warnings) =
            assign_sessions(&rows, std::slice::from_ref(&session), temp.path(), true);
        assert_eq!(assigned.len(), 1);
        assert_eq!(assigned["agent"], session);
        assert!(warnings.is_empty());
    }

    #[test]
    fn matches_agent_titles_in_the_same_directory() {
        let cwd = "/Users/me/dot-files";
        let rows = vec![
            row("amp-terminal", "⣒ display task - amp - ~/dot-files", cwd),
            row("claude-terminal", "✳ Implement session restore", cwd),
            row("codex-terminal", "codex | dot-files", cwd),
        ];
        let amp = session(Agent::Amp, "ttys016", cwd, AMP_ID);
        let claude = session(Agent::Claude, "ttys017", cwd, CLAUDE_ID);
        let codex = session(Agent::Codex, "ttys004", cwd, CODEX_ID);
        let temp = TempDir::new().unwrap();
        let (assigned, warnings) = assign_sessions(
            &rows,
            &[codex.clone(), amp.clone(), claude.clone()],
            temp.path(),
            true,
        );
        assert_eq!(assigned["amp-terminal"], amp);
        assert_eq!(assigned["claude-terminal"], claude);
        assert_eq!(assigned["codex-terminal"], codex);
        assert!(warnings.is_empty());
    }

    #[test]
    fn refuses_ambiguous_cross_agent_matching() {
        let cwd = "/Users/me/dot-files";
        let rows = vec![row("one", "shell one", cwd), row("two", "shell two", cwd)];
        let sessions = [
            session(Agent::Codex, "ttys004", cwd, CODEX_ID),
            session(Agent::Amp, "ttys016", cwd, AMP_ID),
        ];
        let temp = TempDir::new().unwrap();
        let (assigned, warnings) = assign_sessions(&rows, &sessions, temp.path(), true);
        assert!(assigned.is_empty());
        assert_eq!(warnings.len(), 2);
        assert!(
            warnings
                .iter()
                .all(|warning| warning.contains("multiple agent types"))
        );
    }

    #[test]
    fn matches_one_blank_cwd_by_unique_project_title() {
        let rows = vec![row("terminal", "fws-docs", "")];
        let session = session(Agent::Codex, "ttys002", "/Users/me/fws-docs", CODEX_ID);
        let temp = TempDir::new().unwrap();
        let (assigned, warnings) =
            assign_sessions(&rows, std::slice::from_ref(&session), temp.path(), true);
        assert_eq!(assigned["terminal"], session);
        assert!(warnings.is_empty());
    }

    #[test]
    fn does_not_guess_between_duplicate_blank_titles() {
        let rows = vec![row("one", "fws-docs", ""), row("two", "fws-docs", "")];
        let session = session(Agent::Codex, "ttys002", "/Users/me/fws-docs", CODEX_ID);
        let temp = TempDir::new().unwrap();
        let (assigned, warnings) = assign_sessions(&rows, &[session], temp.path(), true);
        assert!(assigned.is_empty());
        assert_eq!(warnings.len(), 1);
        assert!(warnings[0].contains("multiple blank-directory"));
    }
}
