//! Tests of the ledger core against its Lean model (see `ledger_core.rs`).

use super::*;
use std::fmt::Write as _;

const Z: &str = "0000000000000000";
const H7: &str = "0000000000000007";
const H8: &str = "00000000000000a8";

fn lh(id: &str, hash: &str, seen: &str, weight: u64, credit: u64, deps: &str) -> String {
    format!("{id} {hash} {seen} {weight} {credit} {deps}\n")
}

fn ln(id: &str, weight: u64, credit: u64, deps: &str) -> String {
    lh(id, Z, Z, weight, credit, deps)
}

fn z(line: &str) -> String {
    line.replace("{Z}", Z)
}

fn before() -> String {
    lh("lemma", H7, H7, 1000, 1000, "-") + &ln("thm", 1000, 1000, "lemma")
}

fn changed() -> String {
    lh("lemma", H8, H7, 1000, 1000, "-") + &ln("thm", 1000, 1000, "lemma")
}

fn rerun() -> String {
    lh("lemma", H8, H8, 1000, 1000, "-") + &ln("thm", 1000, 1000, "lemma")
}

type Case = (
    Option<String>,
    String,
    Verdict,
    Regime,
    u64,
    &'static [(&'static str, u64, u64)],
);

/// The `gradeOk` lines of section 14 of the model, in its order.
#[test]
fn the_models_report_vectors_hold() {
    let cases: &[Case] = &[
        (
            None,
            "".to_string(),
            Verdict::Unmeasured,
            Regime::Unmeasured,
            0,
            &[],
        ),
        (
            None,
            "\n\n".to_string(),
            Verdict::Unmeasured,
            Regime::Unmeasured,
            0,
            &[],
        ),
        (
            None,
            [ln("a", 1, 1000, "-"), ln("a", 1, 0, "-")].concat(),
            Verdict::Rejected(Reject::DuplicateId),
            Regime::Unmeasured,
            0,
            &[],
        ),
        (
            None,
            ln("a", 0, 1000, "-"),
            Verdict::Rejected(Reject::ZeroWeight),
            Regime::Unmeasured,
            0,
            &[],
        ),
        (
            None,
            ln("a", 1, 1000, "b"),
            Verdict::Rejected(Reject::UnknownDependency),
            Regime::Unmeasured,
            0,
            &[],
        ),
        (
            None,
            ln("a", 1, 1000, "a"),
            Verdict::Rejected(Reject::UnknownDependency),
            Regime::Unmeasured,
            0,
            &[],
        ),
        (
            None,
            [ln("b", 1, 1000, "a"), ln("a", 1, 1000, "-")].concat(),
            Verdict::Rejected(Reject::UnknownDependency),
            Regime::Unmeasured,
            0,
            &[],
        ),
        (
            None,
            ln("a", 18446744073709552, 1000, "-"),
            Verdict::Rejected(Reject::Overflow),
            Regime::Unmeasured,
            0,
            &[],
        ),
        (
            None,
            ln("a", 18446744073709551, 1000, "-"),
            Verdict::Scored {
                earned: 18446744073709551000,
                total: 18446744073709551,
            },
            Regime::Unmeasured,
            0,
            &[],
        ),
        (
            None,
            ln("podman-orchestration.R3", 1500, 1000, "-"),
            Verdict::Scored {
                earned: 1500000,
                total: 1500,
            },
            Regime::Unmeasured,
            0,
            &[],
        ),
        (
            None,
            [
                ln("a", 1500, 1000, "-"),
                ln("b", 2000, 400, "a"),
                ln("c", 500, 1000, "b"),
            ]
            .concat(),
            Verdict::Scored {
                earned: 2500000,
                total: 4000,
            },
            Regime::Unmeasured,
            2000,
            &[],
        ),
        (
            None,
            [
                ln("d", 1000, 0, "-"),
                ln("b", 1000, 1000, "d"),
                ln("c", 1000, 1000, "d"),
                ln("a", 1000, 1000, "b,c"),
            ]
            .concat(),
            Verdict::Scored {
                earned: 0,
                total: 4000,
            },
            Regime::Unmeasured,
            1000,
            &[],
        ),
        (
            None,
            [
                ln("d", 1000, 1000, "-"),
                ln("b", 1000, 1000, "d"),
                ln("c", 1000, 1000, "d"),
                ln("a", 1000, 1000, "b,c"),
            ]
            .concat(),
            Verdict::Scored {
                earned: 4000000,
                total: 4000,
            },
            Regime::Unmeasured,
            0,
            &[],
        ),
        (
            None,
            [
                ln("a", 1000, 1000, "-"),
                "\n".to_string(),
                ln("b", 1000, 0, "a"),
            ]
            .concat(),
            Verdict::Scored {
                earned: 1000000,
                total: 2000,
            },
            Regime::Unmeasured,
            1000,
            &[],
        ),
        (
            None,
            before(),
            Verdict::Scored {
                earned: 2000000,
                total: 2000,
            },
            Regime::Unmeasured,
            0,
            &[],
        ),
        (
            Some(before()),
            changed(),
            Verdict::Scored {
                earned: 0,
                total: 2000,
            },
            Regime::Refined,
            1000,
            &[],
        ),
        (
            Some(changed()),
            rerun(),
            Verdict::Scored {
                earned: 2000000,
                total: 2000,
            },
            Regime::Same,
            0,
            &[],
        ),
        (
            Some(ln("a", 1, 0, "-")),
            ln("a", 1, 1000, "-"),
            Verdict::Scored {
                earned: 1000,
                total: 1,
            },
            Regime::Same,
            0,
            &[],
        ),
        (
            Some([ln("a", 1000, 1000, "-"), ln("b", 500, 0, "-")].concat()),
            [ln("b", 500, 0, "-"), ln("a", 1000, 1000, "-")].concat(),
            Verdict::Scored {
                earned: 1000000,
                total: 1500,
            },
            Regime::Same,
            500,
            &[],
        ),
        (
            Some(
                [
                    ln("a", 1000, 1000, "-"),
                    ln("b", 500, 0, "-"),
                    ln("c", 500, 0, "a,b"),
                ]
                .concat(),
            ),
            [
                ln("b", 500, 0, "-"),
                ln("a", 1000, 1000, "-"),
                ln("c", 500, 0, "a,b"),
            ]
            .concat(),
            Verdict::Scored {
                earned: 1000000,
                total: 2000,
            },
            Regime::Same,
            500,
            &[],
        ),
        (
            Some([ln("a", 1000, 1000, "-"), ln("b", 1000, 0, "a")].concat()),
            [
                ln("a", 1000, 1000, "-"),
                ln("c", 333, 0, "-"),
                ln("d", 333, 0, "a"),
                ln("b", 334, 0, "a,c,d"),
            ]
            .concat(),
            Verdict::Scored {
                earned: 1000000,
                total: 2000,
            },
            Regime::Refined,
            334,
            &[("b", 1000, 334)],
        ),
        (
            Some([ln("a", 1000, 0, "-"), ln("b", 1000, 0, "-")].concat()),
            [
                ln("c", 1000, 0, "-"),
                ln("a", 500, 0, "c"),
                ln("b", 500, 0, "c"),
            ]
            .concat(),
            Verdict::Scored {
                earned: 0,
                total: 2000,
            },
            Regime::Refined,
            1000,
            &[("a", 1000, 500), ("b", 1000, 500)],
        ),
        (
            Some(ln("a", 900, 0, "-")),
            [
                ln("c", 300, 0, "-"),
                ln("b", 300, 0, "c"),
                ln("a", 300, 0, "b"),
            ]
            .concat(),
            Verdict::Scored {
                earned: 0,
                total: 900,
            },
            Regime::Refined,
            300,
            &[("a", 900, 300)],
        ),
        (
            Some(ln("hard", 1000, 0, "-")),
            [ln("easy", 999, 1000, "-"), ln("hard", 1, 0, "easy")].concat(),
            Verdict::Scored {
                earned: 999000,
                total: 1000,
            },
            Regime::Replanned,
            1,
            &[("hard", 1000, 1)],
        ),
        (
            Some(ln("hard", 1000, 0, "-")),
            [ln("easy", 999, 1000, "-"), ln("hard", 1, 0, "-")].concat(),
            Verdict::Scored {
                earned: 999000,
                total: 1000,
            },
            Regime::Replanned,
            1,
            &[("hard", 1000, 1)],
        ),
        (
            Some(ln("hard", 1000, 0, "-")),
            [ln("easy", 999, 0, "-"), ln("hard", 1, 0, "-")].concat(),
            Verdict::Scored {
                earned: 0,
                total: 1000,
            },
            Regime::Replanned,
            999,
            &[("hard", 1000, 1)],
        ),
        (
            Some(ln("hard", 1000, 0, "-")),
            [ln("easy", 999, 0, "-"), ln("hard", 1, 0, "easy")].concat(),
            Verdict::Scored {
                earned: 0,
                total: 1000,
            },
            Regime::Refined,
            999,
            &[("hard", 1000, 1)],
        ),
        (
            Some([ln("easy", 999, 0, "-"), ln("hard", 1, 0, "easy")].concat()),
            [ln("easy", 999, 1000, "-"), ln("hard", 1, 0, "easy")].concat(),
            Verdict::Scored {
                earned: 999000,
                total: 1000,
            },
            Regime::Same,
            1,
            &[],
        ),
        (
            Some([ln("a", 1000, 0, "-"), ln("b", 1000, 0, "-")].concat()),
            [
                ln("c", 1000, 0, "-"),
                ln("a", 1, 0, "-"),
                ln("b", 999, 0, "c"),
            ]
            .concat(),
            Verdict::Scored {
                earned: 0,
                total: 2000,
            },
            Regime::Replanned,
            1000,
            &[("a", 1000, 1), ("b", 1000, 999)],
        ),
        (
            Some([ln("a", 1000, 1000, "-"), ln("b", 1000, 0, "-")].concat()),
            ln("a", 1000, 1000, "-"),
            Verdict::Scored {
                earned: 1000000,
                total: 1000,
            },
            Regime::Replanned,
            0,
            &[("b", 1000, 0)],
        ),
        (
            Some([ln("a", 1000, 1000, "-"), ln("b", 1000, 0, "-")].concat()),
            [ln("a", 1000, 1000, "-"), ln("c", 1000, 1000, "-")].concat(),
            Verdict::Scored {
                earned: 2000000,
                total: 2000,
            },
            Regime::Replanned,
            0,
            &[("b", 1000, 0)],
        ),
        (
            Some([ln("a", 900, 0, "-"), ln("b", 100, 0, "-")].concat()),
            [ln("a", 100, 0, "-"), ln("b", 900, 0, "-")].concat(),
            Verdict::Scored {
                earned: 0,
                total: 1000,
            },
            Regime::Replanned,
            900,
            &[("a", 900, 100)],
        ),
        (
            Some([ln("a", 1000, 0, "-"), ln("b", 1000, 1000, "a")].concat()),
            [ln("a", 1000, 0, "-"), ln("b", 1000, 1000, "-")].concat(),
            Verdict::Scored {
                earned: 1000000,
                total: 2000,
            },
            Regime::Replanned,
            1000,
            &[],
        ),
        (
            Some(ln("a", 1000, 1000, "-")),
            [ln("a", 500, 1000, "-"), ln("b", 500, 0, "-")].concat(),
            Verdict::Scored {
                earned: 500000,
                total: 1000,
            },
            Regime::Replanned,
            500,
            &[("a", 1000, 500)],
        ),
        (
            Some("".to_string()),
            ln("a", 1, 1000, "-"),
            Verdict::Scored {
                earned: 1000,
                total: 1,
            },
            Regime::Unmeasured,
            0,
            &[],
        ),
        (
            Some(ln("a", 0, 1000, "-")),
            ln("a", 1, 1000, "-"),
            Verdict::Scored {
                earned: 1000,
                total: 1,
            },
            Regime::Unmeasured,
            0,
            &[],
        ),
        (
            Some("garbage\n".to_string()),
            ln("a", 1, 1000, "-"),
            Verdict::Scored {
                earned: 1000,
                total: 1,
            },
            Regime::Unmeasured,
            0,
            &[],
        ),
    ];
    assert_eq!(cases.len(), 37);
    for (prev, cur, verdict, regime, largest_open, donors) in cases {
        let want = Report {
            verdict: *verdict,
            regime: *regime,
            largest_open: *largest_open,
            donors: donors
                .iter()
                .map(|&(id, before, after)| Donor {
                    id: id.to_string(),
                    before,
                    after,
                })
                .collect(),
        };
        assert_eq!(grade(prev.as_deref(), cur), Ok(want), "{prev:?} -> {cur:?}");
    }
}

/// The `parseError` lines of section 14 of the model, in its order.
#[test]
fn the_models_parse_vectors_hold() {
    let cases: &[(String, Option<(usize, ParseError)>)] = &[
        (ln("a", 1, 1000, "-"), None),
        (z("a {Z} {Z} 1 1000\n"), Some((1, ParseError::FieldCount))),
        (
            z("a {Z} {Z} 1 1000 - x\n"),
            Some((1, ParseError::FieldCount)),
        ),
        (
            z("a {Z} {Z}  1 1000 -\n"),
            Some((1, ParseError::FieldCount)),
        ),
        (
            z(" a {Z} {Z} 1 1000 -\n"),
            Some((1, ParseError::FieldCount)),
        ),
        (
            z("a {Z} {Z} 1 1000 - \n"),
            Some((1, ParseError::FieldCount)),
        ),
        (
            z("a\t{Z} {Z} 1 1000 -\n"),
            Some((1, ParseError::FieldCount)),
        ),
        (z("# a comment\n"), Some((1, ParseError::FieldCount))),
        (
            [
                ln("a", 1, 1000, "-"),
                "\n".to_string(),
                z("b {Z} 1 1000 -\n"),
            ]
            .concat(),
            Some((3, ParseError::FieldCount)),
        ),
        (ln("a/b", 1, 1000, "-"), Some((1, ParseError::BadId))),
        (ln("é", 1, 1000, "-"), Some((1, ParseError::BadId))),
        (ln("-", 1, 1000, "-"), Some((1, ParseError::BadId))),
        (ln(&"a".repeat(96), 1, 1000, "-"), None),
        (
            ln(&"a".repeat(97), 1, 1000, "-"),
            Some((1, ParseError::BadId)),
        ),
        (ln("a", 1, 1000, "b,"), Some((1, ParseError::BadId))),
        (ln("a", 1, 1000, "b,,c"), Some((1, ParseError::BadId))),
        (ln("a", 1, 1000, "b c"), Some((1, ParseError::FieldCount))),
        (z("a {Z} {Z} 1 1000 -\r\n"), Some((1, ParseError::BadId))),
        (
            lh("a", "000000000000000", Z, 1, 1000, "-"),
            Some((1, ParseError::BadHash)),
        ),
        (
            lh("a", Z, "00000000000000000", 1, 1000, "-"),
            Some((1, ParseError::BadHash)),
        ),
        (
            lh("a", "00000000000000AB", Z, 1, 1000, "-"),
            Some((1, ParseError::BadHash)),
        ),
        (
            lh("a", "000000000000000g", Z, 1, 1000, "-"),
            Some((1, ParseError::BadHash)),
        ),
        (
            lh("a/b", "xyz", Z, 1, 1000, "-"),
            Some((1, ParseError::BadId)),
        ),
        (z("a {Z} {Z} +1 1000 -\n"), Some((1, ParseError::BadNumber))),
        (z("a {Z} {Z} -1 1000 -\n"), Some((1, ParseError::BadNumber))),
        (
            z("a {Z} {Z} 1.5 1000 -\n"),
            Some((1, ParseError::BadNumber)),
        ),
        (z("a {Z} {Z} 1 0x10 -\n"), Some((1, ParseError::BadNumber))),
        (
            z("a {Z} {Z} 18446744073709551616 1000 -\n"),
            Some((1, ParseError::BadNumber)),
        ),
        (z("a {Z} {Z} 18446744073709551615 1000 -\n"), None),
        (z("a {Z} {Z} 007 1000 -\n"), None),
        (ln("a", 1, 1001, "-"), Some((1, ParseError::CreditRange))),
        (
            [ln("a", 1, 1000, "-"), ln("b", 1, 1500, "a")].concat(),
            Some((2, ParseError::CreditRange)),
        ),
    ];
    assert_eq!(cases.len(), 32);
    for (text, want) in cases {
        assert_eq!(parse(text).err(), *want, "{text:?}");
    }
}

/// xorshift64: the same cases on every run and host.
struct Rng(u64);

impl Rng {
    fn below(&mut self, n: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % n as u64) as usize
    }
    fn one_in(&mut self, n: usize) -> bool {
        self.below(n) == 0
    }
}

const HASHES: [&str; 2] = [Z, H8];

fn ledger(r: &mut Rng) -> Vec<Item> {
    let mut l: Vec<Item> = Vec::new();
    for i in 0..1 + r.below(5) {
        let deps = l
            .iter()
            .filter(|_| r.one_in(3))
            .map(|it| it.id.clone())
            .collect();
        l.push(Item {
            id: format!("i{i}"),
            hash: Z.to_string(),
            seen: HASHES[usize::from(r.one_in(6))].to_string(),
            weight: [1, 2, 3, 600][r.below(4)],
            credit: [0, 0, 400, 1000, 1000][r.below(5)],
            deps,
        });
    }
    l
}

/// One plausible edit: the steps a project really takes, and the tricks.
fn edit(r: &mut Rng, l: &mut Vec<Item>) {
    if l.is_empty() {
        return;
    }
    let i = r.below(l.len());
    match r.below(10) {
        0 => l[i].credit = 1000,
        1 => l[i].hash = H8.to_string(),
        2 => l[i].seen = l[i].hash.clone(),
        3 => {
            l.remove(i);
        }
        4 => l[i].weight = r.below(4) as u64,
        5 => {
            l[i].deps.pop();
        }
        6 if i + 1 < l.len() => l.swap(i, i + 1),
        // A split: new pieces before the item, which pays for them.
        _ => {
            let k = 1 + r.below(2);
            for n in 0..k {
                let id = format!("n{}", l.len());
                let part = l[i + n].weight / 3 + u64::from(r.one_in(8));
                let piece = Item {
                    id: id.clone(),
                    hash: Z.to_string(),
                    seen: Z.to_string(),
                    weight: part.max(1),
                    credit: if r.one_in(5) { 1000 } else { 0 },
                    deps: Vec::new(),
                };
                let donor = &mut l[i + n];
                donor.weight = donor.weight.saturating_sub(part.max(1));
                if !r.one_in(8) {
                    donor.deps.push(id);
                }
                l.insert(i, piece);
            }
        }
    }
}

fn cases(n: usize) -> Vec<(Vec<Item>, Vec<Item>)> {
    let mut r = Rng(0x2996_8ddc_0de5_eed1);
    (0..n)
        .map(|_| {
            let prev = ledger(&mut r);
            let mut cur = prev.clone();
            for _ in 0..r.below(4) {
                edit(&mut r, &mut cur);
            }
            (prev, cur)
        })
        .collect()
}

fn text(l: &[Item]) -> String {
    l.iter()
        .map(|it| {
            let deps = if it.deps.is_empty() {
                "-".to_string()
            } else {
                it.deps.join(",")
            };
            lh(&it.id, &it.hash, &it.seen, it.weight, it.credit, &deps)
        })
        .collect()
}

fn scored(l: &[Item]) -> Option<(u64, u64)> {
    match report(None, l).verdict {
        Verdict::Scored { earned, total } => Some((earned, total)),
        _ => None,
    }
}

/// The model's theorems, on cases that reach every regime.
#[test]
fn the_models_theorems_hold_on_random_ledgers() {
    let mut reached: HashMap<Regime, usize> = HashMap::new();
    for (prev, cur) in cases(20_000) {
        assert_eq!(parse(&text(&cur)).as_deref(), Ok(&cur[..]));
        let got = report(Some(&prev), &cur);
        *reached.entry(got.regime).or_default() += 1;
        let Some((earned, total)) = scored(&cur) else {
            assert_eq!(got.regime, Regime::Unmeasured);
            continue;
        };
        // earned_le, full_iff
        assert!(earned <= total * SCALE);
        let full = cur.iter().all(|it| it.accepted_credit() == SCALE);
        assert_eq!(earned == total * SCALE, full);
        assert_eq!(got.largest_open == 0, full);
        // earned_mono: full credit on one item never lowers the score
        for i in 0..cur.len() {
            let mut better = cur.clone();
            better[i].credit = SCALE;
            better[i].seen = better[i].hash.clone();
            assert!(scored(&better).is_some_and(|(e, t)| e >= earned && t == total));
        }
        // order_independent, regime_reorder: move one item as early as it can go
        for i in 1..cur.len() {
            if !cur[i].deps.contains(&cur[i - 1].id) {
                let mut moved = cur.clone();
                moved.swap(i - 1, i);
                assert_eq!(report(Some(&prev), &moved), got);
                assert_eq!(report(Some(&cur), &moved).regime, Regime::Same);
            }
        }
        let Some((earned_before, total_before)) = scored(&prev) else {
            continue;
        };
        if matches!(got.regime, Regime::Same | Regime::Refined) {
            // regime_total, regime_new_open, regime_no_gain
            assert_eq!(total, total_before);
            let old = |id: &str| prev.iter().find(|p| p.id == id);
            assert!(
                cur.iter()
                    .all(|y| old(&y.id).is_some() || y.accepted_credit() == 0)
            );
            let improved = cur
                .iter()
                .any(|y| old(&y.id).is_some_and(|p| y.accepted_credit() > p.accepted_credit()));
            assert!(improved || earned <= earned_before);
        }
    }
    for regime in [
        Regime::Same,
        Regime::Refined,
        Regime::Replanned,
        Regime::Unmeasured,
    ] {
        let n = reached.get(&regime).copied().unwrap_or(0);
        assert!(n >= 200, "{regime:?} reached {n} times: {reached:?}");
    }
}

fn lower_first(s: String) -> String {
    let mut c = s.chars();
    c.next()
        .map(|f| f.to_ascii_lowercase().to_string() + c.as_str())
        .unwrap_or_default()
}

/// Write cases for Lean to judge, as `#guard` lines that state this code's
/// answers. Append the file to the model's `Core.lean` and run `lean` on it:
/// a wrong answer fails.
///
///   TILLANDSIAS_LEDGER_LEAN_OUT=cases.lean cargo test -p tillandsias-plan \
///       --lib ledger_core -- --ignored
#[test]
#[ignore = "writes a file for Lean; see the comment"]
fn write_cases_for_lean() {
    let path = std::env::var("TILLANDSIAS_LEDGER_LEAN_OUT").expect("TILLANDSIAS_LEDGER_LEAN_OUT");
    let mut r = Rng(0x1ea4_0000_0000_0001);
    let mut out = String::from("\nnamespace Ledger\n");
    for (prev, cur) in cases(3000) {
        let (prev, mut cur) = (text(&prev), text(&cur));
        // One in four is damaged, for the parser.
        if r.one_in(4) && !cur.is_empty() {
            let at = r.below(cur.len());
            let with = ["", " ", "-", ",", "/", "A", "g", "9", "\n", "\t"][r.below(10)];
            cur.replace_range(at..=at, with);
        }
        match grade(Some(&prev), &cur) {
            Err((line, e)) => writeln!(
                out,
                "#guard parseError {cur:?} = some ({line}, .{})",
                lower_first(format!("{e:?}"))
            ),
            Ok(rep) => {
                let verdict = match rep.verdict {
                    Verdict::Unmeasured => ".unmeasured".to_string(),
                    Verdict::Rejected(why) => {
                        format!("(.rejected .{})", lower_first(format!("{why:?}")))
                    }
                    Verdict::Scored { earned, total } => format!("(.scored {earned} {total})"),
                };
                let donors: Vec<String> = rep
                    .donors
                    .iter()
                    .map(|d| format!("({:?}, {}, {})", d.id, d.before, d.after))
                    .collect();
                writeln!(
                    out,
                    "#guard gradeOk (some {prev:?}) {cur:?} = out {verdict} .{} {} [{}]",
                    lower_first(format!("{:?}", rep.regime)),
                    rep.largest_open,
                    donors.join(", ")
                )
            }
        }
        .expect("a String takes every write");
    }
    out.push_str("end Ledger\n");
    std::fs::write(&path, out).expect("the cases file is written");
}
