const fitBare = (s) => String(s || "").replace(/^#+/, "").replace(/\s+/g, "").toLowerCase();
const FIT_KEY = await (async () => {
  try { return D.model?.keyFile ? (await (await import("node:fs/promises")).readFile(D.model.keyFile, "utf8")).trim() : ""; } catch { return ""; }
})();
// There is a model to ask.
const FIT_MODEL = Boolean(D.model?.address && D.model?.model && FIT_KEY);
const FIT_MOST = 5;
const FIT_SECONDS = 30;
const FIT_RULES = (n, activity) => `你替发帖的人从平台列出的话题里挑几个带上，像认真发帖的人自己挑那样，只要贴切的：
- 贴切：话题说的就是这篇讲的事、地方、人、东西或季节。
- 不要：只是字面相同、意思不相干的（「随风飘动的蓝丝带」不带「随风」「飘动」；叫「王子」的狗不带「小王子」）；别的城市、人、季节；帖子没讲的题材和服务（写真、婚纱、穿搭、攻略、教程、探店、好物、团购、约拍之类）；只是沾边、不贴切的（比如讲枫叶的不带「季节限定」「周末好去处」）；和帖子自己的话题意思重复的。
- 拿不准就不要。最多 ${n} 个，一般两三个就够，宁少勿滥。
picks 只从候选里原样抄，最贴切的在前；没有贴切的就回空列表。` + (activity ? `
activity：活动讲的正是这篇的内容时，从活动里原样抄一个名字；卖货、品牌、征集、直播、播客这类，或拿不准，回空字符串。` : "");

// { topics: the suggestions to take, best first; activity: a 活动's name or ""; note: why none were asked for, or "" }.
// `theirs`: the suggested names (no #); `acts`: 小红书's 活动 ({name, about}), null where the platform has none.
async function fitAsk(post, theirs, acts = null) {
  const none = (note) => ({ topics: [], activity: "", note });
  if (!FIT_MODEL) return none("没有设置模型，没加推荐话题");
  const own = (post.tags || []).map(fitBare);
  const most = Math.min(FIT_MOST, 10 - own.length);
  const offered = theirs.filter((t) => !own.includes(fitBare(t)));
  const events = (acts || []).slice(0, 100);
  if (most <= 0 || (!offered.length && !events.length)) return none("");
  const lines = [`标题：${post.title || ""}`, `正文：${post.body || ""}`,
    own.length && `帖子自己的话题：${(post.tags || []).join("、")}`, post.place && `地点：${post.place}`].filter(Boolean);
  let text = `${lines.join("\n")}\n\n候选话题（平台列出的顺序）：\n${offered.join("\n")}`;
  if (acts) text += `\n\n活动（平台列出的）：\n${events.map((a) => a.about ? `${a.name}｜${String(a.about).slice(0, 40)}` : a.name).join("\n")}`;
  const properties = { picks: { type: "array", items: { type: "string" } }, ...(acts ? { activity: { type: "string" } } : {}) };
  const body = {
    model: D.model.model, instructions: FIT_RULES(most, Boolean(acts)),
    input: [{ role: "user", content: [{ type: "input_text", text }] }],
    reasoning: { effort: "low" },
    text: { format: { type: "json_schema", name: "topic_pick", strict: true,
      schema: { type: "object", additionalProperties: false, required: Object.keys(properties), properties } } },
    stream: true, store: false,
  };
  const started = Date.now();
  const stop = new AbortController();
  const timer = setTimeout(() => stop.abort(), FIT_SECONDS * 1000);
  let raw = "";
  try {
    const r = await fetch(`${String(D.model.address).replace(/\/+$/, "")}/responses`, {
      method: "POST", signal: stop.signal, body: JSON.stringify(body),
      headers: { Authorization: `Bearer ${FIT_KEY}`, "Content-Type": "application/json", Accept: "text/event-stream" },
    });
    if (!r.ok) {
      console.error(`推荐话题：模型回 HTTP ${r.status}`);
      return none("模型没有回复，没加推荐话题");
    }
    raw = await r.text();
  } catch (e) {
    console.error(`推荐话题：${e.name === "AbortError" ? `${FIT_SECONDS} 秒没回` : e.message}`);
    return none(e.name === "AbortError" ? `模型 ${FIT_SECONDS} 秒没有回复，没加推荐话题` : "连不上模型，没加推荐话题");
  } finally {
    clearTimeout(timer);
  }
  // The streamed reply: its text deltas, and the finished response (with its usage).
  let said = "", done = null;
  for (const line of raw.split("\n")) {
    if (!line.startsWith("data:")) continue;
    let ev;
    try { ev = JSON.parse(line.slice(5).trim() || "{}"); } catch { continue; }
    if (ev.type === "response.output_text.delta") said += ev.delta || "";
    if (ev.type === "response.completed") done = ev.response || {};
  }
  if (!said && done) said = (done.output || []).filter((o) => o.type === "message").flatMap((o) => o.content || []).map((c) => c.text || "").join("");
  let got;
  try { got = JSON.parse(said); } catch { got = null; }
  const u = done?.usage || {};
  console.error(`推荐话题：问了一次模型，${((Date.now() - started) / 1000).toFixed(1)} 秒，输入 ${u.input_tokens ?? "?"}、输出 ${u.output_tokens ?? "?"} token`);
  if (!got || !Array.isArray(got.picks)) return none("模型的回复读不懂，没加推荐话题");
  const topics = [...new Set(got.picks.map(String))].filter((t) => offered.includes(t)).slice(0, most);
  const activity = acts && events.some((a) => a.name === got.activity) ? got.activity : "";
  return { topics, activity, note: "" };
}

// Compare with the final chips, including names left out by the platform's limit.
function skippedTopicNote(own, recommendations, selected) {
  const seen = new Set(selected.map(fitBare));
  const missed = [];
  for (const name of [...own, ...recommendations]) {
    const key = fitBare(name);
    if (!key || seen.has(key)) continue;
    seen.add(key);
    missed.push("#" + name);
  }
  return missed.length ? "。话题没选上，已跳过：" + missed.join("、") : "";
}

// A row can disappear between the lookup and click. Still read back the editor: the click may have landed.
function topicActionFailed(error) {
  if (/permission prompt|now controls|TASK_SPACE_NAME_IN_USE/i.test(String(error))) throw error;
}
