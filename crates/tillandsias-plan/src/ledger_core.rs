//! The ledger core: one grading function for every project.
//!
//! A ledger is a list of items. Each has a weight, a credit that a plug-in
//! decided, and the ids of the items it depends on. The core adds up
//! `weight × effective credit` and compares two consecutive ledgers. It knows
//! nothing about specs or about Lean.
//!
//! The model is `lean/Ledger/Core.lean` in 8007342/lean at d6f458e, with its
//! theorems and its design (`openspec/changes/proof-provenance/ledger-core.md`).
//! Each function here names the definition it follows. The theorems are about
//! that model; what ties this code to it are the tests in `ledger_core_tests.rs`:
//! the model's own vectors, its theorems as properties, and cases that Lean
//! itself checks.
//!
//! Nothing prints this yet. The names a reader would see (`donors`,
//! `largest_open`, the regimes) are library names until a command shows them.
//!
//! @trace order:3000-9n9t

use std::collections::{HashMap, HashSet};

/// Fixed point: a credit of `SCALE` is 1.0 (`scale`).
pub const SCALE: u64 = 1000;

/// One item (`Item`). `seen` is the hash of the content the evidence was run
/// against, `hash` that of the content now.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Item {
    pub id: String,
    pub hash: String,
    pub seen: String,
    pub weight: u64,
    pub credit: u64,
    pub deps: Vec<String>,
}

impl Item {
    /// The credit the core accepts: clamped, and 0 when the evidence is for
    /// other content (`cred`).
    pub fn accepted_credit(&self) -> u64 {
        if self.seen == self.hash {
            self.credit.min(SCALE)
        } else {
            0
        }
    }
}

/// Why a ledger has no score (`Reject`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reject {
    ZeroWeight,
    DuplicateId,
    UnknownDependency,
    Overflow,
}

/// `Verdict`. `earned` is in units of weight/1000: the percentage is
/// `earned / (total × 1000)`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    Unmeasured,
    Rejected(Reject),
    Scored { earned: u64, total: u64 },
}

/// How a ledger relates to the one before it (`Regime`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Regime {
    Same,
    Refined,
    Replanned,
    Unmeasured,
}

/// An item of the earlier ledger that has less weight now. A dropped item has
/// `after` 0.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Donor {
    pub id: String,
    pub before: u64,
    pub after: u64,
}

/// `Report`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Report {
    pub verdict: Verdict,
    pub regime: Regime,
    /// Weight of the heaviest item that is not at full effective credit.
    pub largest_open: u64,
    /// In the earlier ledger's order.
    pub donors: Vec<Donor>,
}

/// Why a line was refused (`ParseError`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ParseError {
    FieldCount,
    BadId,
    BadHash,
    BadNumber,
    CreditRange,
}

/// A ledger that passed the strict input rules, with what every later question
/// needs. Ids are unique here, so a map lookup is the model's `find`.
struct Checked<'a> {
    items: &'a [Item],
    at: HashMap<&'a str, usize>,
    /// Effective credit by position (`eff`).
    eff: Vec<u64>,
    total: u64,
}

impl<'a> Checked<'a> {
    /// `wf`, `reason` and the 64-bit bound. The model reads the newest line
    /// first, so with several faults the LAST faulty line names the refusal.
    fn new(items: &'a [Item]) -> Result<Self, Reject> {
        let mut at: HashMap<&str, usize> = HashMap::with_capacity(items.len());
        let mut fault = None;
        for (i, it) in items.iter().enumerate() {
            if it.weight == 0 {
                fault = Some(Reject::ZeroWeight);
            } else if at.contains_key(it.id.as_str()) {
                fault = Some(Reject::DuplicateId);
            } else if !it.deps.iter().all(|d| at.contains_key(d.as_str())) {
                fault = Some(Reject::UnknownDependency);
            }
            at.entry(it.id.as_str()).or_insert(i);
        }
        if let Some(why) = fault {
            return Err(why);
        }
        let total: u128 = items.iter().map(|it| u128::from(it.weight)).sum();
        let total = u64::try_from(total).map_err(|_| Reject::Overflow)?;
        total.checked_mul(SCALE).ok_or(Reject::Overflow)?;

        // Every dependency is an earlier line, so one pass in input order is enough.
        let mut eff: Vec<u64> = Vec::with_capacity(items.len());
        for it in items {
            let own = it
                .deps
                .iter()
                .map(|d| eff[at[d.as_str()]])
                .fold(it.accepted_credit(), u64::min);
            eff.push(own);
        }
        Ok(Self {
            items,
            at,
            eff,
            total,
        })
    }

    /// `earned`: a sum over items, so a shared item counts once. It is at most
    /// `total × SCALE`, which fits (`earned_le`).
    fn earned(&self) -> u64 {
        self.items
            .iter()
            .zip(&self.eff)
            .map(|(it, eff)| it.weight * eff)
            .sum()
    }

    fn find(&self, id: &str) -> Option<&'a Item> {
        self.at.get(id).map(|&i| &self.items[i])
    }

    fn has(&self, id: &str) -> bool {
        self.at.contains_key(id)
    }

    /// `wt`: 0 for an item that is not there.
    fn weight(&self, id: &str) -> u64 {
        self.find(id).map_or(0, |it| it.weight)
    }

    fn largest_open(&self) -> u64 {
        self.items
            .iter()
            .zip(&self.eff)
            .filter(|(_, eff)| **eff < SCALE)
            .map(|(it, _)| it.weight)
            .max()
            .unwrap_or(0)
    }
}

/// `valid`: strict input that is not empty.
fn valid(items: &[Item]) -> Option<Checked<'_>> {
    if items.is_empty() {
        return None;
    }
    Checked::new(items).ok()
}

/// `twin`: an item with the same id, hash, weight and dependencies.
fn has_twin(l: &Checked, x: &Item) -> bool {
    l.find(&x.id)
        .is_some_and(|y| y.hash == x.hash && y.weight == x.weight && y.deps == x.deps)
}

/// `keeps`: the earlier item `x` is still there, has lost no dependency, and
/// has the same weight, or a smaller one if it was earning nothing.
fn keeps(p: &Checked, cur: &Checked, x: &Item) -> bool {
    cur.find(&x.id).is_some_and(|y| {
        x.deps.iter().all(|d| y.deps.contains(d))
            && (y.weight == x.weight || (y.weight < x.weight && p.eff[p.at[x.id.as_str()]] == 0))
    })
}

/// `donors`.
fn donors(p: &Checked, cur: &Checked) -> Vec<Donor> {
    p.items
        .iter()
        .map(|x| Donor {
            id: x.id.clone(),
            before: x.weight,
            after: cur.weight(&x.id),
        })
        .filter(|d| d.after < d.before)
        .collect()
}

/// `under`: the new items below `id`, reached through new items only.
fn under<'a>(p: &Checked, cur: &Checked<'a>, id: &str) -> HashSet<&'a str> {
    let mut seen = HashSet::new();
    let mut todo: Vec<&Item> = cur.find(id).into_iter().collect();
    while let Some(it) = todo.pop() {
        for d in &it.deps {
            if !p.has(d) && seen.insert(d.as_str()) {
                todo.extend(cur.find(d));
            }
        }
    }
    seen
}

/// `funded`: no donor gave up more weight than the new items below it hold, and
/// every new item is below some donor.
fn funded(p: &Checked, cur: &Checked) -> bool {
    let mut paid_for: HashSet<&str> = HashSet::new();
    for d in donors(p, cur) {
        let below = under(p, cur, &d.id);
        // At most the total, so the sum fits.
        let held: u64 = below.iter().map(|id| cur.weight(id)).sum();
        if d.before - d.after > held {
            return false;
        }
        paid_for.extend(below);
    }
    cur.items
        .iter()
        .all(|y| p.has(&y.id) || paid_for.contains(y.id.as_str()))
}

/// `newOpen`: every new item arrives with no accepted credit.
fn new_items_open(p: &Checked, cur: &Checked) -> bool {
    cur.items
        .iter()
        .all(|y| p.has(&y.id) || y.accepted_credit() == 0)
}

fn compare(p: &Checked, cur: &Checked) -> Regime {
    if p.items.iter().all(|x| has_twin(cur, x)) && cur.items.iter().all(|y| has_twin(p, y)) {
        Regime::Same
    } else if p.total == cur.total
        && p.items.iter().all(|x| keeps(p, cur, x))
        && new_items_open(p, cur)
        && funded(p, cur)
    {
        Regime::Refined
    } else {
        Regime::Replanned
    }
}

/// Score a ledger and compare it with the one before it (`report`). Items are
/// in input order: an item may depend only on earlier ones.
pub fn report(prev: Option<&[Item]>, cur: &[Item]) -> Report {
    let mut out = Report {
        verdict: Verdict::Unmeasured,
        regime: Regime::Unmeasured,
        largest_open: 0,
        donors: Vec::new(),
    };
    if cur.is_empty() {
        return out;
    }
    let c = match Checked::new(cur) {
        Ok(c) => c,
        Err(why) => {
            out.verdict = Verdict::Rejected(why);
            return out;
        }
    };
    out.verdict = Verdict::Scored {
        earned: c.earned(),
        total: c.total,
    };
    out.largest_open = c.largest_open();
    if let Some(p) = prev.and_then(valid) {
        out.regime = compare(&p, &c);
        out.donors = donors(&p, &c);
    }
    out
}

/// `validId`. The id `-` is refused: in the last field it means "none".
fn valid_id(s: &str) -> bool {
    (1..=96).contains(&s.len())
        && s != "-"
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'-'))
}

/// `validHash`. Lower case only, so that one hash has one spelling.
fn valid_hash(s: &str) -> bool {
    s.len() == 16 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// `parseNat`: 1 to 20 digits, below 2^64, no sign.
fn parse_number(s: &str) -> Option<u64> {
    if s.len() > 20 || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse().ok()
}

/// `parseLine`. The first failing check names the refusal, in this order.
fn parse_line(line: &str) -> Result<Item, ParseError> {
    let fields: Vec<&str> = line.split(' ').collect();
    let [id, hash, seen, weight, credit, deps] = fields[..] else {
        return Err(ParseError::FieldCount);
    };
    if !valid_id(id) {
        return Err(ParseError::BadId);
    }
    if !(valid_hash(hash) && valid_hash(seen)) {
        return Err(ParseError::BadHash);
    }
    let (Some(weight), Some(credit)) = (parse_number(weight), parse_number(credit)) else {
        return Err(ParseError::BadNumber);
    };
    if credit > SCALE {
        return Err(ParseError::CreditRange);
    }
    let deps: Vec<String> = match deps {
        "-" => Vec::new(),
        list => list.split(',').map(str::to_string).collect(),
    };
    if !deps.iter().all(|d| valid_id(d)) {
        return Err(ParseError::BadId);
    }
    Ok(Item {
        id: id.to_string(),
        hash: hash.to_string(),
        seen: seen.to_string(),
        weight,
        credit,
        deps,
    })
}

/// Parse a ledger, one item per line: `<id> <hash> <seen> <weight> <credit>
/// <deps>` (`parse`). A refusal carries the 1-based line number; empty lines are
/// skipped but counted.
pub fn parse(text: &str) -> Result<Vec<Item>, (usize, ParseError)> {
    text.split('\n')
        .enumerate()
        .filter(|(_, line)| !line.is_empty())
        .map(|(i, line)| parse_line(line).map_err(|e| (i + 1, e)))
        .collect()
}

/// Text in, report out (`grade`). An earlier ledger that does not parse counts
/// as none.
pub fn grade(prev: Option<&str>, cur: &str) -> Result<Report, (usize, ParseError)> {
    let cur = parse(cur)?;
    let prev = prev.and_then(|t| parse(t).ok());
    Ok(report(prev.as_deref(), &cur))
}

#[cfg(test)]
#[path = "ledger_core_tests.rs"]
mod tests;
