use std::{fs, path::Path, process::Command};

use tempfile::TempDir;

fn rz(root: &Path, args: &[&str]) -> String {
    let output = Command::new(env!("CARGO_BIN_EXE_rz"))
        .env_clear()
        .env("HOME", root)
        .env("PATH", root)
        .env("RZ_STATE_DIR", root)
        .args(args)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap()
}

#[test]
fn no_arguments_shows_help_without_creating_state() {
    let root = TempDir::new().unwrap();
    let help = rz(root.path(), &[]);
    assert_eq!(help, rz(root.path(), &["--help"]));
    assert!(help.contains("rz --session work --dry-run"));
    assert!(!help.contains("--ui"));
    assert!(root.path().read_dir().unwrap().next().is_none());
}

#[test]
fn cleanup_preview_keeps_files_and_matches_actual_cleanup() {
    let root = TempDir::new().unwrap();
    let snapshots = root.path().join("snapshots");
    for (id, saved) in [
        ("old", "2000-01-01T00:00:00Z"),
        ("new", "2999-01-01T00:00:00Z"),
        ("invalid", "unknown"),
    ] {
        let path = snapshots.join(id);
        fs::create_dir_all(&path).unwrap();
        let state = serde_json::json!({"version":1,"id":id,"saved_at":saved});
        fs::write(path.join("state.json"), state.to_string()).unwrap();
    }
    for args in [&["--clean", "--dry-run"][..], &["-n", "--clean", "7d"]] {
        let preview = rz(root.path(), args);
        assert!(preview.contains("CLEANUP PREVIEW") && preview.contains("old  |"));
        assert!(!preview.contains("new  |") && preview.contains("kept invalid"));
        assert!(snapshots.join("old/state.json").is_file());
    }
    let report = rz(root.path(), &["--clean"]);
    assert!(report.contains("PURGED") && report.contains("old  |"));
    assert!(!snapshots.join("old").exists());
    assert!(snapshots.join("new/state.json").is_file());
    assert!(snapshots.join("invalid/state.json").is_file());
}
