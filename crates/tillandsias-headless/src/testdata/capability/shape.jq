# The CAP shape gate (order 2686-wvip). Prints "ok" or "bad:<reason>".
# A data check, not part of CAP: CAP itself never carries code.
def required: ["schema_version","epoch","observed_at","max_age_secs","scope","profile","accel","roles","models","max_loaded","versions","capabilities"];
def caps: ["local_chat","local_experts","embed","vision","image","tts","transcribe","music","cloud"];
if (keys - required) != [] then "bad:extra-field:\(keys - required)"
elif (required - keys) != [] then "bad:missing-field:\(required - keys)"
elif ([paths | map(tostring) | join(".") | select(test("resid|warm|loaded_now"; "i"))] | length) > 0 then "bad:residency-field"
elif ([.. | strings | select(test("function|return |=>|require\\(|os\\.|eval|\\$\\(|`|<script|\\bend\\b"))] | length) > 0 then "bad:code-in-field"
elif (.capabilities | keys | sort) != (caps | sort) then "bad:capability-set"
elif ([.capabilities[] | type] | unique) != ["boolean"] then "bad:capability-not-boolean"
elif (.epoch | type) != "number" or .epoch < 1 then "bad:epoch"
elif (.max_age_secs | type) != "number" or .max_age_secs < 1 then "bad:max-age"
elif ([.models[] | (.ctx|type), (.synth_refusal_floor|type), (.fat|type)] | unique - ["number","boolean"]) != [] then "bad:model-field"
else "ok" end
