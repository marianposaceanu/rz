use std::io::{self, IsTerminal, Write};

const MAX_BOX_WIDTH: usize = 92;

pub fn labeled(label: &str, value: impl AsRef<str>) -> String {
    format!("{label:<11}  {}", value.as_ref())
}

pub fn print_box(title: &str, lines: &[String]) {
    let width = output_width(io::stdout().is_terminal());
    let _ = write!(io::stdout(), "{}", box_text(title, lines, width));
}

pub fn print_error(error: &anyhow::Error) {
    let width = output_width(io::stderr().is_terminal());
    let _ = write!(
        io::stderr(),
        "{}",
        box_text("ERROR", &[error.to_string()], width)
    );
}

fn output_width(is_terminal: bool) -> usize {
    if !is_terminal {
        return MAX_BOX_WIDTH;
    }
    terminal_size::terminal_size()
        .map(|(terminal_size::Width(width), _)| usize::from(width).clamp(5, MAX_BOX_WIDTH))
        .unwrap_or(MAX_BOX_WIDTH)
}

pub fn box_text(title: &str, lines: &[String], width: usize) -> String {
    let width = width.max(5);
    let inner = width - 4;
    let mut output = String::new();
    output.push('╭');
    output.push_str(&"─".repeat(width - 2));
    output.push_str("╮\n");
    for line in wrap_line(
        &format!("RZ v{} :: {title}", env!("CARGO_PKG_VERSION")),
        inner,
    ) {
        push_box_line(&mut output, &line, inner);
    }
    output.push('├');
    output.push_str(&"─".repeat(width - 2));
    output.push_str("┤\n");
    for line in lines {
        for part in wrap_line(line, inner) {
            push_box_line(&mut output, &part, inner);
        }
    }
    output.push('╰');
    output.push_str(&"─".repeat(width - 2));
    output.push_str("╯\n");
    output
}

fn push_box_line(output: &mut String, text: &str, width: usize) {
    let length = textwrap::core::display_width(text);
    output.push_str("│ ");
    output.push_str(text);
    output.push_str(&" ".repeat(width.saturating_sub(length)));
    output.push_str(" │\n");
}

fn wrap_line(text: &str, width: usize) -> Vec<std::borrow::Cow<'_, str>> {
    let prefix = continuation_prefix(text, width);
    let options = textwrap::Options::new(width)
        .subsequent_indent(&prefix)
        .word_splitter(textwrap::WordSplitter::NoHyphenation);
    textwrap::wrap(text.trim_end(), options)
}

fn continuation_prefix(text: &str, width: usize) -> String {
    let label = text.split_once("  ").map(|(label, _)| label);
    let prefix = if label.is_some_and(|label| {
        !label.is_empty()
            && label.len() <= 11
            && label.chars().all(|character| {
                character == ' '
                    || character == '.'
                    || character.is_ascii_digit()
                    || character.is_ascii_uppercase()
            })
    }) {
        " ".repeat(13)
    } else {
        text.chars()
            .take_while(|character| character.is_whitespace())
            .collect()
    };
    prefix.chars().take(width.saturating_sub(1)).collect()
}

pub fn display_time(value: &str) -> String {
    chrono::DateTime::parse_from_rfc3339(value)
        .map(|time| time.format("%Y-%m-%d %H:%M:%S %:z").to_string())
        .unwrap_or_else(|_| value.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn box_fits_narrow_and_wide_widths() {
        for width in [16, 40, 92] {
            let output = box_text(
                "WORKSPACE RESTORED",
                &["A line long enough to wrap inside a narrow terminal".into()],
                width,
            );
            assert!(output.lines().all(|line| line.chars().count() == width));
        }
    }

    #[test]
    fn wraps_wide_titles_and_indents_continued_paths() {
        let path = labeled("CWD", "/long/東京/workspaces/my-project");
        let lines = wrap_line(&path, 24);
        assert!(lines.len() > 1);
        assert!(
            lines[1..]
                .iter()
                .all(|line| line.starts_with(&" ".repeat(13)))
        );
        assert_eq!(
            lines
                .iter()
                .map(|line| line.trim_start())
                .collect::<String>(),
            path
        );
        let output = box_text("東京", &[path, String::new()], 28);
        assert!(
            output
                .lines()
                .all(|line| textwrap::core::display_width(line) == 28)
        );
        assert!(output.contains(&format!("│{}│", " ".repeat(26))));
    }

    #[test]
    fn includes_the_running_version_in_the_header() {
        let output = box_text("WORKSPACE SAVED", &[], 92);
        assert!(output.contains(&format!(
            "RZ v{} :: WORKSPACE SAVED",
            env!("CARGO_PKG_VERSION")
        )));
    }

    #[test]
    fn labels_align_values() {
        assert_eq!(labeled("AMP", "T-123"), "AMP          T-123");
    }
}
