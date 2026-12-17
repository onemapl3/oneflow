// Plain hashtags after the required text. Never shorten the caption to make a tag fit.
function plainTopics(body, tags, separator, fits) {
  const names = [...new Set(tags.map(t => String(t).replace(/^#+/, "").replace(/\s+/g, "")).filter(Boolean))];
  const added = [];
  let text = body;
  for (const name of names) {
    const next = text + (added.length ? " " : body ? separator : "") + "#" + name;
    if (name.includes("#") || added.length >= 5 || !fits(next)) continue;
    added.push(name);
    text = next;
  }
  return { text, names, added };
}

// Only complete tags may disappear. Reject stray text, reordered tags and partial matches.
function plainTopicNote(body, readBack, names, added, normalize) {
  if (readBack == null) return null;
  const actual = normalize(readBack);
  const required = normalize(body);
  if (!actual.startsWith(required)) return null;
  const tail = actual.slice(required.length);
  if (tail && !tail.startsWith("#")) return null;
  const kept = tail.split("#").slice(1);
  let index = 0;
  for (const tag of kept) {
    index = added.indexOf(tag, index);
    if (index < 0) return null;
    index++;
  }
  const missed = names.filter(name => !kept.includes(name));
  return missed.length ? "。话题没选上，已跳过：" + missed.map(t => "#" + t).join("、") : "";
}
