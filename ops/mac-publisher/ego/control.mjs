// One ownership check. Never open a space just to report a heartbeat.
const space = (await listTaskSpaces()).find(s => s.name === (typeof publisherSpace === "string" ? publisherSpace : "pubflow 发布"));
let state = "ready";
if (space?.ownership === "agentDelegatedToUser") {
  // A failed or interrupted takeover can end the ego process without returning to JS.
  console.log("ONEFLOW_CONTROL browser_in_use");
  const task = await takeOverTaskSpace(space.id);
  if (task.ownership === "agent") {
    // Some interlocks interrupt the next page operation, after takeover itself has returned.
    const page = (await task.pages())[0];
    if (page) await page.url();
    state = "reclaimed";
  } else {
    state = "browser_in_use";
  }
} else if (space && space.ownership !== "agent") {
  state = "browser_in_use";
}
console.log("ONEFLOW_CONTROL " + state);
