//! ORDER 2969-ipyh. The binary embeds the files of `hooks/` and `lua/` and
//! `capabilities.txt`. The validator surface has to change when one of them
//! does, or a binary with old embedded Lua still reads as current.

use std::path::Path;
use std::process::Command;

fn surface(root: &Path) -> String {
    let o = Command::new(env!("CARGO_BIN_EXE_tillandsias-plan"))
        .args(["validator-surface-hash", "--current"])
        .current_dir(root)
        .env("TILLANDSIAS_SURFACE_ROOT", root)
        .output()
        .unwrap();
    assert!(o.status.success(), "{o:?}");
    String::from_utf8(o.stdout).unwrap().trim().to_string()
}

#[test]
fn a_change_to_any_embedded_file_changes_the_surface() {
    // cargo runs a test in its package's root
    let mut embedded = vec!["capabilities.txt".to_string()];
    for dir in ["hooks", "lua"] {
        for e in std::fs::read_dir(dir).unwrap() {
            let name = e.unwrap().file_name().into_string().unwrap();
            embedded.push(format!("{dir}/{name}"));
        }
    }
    assert!(embedded.len() >= 10, "{embedded:?}");

    let t = tempfile::tempdir().unwrap();
    let krate = t.path().join("crates/tillandsias-plan");
    for dir in ["hooks", "lua"] {
        std::fs::create_dir_all(krate.join(dir)).unwrap();
    }
    std::fs::copy(
        "validator-surface.manifest",
        krate.join("validator-surface.manifest"),
    )
    .unwrap();
    for f in &embedded {
        std::fs::copy(f, krate.join(f)).unwrap();
    }

    // the binary takes a directory for a checkout only with a .git in it
    std::fs::write(t.path().join(".git"), "gitdir: /nowhere\n").unwrap();

    let before = surface(t.path());
    let manifest = krate.join("validator-surface.manifest");
    let list = std::fs::read_to_string(&manifest).unwrap();
    std::fs::write(&manifest, format!("{list}\nfile no-such-file\n")).unwrap();
    assert_ne!(
        surface(t.path()),
        before,
        "the scratch checkout is not what is hashed"
    );
    std::fs::write(&manifest, list).unwrap();

    let unseen: Vec<&String> = embedded
        .iter()
        .filter(|f| {
            let p = krate.join(f);
            let was = std::fs::read(&p).unwrap();
            std::fs::write(&p, [&was[..], b"\n-- changed\n"].concat()).unwrap();
            let same = surface(t.path()) == before;
            std::fs::write(&p, was).unwrap();
            same
        })
        .collect();
    assert!(unseen.is_empty(), "not in the surface: {unseen:?}");
    assert_eq!(surface(t.path()), before);
}
