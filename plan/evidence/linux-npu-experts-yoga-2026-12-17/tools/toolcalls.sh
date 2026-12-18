#!/bin/bash
# toolcalls.sh <model> <dir> <extra-json>: one request per case in <dir>/cases.tsv; writes <dir>/calls-<model>.jsonl
M="$1"; D="$2"; X="${3:-{\}}"; OUT="$D/calls-$M.jsonl"; : > "$OUT"
SYS="You are a coding agent in a repository. Use a tool when it helps; answer directly otherwise."
while IFS=$'\t' read -r id tool key want text; do
  jq -nc --arg m "$M" --arg s "$SYS" --arg t "$text" --slurpfile tools "$D/tools.json" --argjson x "$X" \
    '{model:$m,temperature:0,max_tokens:256,tool_choice:"auto",tools:$tools[0],messages:[{role:"system",content:$s},{role:"user",content:$t}]} + $x' \
  | curl -sS -m 120 http://127.0.0.1:13399/api/v1/chat/completions -H 'content-type: application/json' -d @- -w '\n%{time_total}\n' > /tmp/claude-1000/s/795844025580/scratchpad/tc.txt
  secs=$(tail -1 /tmp/claude-1000/s/795844025580/scratchpad/tc.txt)
  head -n -1 /tmp/claude-1000/s/795844025580/scratchpad/tc.txt | jq -c --arg id "$id" --arg tool "$tool" --arg key "$key" --arg want "$want" --arg secs "$secs" '
    (.choices[0].message // {}) as $m | ($m.tool_calls // []) as $tc |
    ($tc[0].function.name // null) as $name |
    ($tc[0].function.arguments // null) as $raw |
    (try ($raw | if type=="string" then fromjson else . end) catch "PARSE_ERROR") as $args |
    {id:$id, expect:$tool, name:$name, args:$args, content:(($m.content // "")[0:200]), secs:($secs|tonumber),
     parse_ok: ($raw == null or ($args|type)=="object"),
     right: (if $tool=="NONE" then ($tc|length)==0
             else ($name==$tool and ($args|type)=="object" and ($args[$key]|type)=="string" and (($args[$key]|ascii_downcase)|contains($want|ascii_downcase))) end)}' >> "$OUT" \
  || echo "{\"id\":\"$id\",\"error\":\"unparseable reply\",\"right\":false,\"parse_ok\":false}" >> "$OUT"
done < "$D/cases.tsv"
jq -s --arg m "$M" '"\($m) right=\(map(select(.right))|length)/\(length) parse_failures=\(map(select(.parse_ok|not))|length) p90=\(map(.secs // 0)|sort|.[(length*0.9|floor)])"' -r "$OUT"
