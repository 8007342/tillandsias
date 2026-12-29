// @trace order:2753-q6mt
// In-forge aggregate throughput (2753-q6mt). Distinct prompts, N concurrent,
// ROUNDS rounds. Usage: node scripts/bench-forge-parallelism.mjs <label> <chat url> <model> [concs]
const [label, url, model, concs = "1,2,4"] = process.argv.slice(2);
const ROUNDS = Number(process.env.ROUNDS || 4), MAX = Number(process.env.MAX_TOKENS || 64);
const TOPICS = ["rivers", "volcanoes", "glaciers", "deserts", "forests", "islands", "caves", "reefs",
  "storms", "comets", "bridges", "castles", "markets", "harbours", "orchards", "lighthouses"];
let seq = 0;
async function one() {
  const n = seq++;
  const t0 = Date.now();
  const r = await fetch(url, { method: "POST", headers: { "content-type": "application/json" },
    body: JSON.stringify({ model, max_tokens: MAX, temperature: 0, stream: false,
      messages: [{ role: "user", content: `Request ${n}-${t0}: write a short paragraph about ${TOPICS[n % TOPICS.length]}.` }] }) });
  const text = await r.text();
  let b = {}; try { b = JSON.parse(text); } catch {}
  const tok = r.ok ? Number(b.usage?.completion_tokens || 0) : 0;
  return { ms: Date.now() - t0, status: r.status, tok, served: r.headers.get("x-local-route-model") || b.model || "-",
    why: tok ? "" : (b.error?.message || b.choices?.[0]?.message?.content || text).slice(0, 140) };
}
const median = a => a.sort((x, y) => x - y)[Math.floor(a.length / 2)];
const w = await one();
console.log(`${label} warm-up status=${w.status} tok=${w.tok} served=${w.served} ${w.why}`);
for (const c of concs.split(",").map(Number)) {
  const all = []; const t0 = Date.now();
  for (let i = 0; i < ROUNDS; i++) all.push(...await Promise.all(Array.from({ length: c }, one)));
  const secs = (Date.now() - t0) / 1000;
  const good = all.filter(x => x.tok > 0), bad = all.filter(x => !(x.tok > 0));
  const codes = {}; for (const x of all) codes[x.status] = (codes[x.status] || 0) + 1;
  console.log(`${label} conc=${c} agg_tok/s=${(good.reduce((s, x) => s + x.tok, 0) / secs).toFixed(1)} ` +
    `p50=${good.length ? (median(good.map(x => x.ms)) / 1000).toFixed(2) : "-"}s ok=${good.length}/${all.length} ` +
    `status=${JSON.stringify(codes)} served=${[...new Set(good.map(x => x.served))].join("+")}${bad.length ? " first_failure=" + bad[0].why : ""}`);
}
