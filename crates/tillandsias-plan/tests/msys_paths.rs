//! ORDER 2974-tv3m. A file named `/c/x/y` on the command line is `C:/x/y` on
//! Windows. Git's bash translates such a path for a native program; a script
//! runner, a hook or another native program that passes one does not.
#![cfg(windows)]

use std::process::Command;

fn msys(p: &std::path::Path) -> String {
    let s = p.to_str().unwrap().replace('\\', "/");
    format!("/{}{}", s[..1].to_ascii_lowercase(), &s[2..])
}

fn plan(args: &[&str]) -> (Option<i32>, String) {
    let o = Command::new(env!("CARGO_BIN_EXE_tillandsias-plan"))
        .args(args)
        .env_remove("TILLANDSIAS_PLAN_BIN")
        .output()
        .unwrap();
    let text = [o.stdout, o.stderr].concat();
    (o.status.code(), String::from_utf8_lossy(&text).into_owned())
}

#[test]
fn file_arguments_take_an_msys_path() {
    let t = tempfile::tempdir().unwrap();
    std::fs::create_dir(t.path().join("index.d")).unwrap();
    let write = |name: &str, body: &str| {
        let p = t.path().join(name);
        std::fs::write(&p, body).unwrap();
        msys(&p)
    };
    let index = write(
        "index.yaml",
        "packets:\n  - packet_id: one-row\n    order: 1-aaaa\n    status: ready\n    title: the row\n",
    );
    let json = write("a.json", "{\"k\":\"v7\"}\n");
    let lua = write("a.lua", "verdict.emit(\"ok:msys-script\", 0)\n");

    let (code, out) = plan(&["--index", &index, "field-get", "one-row", "title"]);
    assert_eq!((code, out.trim()), (Some(0), "the row"));
    let (code, out) = plan(&["json", "get", ".k", &json]);
    assert!(code == Some(0) && out.contains("v7"), "{code:?} {out}");
    let (code, out) = plan(&["script", "run", &lua]);
    assert!(
        code == Some(0) && out.contains("ok:msys-script"),
        "{code:?} {out}"
    );
}
