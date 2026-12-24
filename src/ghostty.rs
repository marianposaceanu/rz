use std::{
    collections::{BTreeMap, HashSet},
    ffi::OsString,
    fs,
    path::{Path, PathBuf},
};

use anyhow::{Context, Result, bail};
use chrono::Local;

use crate::{
    command,
    layout::{Layout, Rect},
    model::{
        Agent, AgentSession, CaptureRow, Position, SNAPSHOT_VERSION, Scope, SessionKey, Size,
        Snapshot, Tab, Terminal, Window,
    },
};

const SPLIT_GEOMETRY: &str = include_str!("../libexec/split-geometry.applescript");

const CAPTURE_HEADER: [&str; 22] = [
    "window_index",
    "window_id",
    "window_name",
    "window_x",
    "window_y",
    "window_width",
    "window_height",
    "tab_index",
    "tab_id",
    "tab_name",
    "tab_selected",
    "terminal_index",
    "terminal_id",
    "terminal_name",
    "terminal_focused",
    "working_directory",
    "scrollback_path",
    "tty",
    "pane_x",
    "pane_y",
    "pane_width",
    "pane_height",
];

pub fn ensure_running() -> Result<()> {
    version()
        .map(|_| ())
        .map_err(|_| anyhow::anyhow!("Ghostty must be running to save a snapshot"))
}

pub fn version() -> Result<String> {
    command::run(
        "osascript",
        &["-e", "tell application \"Ghostty\" to get version"],
    )
}

pub fn current_window_id() -> Result<String> {
    let id = command::run(
        "osascript",
        &[
            "-e",
            "tell application \"Ghostty\" to return id of first window as text",
        ],
    )?;
    if id.is_empty() {
        bail!("Ghostty has no current window");
    }
    Ok(id)
}

pub fn capture(
    script_path: &Path,
    capture_scrollback: bool,
    window_id: Option<&str>,
) -> Result<Vec<CaptureRow>> {
    let script = format!("{}\n{SPLIT_GEOMETRY}", fs::read_to_string(script_path)?);
    let mut args = vec![
        OsString::from("-e"),
        OsString::from(script),
        OsString::from("--"),
    ];
    if !capture_scrollback {
        args.push(OsString::from("--no-scrollback"));
    }
    if let Some(window_id) = window_id {
        args.push(OsString::from("--window-id"));
        args.push(OsString::from(window_id));
    }
    let output = command::run("osascript", &args)?;
    parse_capture(&output)
}

fn parse_capture(output: &str) -> Result<Vec<CaptureRow>> {
    let mut lines = output.lines().filter(|line| !line.is_empty());
    let header = lines
        .next()
        .map(|line| line.split('\t').collect::<Vec<_>>())
        .unwrap_or_default();
    if header != CAPTURE_HEADER {
        bail!("unexpected Ghostty capture format");
    }
    lines.map(parse_capture_row).collect()
}

fn parse_capture_row(line: &str) -> Result<CaptureRow> {
    let mut values = line.split('\t').collect::<Vec<_>>();
    if (15..CAPTURE_HEADER.len()).contains(&values.len()) {
        values.resize(CAPTURE_HEADER.len(), "");
    }
    if values.len() != CAPTURE_HEADER.len() {
        bail!("malformed Ghostty capture row");
    }
    Ok(CaptureRow {
        window_index: parse_number(values[0], "window index")?,
        window_id: values[1].to_owned(),
        window_name: values[2].to_owned(),
        window_x: parse_optional_number(values[3], "window x")?,
        window_y: parse_optional_number(values[4], "window y")?,
        window_width: parse_optional_number(values[5], "window width")?,
        window_height: parse_optional_number(values[6], "window height")?,
        tab_index: parse_number(values[7], "tab index")?,
        tab_id: values[8].to_owned(),
        tab_name: values[9].to_owned(),
        tab_selected: values[10].eq_ignore_ascii_case("true"),
        terminal_index: parse_number(values[11], "terminal index")?,
        terminal_id: values[12].to_owned(),
        tty: values[17].to_owned(),
        frame: if values[18..22].iter().all(|value| !value.is_empty()) {
            Some(Rect {
                x: parse_number(values[18], "pane x")?,
                y: parse_number(values[19], "pane y")?,
                width: parse_number(values[20], "pane width")?,
                height: parse_number(values[21], "pane height")?,
            })
        } else {
            None
        },
        terminal_name: values[13].to_owned(),
        terminal_focused: values[14].eq_ignore_ascii_case("true"),
        working_directory: PathBuf::from(values[15]),
        scrollback_path: (!values[16].is_empty()).then(|| PathBuf::from(values[16])),
        scrollback_file: None,
        agent_session: None,
    })
}

fn parse_number<T>(value: &str, label: &str) -> Result<T>
where
    T: std::str::FromStr,
    T::Err: std::error::Error + Send + Sync + 'static,
{
    value.parse().with_context(|| format!("invalid {label}"))
}

fn parse_optional_number<T>(value: &str, label: &str) -> Result<Option<T>>
where
    T: std::str::FromStr,
    T::Err: std::error::Error + Send + Sync + 'static,
{
    if value.is_empty() {
        Ok(None)
    } else {
        parse_number(value, label).map(Some)
    }
}

pub struct SnapshotInput<'a> {
    pub name: &'a str,
    pub id: &'a str,
    pub timestamp: &'a str,
    pub rows: &'a [CaptureRow],
    pub process_sessions: &'a [AgentSession],
    pub warnings: Vec<String>,
    pub capture_scrollback: bool,
    pub target_window_id: Option<&'a str>,
    pub ghostty_version: String,
}

pub fn build_snapshot(input: SnapshotInput<'_>) -> Snapshot {
    let grouped_windows = input.rows.iter().fold(
        BTreeMap::<usize, Vec<&CaptureRow>>::new(),
        |mut grouped, row| {
            grouped.entry(row.window_index).or_default().push(row);
            grouped
        },
    );
    let windows = grouped_windows
        .into_iter()
        .map(|(window_index, window_rows)| {
            let first = window_rows[0];
            let grouped_tabs = window_rows.iter().fold(
                BTreeMap::<usize, Vec<&&CaptureRow>>::new(),
                |mut grouped, row| {
                    grouped.entry(row.tab_index).or_default().push(row);
                    grouped
                },
            );
            let tabs = grouped_tabs
                .into_iter()
                .map(|(tab_index, mut tab_rows)| {
                    tab_rows.sort_by_key(|row| row.terminal_index);
                    let first = *tab_rows[0];
                    let terminals = tab_rows
                        .into_iter()
                        .map(|row| {
                            let mut terminal = Terminal {
                                index: row.terminal_index,
                                id: Some(row.terminal_id.clone()),
                                name: row.terminal_name.clone(),
                                focused: row.terminal_focused,
                                working_directory: row
                                    .working_directory
                                    .to_string_lossy()
                                    .into_owned(),
                                scrollback_file: row.scrollback_file.clone(),
                                codex_session_id: None,
                                amp_thread_id: None,
                                claude_session_id: None,
                                pi_session_id: None,
                                pi_session_file: None,
                                frame: row.frame,
                            };
                            if let Some(session) = &row.agent_session {
                                match session.agent {
                                    Agent::Amp => {
                                        terminal.amp_thread_id = Some(session.session_id.clone())
                                    }
                                    Agent::Codex => {
                                        terminal.codex_session_id = Some(session.session_id.clone())
                                    }
                                    Agent::Claude => {
                                        terminal.claude_session_id =
                                            Some(session.session_id.clone())
                                    }
                                    Agent::Pi => {
                                        terminal.pi_session_id = Some(session.session_id.clone());
                                        terminal.pi_session_file = session
                                            .session_file
                                            .as_ref()
                                            .map(|path| path.to_string_lossy().into_owned());
                                    }
                                }
                            }
                            terminal
                        })
                        .collect::<Vec<_>>();
                    let layout = if terminals.len() == 1 {
                        Some(Layout::Leaf {
                            terminal: terminals[0].index,
                        })
                    } else {
                        terminals
                            .iter()
                            .map(|terminal| terminal.frame.map(|frame| (terminal.index, frame)))
                            .collect::<Option<Vec<_>>>()
                            .and_then(|frames| Layout::infer(&frames))
                    };
                    Tab {
                        index: tab_index,
                        id: Some(first.tab_id.clone()),
                        name: first.tab_name.clone(),
                        selected: first.tab_selected,
                        terminals,
                        layout,
                    }
                })
                .collect();
            Window {
                index: window_index,
                id: Some(first.window_id.clone()),
                name: first.window_name.clone(),
                position: first
                    .window_x
                    .zip(first.window_y)
                    .map(|(x, y)| Position { x, y }),
                size: first
                    .window_width
                    .zip(first.window_height)
                    .map(|(width, height)| Size { width, height }),
                tabs,
            }
        })
        .collect::<Vec<_>>();
    let tabs_count = windows.iter().map(|window| window.tabs.len()).sum();
    let detected_codex_sessions = input
        .process_sessions
        .iter()
        .filter(|session| session.agent == Agent::Codex)
        .cloned()
        .collect();
    let detected_amp_threads = input
        .process_sessions
        .iter()
        .filter(|session| session.agent == Agent::Amp)
        .cloned()
        .collect();
    let detected_claude_sessions = input
        .process_sessions
        .iter()
        .filter(|session| session.agent == Agent::Claude)
        .cloned()
        .collect();
    let detected_pi_sessions = input
        .process_sessions
        .iter()
        .filter(|session| session.agent == Agent::Pi)
        .cloned()
        .collect();
    let mut warnings = input.warnings;
    for window in &windows {
        for tab in &window.tabs {
            if tab.terminals.len() > 1 && tab.layout.is_none() {
                warnings.push(format!(
                    "Split layout for tab {}.{} was unavailable; unzoom panes and grant Accessibility permission before saving. It will restore as right-hand splits.",
                    window.index, tab.index
                ));
            }
        }
    }
    Snapshot {
        version: SNAPSHOT_VERSION,
        name: input.name.to_owned(),
        id: input.id.to_owned(),
        saved_at: Local::now().to_rfc3339(),
        timestamp: input.timestamp.to_owned(),
        ghostty_version: input.ghostty_version,
        rz_version: env!("CARGO_PKG_VERSION").into(),
        scrollback_bytes: None,
        scrollback_stored_bytes: None,
        tabs_count,
        terminals_count: input.rows.len(),
        scrollback_captured: input.capture_scrollback,
        scope: match input.target_window_id {
            Some(window_id) => Scope::Window {
                window_id: window_id.to_owned(),
            },
            None => Scope::AllWindows,
        },
        windows,
        detected_codex_sessions,
        detected_amp_threads,
        detected_claude_sessions,
        detected_pi_sessions,
        warnings,
        limitations: vec![
            "Pane bounds are restored for the saved window size; macOS window constraints can limit an exact match."
                .into(),
            if input.capture_scrollback {
                "Scrollback restores as plain text output, without original styling or interactive state."
                    .into()
            } else {
                "Scrollback was intentionally skipped for this fast snapshot.".into()
            },
            "Only Codex, Amp, Claude, and Pi sessions are resumed; arbitrary child processes are not reconstructible."
                .into(),
        ],
    }
}

#[derive(Debug)]
pub struct RestorePlan {
    pub script: String,
    pub duplicates: Vec<SessionKey>,
}

pub fn restore_script(
    snapshot: &Snapshot,
    snapshot_dir: &Path,
    running_sessions: &HashSet<SessionKey>,
    home: &Path,
    close_existing: bool,
    ready_file: Option<&Path>,
) -> Result<RestorePlan> {
    let mut lines = vec![
        SPLIT_GEOMETRY.to_owned(),
        "set rzGeometryFailures to 0".into(),
        "tell application \"Ghostty\"".to_owned(),
        "activate".to_owned(),
    ];
    if close_existing {
        lines.push("set rzExistingWindowIds to id of every window".into());
    }
    let mut duplicates = Vec::new();
    let mut final_focus = None;

    for (window_offset, window) in snapshot.windows.iter().enumerate() {
        let window_number = window_offset + 1;
        let window_variable = format!("rzWindow{window_number}");
        let mut selected_tab = None;
        let mut split_lines = Vec::new();
        for (tab_offset, tab) in window.tabs.iter().enumerate() {
            if tab.terminals.is_empty() {
                continue;
            }
            let tab_number = tab_offset + 1;
            if tab
                .layout
                .as_ref()
                .is_some_and(|layout| !layout.valid_for(tab.terminals.len()))
            {
                bail!("invalid split layout in tab {}.{}", window.index, tab.index);
            }
            let first_index = tab.layout.as_ref().map_or(1, Layout::first_terminal);
            let first_configuration = format!("rzConfig{window_number}_{tab_number}_{first_index}");
            for (terminal_offset, terminal) in tab.terminals.iter().enumerate() {
                append_configuration(
                    &mut lines,
                    &format!(
                        "rzConfig{window_number}_{tab_number}_{}",
                        terminal_offset + 1
                    ),
                    terminal,
                    snapshot_dir,
                    running_sessions,
                    &mut duplicates,
                    home,
                    ready_file,
                );
            }
            let tab_variable = format!("rzTab{window_number}_{tab_number}");
            if tab_offset == 0 {
                lines.push(format!(
                    "set {window_variable} to new window with configuration {first_configuration}"
                ));
                lines.push(format!(
                    "set {tab_variable} to selected tab of {window_variable}"
                ));
            } else {
                lines.push(format!(
                    "set {tab_variable} to new tab in {window_variable} with configuration {first_configuration}"
                ));
            }
            let terminal_variables = (1..=tab.terminals.len())
                .map(|index| format!("rzTerminal{window_number}_{tab_number}_{index}"))
                .collect::<Vec<_>>();
            let first_terminal = &terminal_variables[first_index - 1];
            lines.push(format!(
                "set {first_terminal} to focused terminal of {tab_variable}"
            ));

            if let Some(layout) = &tab.layout {
                split_lines.push(format!("select tab {tab_variable}"));
                append_split_layout(
                    &mut split_lines,
                    layout,
                    window_number,
                    tab_number,
                    &tab_variable,
                );
            } else {
                split_lines.push(format!("select tab {tab_variable}"));
                for (terminal_offset, _terminal) in tab.terminals.iter().skip(1).enumerate() {
                    let terminal_number = terminal_offset + 2;
                    let configuration =
                        format!("rzConfig{window_number}_{tab_number}_{terminal_number}");
                    let terminal_variable =
                        format!("rzTerminal{window_number}_{tab_number}_{terminal_number}");
                    split_lines.push(format!(
                    "set {terminal_variable} to split {first_terminal} direction right with configuration {configuration}"
                ));
                }
            }
            if !tab.name.is_empty() {
                lines.push(format!(
                    "perform action {} on {first_terminal}",
                    applescript_string(&format!("set_tab_title:{}", tab.name))
                ));
            }
            let focused = tab
                .terminals
                .iter()
                .position(|terminal| terminal.focused)
                .unwrap_or(0);
            if let Some(terminal) = terminal_variables.get(focused) {
                split_lines.push(format!("focus {terminal}"));
            }
            if tab.selected {
                final_focus = terminal_variables.get(focused).cloned();
                selected_tab = Some(tab_variable);
            }
        }
        append_window_geometry(&mut lines, window);
        lines.extend(split_lines);
        if let Some(tab) = selected_tab {
            lines.push(format!("select tab {tab}"));
        }
    }
    if let Some(terminal) = final_focus {
        lines.push(format!("focus {terminal}"));
    }
    if close_existing {
        append_close_existing(&mut lines, ready_file)?;
    }
    lines.push("end tell".into());
    lines.push("if rzGeometryFailures > 0 then return \"Window or pane bounds could not be matched for \" & rzGeometryFailures & \" adjustment(s); display or size limits may apply.\"".into());
    lines.push("return \"\"".into());
    let mut seen = HashSet::new();
    duplicates.retain(|session| seen.insert(session.clone()));
    Ok(RestorePlan {
        script: lines.join("\n"),
        duplicates,
    })
}

fn append_split_layout(
    lines: &mut Vec<String>,
    layout: &Layout,
    window: usize,
    tab: usize,
    tab_variable: &str,
) {
    let Layout::Split {
        direction,
        first_size,
        total_size,
        first,
        second,
    } = layout
    else {
        return;
    };
    let first_terminal = format!("rzTerminal{window}_{tab}_{}", first.first_terminal());
    let second_index = second.first_terminal();
    let second_terminal = format!("rzTerminal{window}_{tab}_{second_index}");
    let configuration = format!("rzConfig{window}_{tab}_{second_index}");
    lines.push(format!("set {second_terminal} to split {first_terminal} direction {} with configuration {configuration}", direction.action()));
    lines.push(format!("if not my rzResizeSplit({first_terminal}, {second_terminal}, {tab_variable}, {first_size}, {total_size}, {}) then set rzGeometryFailures to rzGeometryFailures + 1", applescript_string(direction.action())));
    append_split_layout(lines, first, window, tab, tab_variable);
    append_split_layout(lines, second, window, tab, tab_variable);
}

#[allow(clippy::too_many_arguments)]
fn append_configuration(
    lines: &mut Vec<String>,
    variable: &str,
    terminal: &Terminal,
    snapshot_dir: &Path,
    running_sessions: &HashSet<SessionKey>,
    duplicates: &mut Vec<SessionKey>,
    home: &Path,
    ready_file: Option<&Path>,
) {
    let cwd = if terminal.working_directory.is_empty() {
        home
    } else {
        Path::new(&terminal.working_directory)
    };
    lines.push(format!("set {variable} to new surface configuration"));
    lines.push(format!(
        "set initial working directory of {variable} to {}",
        applescript_string(&cwd.to_string_lossy())
    ));
    lines.push(format!(
        "set command of {variable} to {}",
        applescript_string(&restore_command(
            terminal,
            snapshot_dir,
            running_sessions,
            duplicates,
            cwd,
            ready_file,
        ))
    ));
    lines.push(format!("set wait after command of {variable} to true"));
}

fn restore_command(
    terminal: &Terminal,
    snapshot_dir: &Path,
    running_sessions: &HashSet<SessionKey>,
    duplicates: &mut Vec<SessionKey>,
    cwd: &Path,
    ready_file: Option<&Path>,
) -> String {
    let mut commands = vec![working_directory_report_command(cwd)];
    if let Some(ready_file) = ready_file {
        commands.push(format!(
            "until [ -e {} ]; do /bin/sleep 0.1; done",
            shell_quote(&ready_file.to_string_lossy())
        ));
    }
    if let Some(relative) = terminal.scrollback_file.as_deref() {
        let scrollback = snapshot_dir.join(relative);
        if scrollback.is_file() {
            let file = shell_quote(&scrollback.to_string_lossy());
            if scrollback
                .extension()
                .is_some_and(|extension| extension == "lz4")
            {
                let binary = std::env::current_exe()
                    .map_or_else(|_| "rz".into(), |path| path.to_string_lossy().into_owned());
                commands.push(format!(
                    "{} --replay-scrollback {file}",
                    shell_word(&binary)
                ));
            } else {
                commands.push(format!("/bin/cat -- {file}"));
            }
        }
    }
    match terminal.session() {
        Some(session) if !running_sessions.contains(&session.key()) => {
            let binary = shell_word(&agent_binary(session.agent));
            let id = shell_quote(session.id);
            commands.push(match session.agent {
                Agent::Amp => format!("exec {binary} threads continue {id}"),
                Agent::Claude => format!("exec {binary} --resume {id}"),
                // A -c override makes Codex bypass its shared server, which can
                // still own the conversation after Ghostty quits.
                Agent::Codex => format!("exec {binary} resume {id}"),
                Agent::Pi => match terminal.pi_session_file.as_deref() {
                    Some(file) => {
                        let file = shell_quote(file);
                        format!(
                            "if [ -f {file} ]; then exec {binary} --session {file}; else /usr/bin/printf '\\n[rz] Pi session file missing: %s\\n' {file}; exec /bin/zsh -l; fi"
                        )
                    }
                    None => format!("exec {binary} --session {id}"),
                },
            });
        }
        Some(session) => {
            duplicates.push(session.key());
            commands.push(format!(
                "/usr/bin/printf '\\n[rz] {} {} already running: %s\\n' {}",
                session.agent.label(),
                session.agent.unit(),
                shell_quote(session.id)
            ));
            commands.push("exec /bin/zsh -l".into());
        }
        None => commands.push("exec /bin/zsh -l".into()),
    }
    format!("/bin/zsh -lc {}", shell_quote(&commands.join("; ")))
}

/// The program used to resume an agent inside the restored terminal.
///
/// Ghostty runs the restore command through `/bin/zsh -lc`, a login shell that
/// does not read `~/.zshrc`. Agents installed under `~/.local/bin` or similar
/// user directories are often only added to `PATH` there, so a bare `claude`
/// fails with "command not found" even though it works at the user's prompt.
/// `rz` itself runs from that prompt, so resolve the binary on its own `PATH`
/// and hand the absolute path to the restored shell. Fall back to the bare
/// name when nothing is found, which keeps the original error message.
fn agent_binary(agent: Agent) -> String {
    let name = agent.to_string();
    std::env::var_os("PATH")
        .and_then(|path| find_executable(&name, &path))
        .map_or(name, |binary| binary.to_string_lossy().into_owned())
}

fn find_executable(name: &str, path: &std::ffi::OsStr) -> Option<PathBuf> {
    use std::os::unix::fs::PermissionsExt;

    std::env::split_paths(path)
        .filter(|directory| !directory.as_os_str().is_empty())
        .map(|directory| directory.join(name))
        .find(|candidate| {
            std::fs::metadata(candidate)
                .map(|metadata| metadata.is_file() && metadata.permissions().mode() & 0o111 != 0)
                .unwrap_or(false)
        })
}

fn working_directory_report_command(cwd: &Path) -> String {
    let hostname = hostname::get()
        .unwrap_or_default()
        .to_string_lossy()
        .into_owned();
    format!(
        "/usr/bin/printf '\\033]7;kitty-shell-cwd://%s%s\\007' {} {}",
        shell_quote(&hostname),
        shell_quote(&cwd.to_string_lossy())
    )
}

fn append_close_existing(lines: &mut Vec<String>, ready_file: Option<&Path>) -> Result<()> {
    let ready_file = ready_file.ok_or_else(|| anyhow::anyhow!("missing restore readiness file"))?;
    let ready_path = shell_quote(&ready_file.to_string_lossy());
    let ready_command =
        format!("/usr/bin/touch -- {ready_path}; /bin/sleep 5; /bin/rm -f -- {ready_path}");
    let helper_action = format!("do shell script {}", applescript_string(&ready_command));
    lines.push(
        r#"set rzCloseScript to "delay 1" & linefeed & "tell application \"Ghostty\"" & linefeed"#
            .into(),
    );
    lines.push("repeat with rzExistingWindowId in rzExistingWindowIds".into());
    lines.push(r#"set rzCloseScript to rzCloseScript & "try" & linefeed & "set rzWindowToClose to first window whose id is " & quote & (rzExistingWindowId as text) & quote & linefeed & "set rzTerminalToClose to focused terminal of selected tab of rzWindowToClose" & linefeed & "perform action \"close_window\" on rzTerminalToClose" & linefeed & "delay 0.2" & linefeed & "tell application \"System Events\"" & linefeed & "tell process \"Ghostty\"" & linefeed & "set rzDidConfirmClose to false" & linefeed & "repeat 10 times" & linefeed & "repeat with rzUiWindow in every window" & linefeed & "if exists sheet 1 of rzUiWindow then" & linefeed & "if exists static text \"Close Window?\" of sheet 1 of rzUiWindow then" & linefeed & "click button \"Close\" of sheet 1 of rzUiWindow" & linefeed & "set rzDidConfirmClose to true" & linefeed & "exit repeat" & linefeed & "end if" & linefeed & "end if" & linefeed & "end repeat" & linefeed & "if rzDidConfirmClose then exit repeat" & linefeed & "delay 0.05" & linefeed & "end repeat" & linefeed & "end tell" & linefeed & "end tell" & linefeed & "end try" & linefeed"#.into());
    lines.push("end repeat".into());
    lines.push(format!(
        "set rzCloseScript to rzCloseScript & \"end tell\" & linefeed & {} & linefeed",
        applescript_string(&helper_action)
    ));
    lines.push(
        r#"do shell script "/usr/bin/nohup /usr/bin/osascript -e " & quoted form of rzCloseScript & " >/dev/null 2>&1 &""#
            .into(),
    );
    Ok(())
}

fn append_window_geometry(lines: &mut Vec<String>, window: &Window) {
    let (Some(position), Some(size)) = (window.position, window.size) else {
        return;
    };
    lines.extend([
        "tell application \"System Events\"".into(),
        "tell process \"Ghostty\"".into(),
        format!(
            "set size of front window to {{{}, {}}}",
            size.width, size.height
        ),
        format!(
            "set position of front window to {{{}, {}}}",
            position.x, position.y
        ),
        format!("if (size of front window) is not {{{}, {}}} then set rzGeometryFailures to rzGeometryFailures + 1", size.width, size.height),
        format!("if (position of front window) is not {{{}, {}}} then set rzGeometryFailures to rzGeometryFailures + 1", position.x, position.y),
        "end tell".into(),
        "end tell".into(),
    ]);
}

fn applescript_string(value: &str) -> String {
    format!(
        "\"{}\"",
        value
            .replace('\\', "\\\\")
            .replace('"', "\\\"")
            .replace(['\r', '\n'], " ")
    )
}

fn shell_quote(value: &str) -> String {
    if value.is_empty() {
        return "''".into();
    }
    format!("'{}'", value.replace('\'', "'\\''"))
}

/// Quote a word only when it contains characters the shell would interpret, so
/// plain names and paths stay readable in the generated command.
fn shell_word(value: &str) -> String {
    let plain = !value.is_empty()
        && value
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.' | '/' | '+' | '@'));
    if plain {
        value.into()
    } else {
        shell_quote(value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn terminal() -> Terminal {
        Terminal {
            index: 1,
            id: Some("terminal".into()),
            name: "amp".into(),
            focused: true,
            working_directory: "/Users/me/project".into(),
            scrollback_file: None,
            codex_session_id: None,
            amp_thread_id: Some("T-01a023e2-3f9d-7705-98ed-4ea63108e87e".into()),
            claude_session_id: None,
            pi_session_id: None,
            pi_session_file: None,
            frame: None,
        }
    }

    #[test]
    fn parses_capture_tsv() {
        let output = format!(
            "{}\n2\twindow-current\tWork\t100\t120\t1200\t800\t1\ttab-1\tProject\ttrue\t1\tterminal-1\tamp\ttrue\t/tmp/project\t\t/dev/ttys001\n",
            CAPTURE_HEADER.join("\t")
        );
        let rows = parse_capture(&output).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].window_index, 2);
        assert_eq!(rows[0].working_directory, Path::new("/tmp/project"));
        assert_eq!(rows[0].scrollback_path, None);
        assert_eq!(rows[0].tty, "/dev/ttys001");
    }

    #[test]
    fn restores_amp_threads_and_avoids_duplicates() {
        let terminal = terminal();
        let mut duplicates = Vec::new();
        let command = restore_command(
            &terminal,
            Path::new("/tmp/state"),
            &HashSet::new(),
            &mut duplicates,
            Path::new("/Users/me/project"),
            None,
        );
        assert!(command.contains("amp threads continue"));
        assert!(duplicates.is_empty());

        let running = HashSet::from([terminal.session().unwrap().key()]);
        let command = restore_command(
            &terminal,
            Path::new("/tmp/state"),
            &running,
            &mut duplicates,
            Path::new("/Users/me/project"),
            None,
        );
        assert!(command.contains("Amp thread already running"));
        assert!(!command.contains("amp threads continue"));
        assert_eq!(duplicates.len(), 1);
    }

    #[test]
    fn restores_codex_without_overrides_that_bypass_the_shared_server() {
        let mut terminal = terminal();
        terminal.amp_thread_id = None;
        let id = "019f7eb7-dc72-75b3-b042-91599cdd90ac";
        terminal.codex_session_id = Some(id.into());
        let mut duplicates = Vec::new();
        let command = restore_command(
            &terminal,
            Path::new("/tmp/state"),
            &HashSet::new(),
            &mut duplicates,
            Path::new("/Users/me/project"),
            None,
        );
        assert!(command.contains(" resume "));
        assert!(command.contains(id));
        assert!(!command.contains(" -c "));
        assert!(!command.contains(" --config "));
        assert!(duplicates.is_empty());

        let running = HashSet::from([terminal.session().unwrap().key()]);
        let command = restore_command(
            &terminal,
            Path::new("/tmp/state"),
            &running,
            &mut duplicates,
            Path::new("/Users/me/project"),
            None,
        );
        assert!(command.contains("Codex session already running"));
        assert!(!command.contains(" resume "));
        assert_eq!(duplicates.len(), 1);
    }

    #[test]
    fn creates_and_resizes_parent_splits_before_their_children() {
        let mut pane = terminal();
        pane.amp_thread_id = None;
        let terminals = (1..=4)
            .map(|index| {
                let mut pane = pane.clone();
                pane.index = index;
                pane
            })
            .collect::<Vec<_>>();
        let frames = [
            (
                1,
                Rect {
                    x: 0,
                    y: 0,
                    width: 696,
                    height: 452,
                },
            ),
            (
                2,
                Rect {
                    x: 0,
                    y: 452,
                    width: 696,
                    height: 287,
                },
            ),
            (
                3,
                Rect {
                    x: 696,
                    y: 0,
                    width: 403,
                    height: 308,
                },
            ),
            (
                4,
                Rect {
                    x: 696,
                    y: 308,
                    width: 403,
                    height: 431,
                },
            ),
        ];
        let layout = Layout::infer(&frames).unwrap();
        let snapshot: Snapshot = serde_json::from_value(serde_json::json!({
            "version": 1, "id": "test", "saved_at": "2026-11-22T13:00:00Z",
            "windows": [{"index": 1, "tabs": [{"index": 1, "terminals": terminals, "layout": layout}]}],
        })).unwrap();
        let script = restore_script(
            &snapshot,
            Path::new("/tmp/state"),
            &HashSet::new(),
            Path::new("/tmp"),
            false,
            None,
        )
        .unwrap()
        .script;
        let root_resize = script
            .find("my rzResizeSplit(rzTerminal1_1_1, rzTerminal1_1_3")
            .unwrap();
        let child_split = script
            .find("set rzTerminal1_1_2 to split rzTerminal1_1_1 direction down")
            .unwrap();
        assert!(root_resize < child_split);
        assert!(script.contains("set rzTerminal1_1_4 to split rzTerminal1_1_3 direction down"));
        let mut invalid = snapshot;
        invalid.windows[0].tabs[0].layout = Some(Layout::Leaf { terminal: 1 });
        assert!(
            restore_script(
                &invalid,
                Path::new("/tmp/state"),
                &HashSet::new(),
                Path::new("/tmp"),
                false,
                None
            )
            .is_err()
        );
    }

    #[test]
    fn restores_compressed_scrollback_without_printing_lz4_bytes() {
        let temp = tempfile::TempDir::new().unwrap();
        std::fs::write(temp.path().join("history.txt.lz4"), b"compressed").unwrap();
        let mut terminal = terminal();
        terminal.amp_thread_id = None;
        terminal.scrollback_file = Some("history.txt.lz4".into());
        let command = restore_command(
            &terminal,
            temp.path(),
            &HashSet::new(),
            &mut Vec::new(),
            Path::new("/tmp/project"),
            None,
        );
        assert!(command.contains("--replay-scrollback"));
        assert!(!command.contains("/bin/cat --"));
    }

    #[test]
    fn restores_pi_by_exact_file_and_avoids_duplicates() {
        let mut terminal = terminal();
        terminal.amp_thread_id = None;
        let mut value = serde_json::to_value(terminal).unwrap();
        value["pi_session_id"] = "pi-session".into();
        value["pi_session_file"] = "/tmp/Pi sessions/it's work.jsonl".into();
        let terminal: Terminal = serde_json::from_value(value).unwrap();
        let command = restore_command(
            &terminal,
            Path::new("/tmp/state"),
            &HashSet::new(),
            &mut Vec::new(),
            Path::new("/Users/me/project"),
            None,
        );
        assert!(command.contains("pi --session"));
        assert!(command.contains("Pi sessions"));
        assert!(!command.contains("--continue"));

        let mut duplicates = Vec::new();
        let running = HashSet::from([terminal.session().unwrap().key()]);
        let command = restore_command(
            &terminal,
            Path::new("/tmp/state"),
            &running,
            &mut duplicates,
            Path::new("/Users/me/project"),
            None,
        );
        assert!(command.contains("Pi session already running"));
        assert!(!command.contains("pi --session"));
        assert_eq!(duplicates.len(), 1);
    }

    #[test]
    fn restores_claude_sessions() {
        let mut terminal = terminal();
        terminal.amp_thread_id = None;
        terminal.claude_session_id = Some("b1fa0daa-ce10-446e-9648-e838f1b192b2".into());
        let command = restore_command(
            &terminal,
            Path::new("/tmp/state"),
            &HashSet::new(),
            &mut Vec::new(),
            Path::new("/Users/me/project"),
            None,
        );
        assert!(command.contains("claude --resume"));
        assert!(command.contains("b1fa0daa-ce10-446e-9648-e838f1b192b2"));
    }

    #[test]
    fn resolves_agent_binaries_on_path() {
        use std::os::unix::fs::PermissionsExt;

        let root = std::env::temp_dir().join(format!("rz-path-{}", std::process::id()));
        let empty = root.join("empty");
        let bin = root.join("bin");
        std::fs::create_dir_all(&empty).unwrap();
        std::fs::create_dir_all(&bin).unwrap();
        let claude = bin.join("claude");
        std::fs::write(&claude, "#!/bin/sh\n").unwrap();
        std::fs::set_permissions(&claude, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::write(bin.join("codex"), "not executable").unwrap();

        let path = std::env::join_paths([empty.as_path(), bin.as_path()]).unwrap();
        assert_eq!(find_executable("claude", &path), Some(claude));
        assert_eq!(find_executable("codex", &path), None);
        assert_eq!(find_executable("amp", &path), None);

        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn falls_back_to_the_bare_agent_name() {
        assert_eq!(find_executable("claude", std::ffi::OsStr::new("")), None);
        let binary = agent_binary(Agent::Claude);
        assert!(binary == "claude" || binary.ends_with("/claude"));
    }

    #[test]
    fn shell_word_quotes_only_when_needed() {
        assert_eq!(shell_word("claude"), "claude");
        assert_eq!(
            shell_word("/Users/me/.local/bin/claude"),
            "/Users/me/.local/bin/claude"
        );
        assert_eq!(
            shell_word("/Users/me/My Tools/claude"),
            "'/Users/me/My Tools/claude'"
        );
        assert_eq!(shell_word(""), "''");
    }

    #[test]
    fn escapes_the_nested_close_window_applescript() {
        let mut lines = Vec::new();
        append_close_existing(&mut lines, Some(Path::new("/tmp/ready"))).unwrap();
        let script = lines.join("\n");

        assert!(script.contains(r#"tell application \"Ghostty\""#));
        assert!(!script.contains(r#"tell application \\"Ghostty\\""#));
    }

    #[test]
    fn shell_quote_handles_apostrophes() {
        assert_eq!(shell_quote("it's"), "'it'\\''s'");
    }
}
