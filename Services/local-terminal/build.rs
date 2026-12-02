use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    let target = env::var("TARGET").expect("Cargo target missing");
    let manifest =
        PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").expect("Cargo manifest missing"));
    let approval = manifest.join("../../Vendor/MyTermApproval");
    for input in [
        "prepare.py",
        "approval.c",
        "approval_tls.c",
        "include/myterm_approval.h",
    ] {
        println!("cargo:rerun-if-changed={}", approval.join(input).display());
    }
    let status = Command::new("python3")
        .arg(approval.join("prepare.py"))
        .args(["--native", &target])
        .status()
        .expect("Unable to run the pinned approval library preparation");
    assert!(
        status.success(),
        "Unable to prepare the pinned approval library for {target}"
    );
    let directory = approval.join(".approval").join(&target);
    println!(
        "cargo:rerun-if-changed={}",
        directory.join("libmyterm_approval.a").display()
    );
    println!("cargo:rustc-link-search=native={}", directory.display());
    println!("cargo:rustc-link-lib=static=myterm_approval");
    println!(
        "cargo:rustc-link-lib={}",
        if target.contains("apple") {
            "c++"
        } else {
            "stdc++"
        }
    );
}
