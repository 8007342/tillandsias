//! Order 2996-8ddx. `score-checks` gives a score only for input it can score.
//!
//! A failed check must never disappear from the answer, so every input that is
//! ambiguous, overflows or measures nothing exits 2 with a verdict naming the
//! cause and prints no score. Red on trunk b72c2b469, where each refusal
//! below exited 0 with `"regime":"monotone"`.
// @trace order:2996-8ddx, order:977-j6qu

use std::io::Write;
use std::process::{Command, Stdio};

fn score(input: &[u8]) -> (i32, String, String) {
    let mut child = Command::new(env!("CARGO_BIN_EXE_tillandsias-plan"))
        .arg("score-checks")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("the plan binary starts");
    let mut stdin = child.stdin.take().expect("stdin is piped");
    stdin.write_all(input).expect("the input is written");
    drop(stdin);
    let out = child.wait_with_output().expect("the plan binary ends");
    (
        out.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&out.stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

#[track_caller]
fn refused(input: &[u8], verdict: &str) {
    let shown = String::from_utf8_lossy(input).into_owned();
    let (code, out, err) = score(input);
    assert_eq!(code, 2, "{shown:?} must be refused, got {out}{err}");
    assert_eq!(out, "", "a refusal prints no score for {shown:?}");
    assert!(err.starts_with(verdict), "{shown:?}: {err}");
}

#[test]
fn valid_input_scores_as_before() {
    for (input, want) in [
        (
            "a 1 pass\nb 2 fail\n",
            r#"{"earned":1,"denominator":3,"residual":2,"regime":"monotone"}"#,
        ),
        (
            "\n  a   100  pass  \r\n\nb 60 pass",
            r#"{"earned":160,"denominator":160,"residual":0,"regime":"monotone"}"#,
        ),
        (
            "a 18446744073709551615 pass\n",
            r#"{"earned":18446744073709551615,"denominator":18446744073709551615,"residual":0,"regime":"monotone"}"#,
        ),
    ] {
        assert_eq!(
            score(input.as_bytes()),
            (0, format!("{want}\n"), String::new())
        );
    }
}

#[test]
fn weights_that_overflow_are_refused() {
    refused(
        b"a 18446744073709551615 pass\nb 1 pass\n",
        "blocked:score-checks:weight-overflow",
    );
    refused(
        b"a 9223372036854775808 pass\nb 9223372036854775808 fail\n",
        "blocked:score-checks:weight-overflow",
    );
}

#[test]
fn a_verdict_other_than_pass_or_fail_is_malformed() {
    for word in ["maybe", "PASS", "Pass", "passed", "skip", "tombstone"] {
        refused(
            format!("a 1 {word}\n").as_bytes(),
            "blocked:score-checks:malformed-input:1 ",
        );
    }
}

#[test]
fn a_repeated_id_is_refused_whichever_line_comes_first() {
    for input in [
        "a 1 pass\na 1 fail\n",
        "a 1 fail\na 1 pass\n",
        "a 1 pass\na 5 pass\n",
        "a 1 pass\nb 1 fail\nb 2 fail\n",
    ] {
        refused(input.as_bytes(), "blocked:score-checks:duplicate-id:");
    }
}

#[test]
fn a_weight_of_zero_is_refused_because_it_hides_a_failure() {
    refused(
        b"a 1 pass\nb 0 fail\n",
        "blocked:score-checks:zero-weight:b",
    );
    refused(b"a 0 pass\n", "blocked:score-checks:zero-weight:a");
}

#[test]
fn nothing_measured_is_not_a_score() {
    for input in ["", "\n", " \n\t\n"] {
        refused(input.as_bytes(), "unmeasured:score-checks:no-checks");
    }
}

/// The old reader stopped at the first bad byte and scored the lines before it.
#[test]
fn a_line_that_is_not_text_does_not_hide_the_lines_after_it() {
    refused(
        b"a 1 pass\nb\xff 5 fail\nc 9 fail\n",
        "blocked:score-checks:malformed-input:1 ",
    );
}

#[test]
fn malformed_lines_are_still_refused_and_counted() {
    refused(
        b"a 1\nb -1 pass\nc 1 pass extra\nd 1 pass\n",
        "blocked:score-checks:malformed-input:3 ",
    );
}
