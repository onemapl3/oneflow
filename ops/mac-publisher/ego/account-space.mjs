// The profile name is deterministic so a retry after createProfile can find the original.
const D = __DATA__;
try {
  if (!/^a_[0-9a-f]{8}$/.test(D.id) || !D.space.endsWith(" · " + D.id) ||
      !["ensure", "remove"].includes(D.action)) throw Error("账号资料请求有误");
  const all = await profiles();
  const matches = all.filter(p => D.profileId ? p.id === D.profileId : p.name === D.space);
  const spaces = await listTaskSpaces();
  const entry = spaces.find(s => s.name === D.space);
  if (matches.length > 1) throw Error("找到多份同名浏览器资料");
  let profile = matches[0];
  if (profile?.id === "Profile 1" || (entry && (!profile || entry.profileId !== profile.id)))
    throw Error("账号空间和浏览器资料对不上");
  if (D.action === "ensure") {
    if (!profile && D.profileId) throw Error("找不到这个账号的浏览器资料");
    profile ??= await ego.createProfile(D.space);
    if (!profile?.id || profile.id === "Profile 1") throw Error("无法创建独立资料");
    if (!entry) await taskSpace(D.space, { profileId: profile.id });
    console.log(JSON.stringify({ profileId: profile.id, space: D.space }));
  } else {
    if (profile) {
      for (const space of spaces.filter(s => s.profileId === profile.id)) {
        const task = space.ownership === "agentDelegatedToUser"
          ? await takeOverTaskSpace(space.id) : await taskSpace(space.name);
        await task.finish({ keep: [] });
      }
      // finish closes the tabs but keeps the space; the profile goes only after its spaces do.
      const ids = spaces.filter(s => s.profileId === profile.id).map(s => s.id);
      if (ids.length) await ego.deleteSpaces({ ids });
      await ego.deleteProfile(profile.id);
    }
    console.log(JSON.stringify({ removed: true }));
  }
} catch (error) {
  console.log(JSON.stringify({ error: String(error.message || error).slice(0, 180) }));
}
