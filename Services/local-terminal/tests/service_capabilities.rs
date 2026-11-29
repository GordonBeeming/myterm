use std::io;
use std::process::Command;

#[test]
fn advertises_session_owner_protocol_without_starting_the_service() -> io::Result<()> {
    let executable = env!("CARGO_BIN_EXE_myterm-local-terminal");
    let capabilities = Command::new(executable)
        .arg("--service-capabilities")
        .output()?;
    assert!(
        capabilities.status.success(),
        "{}",
        String::from_utf8_lossy(&capabilities.stderr)
    );
    assert_eq!(capabilities.stdout, b"session-owner-v1\n");
    assert!(capabilities.stderr.is_empty());

    let invalid = Command::new(executable)
        .args(["--service-capabilities", "extra"])
        .output()?;
    assert!(!invalid.status.success());
    assert!(invalid.stdout.is_empty());
    Ok(())
}
