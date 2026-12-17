// Steam's Web API for the pass (docs 决定二): the game makes a ticket for
// the Web API bound to one server (getAuthTicketForWebApi(identity)), the
// Worker asks Steam who it is and whether the account owns the game, with
// the publisher's Web API key (a Worker secret, never in the repository).
//
// Publisher keys use partner.steam-api.com (api.steampowered.com refuses
// some publisher-only calls). Everything here goes through `fetchFn`, so
// the tests run against a fake Steam.

export const FULL_APP = 5467120;
export const DEMO_APP = 5470870;
export const APPS = { [FULL_APP]: "full", [DEMO_APP]: "demo" };
const BASE = "https://partner.steam-api.com";

// The identity the game binds its ticket to for one server.
export function ticketIdentity(serverId) {
  return `gs-${serverId.slice(0, 32)}`;
}

// {steamid, app, edition} or {error}.
export async function checkTicket({ fetchFn, key, base = BASE, ticket, app, serverId }) {
  const edition = APPS[app];
  if (!edition) return { error: "app" };
  const query = new URLSearchParams({ key, appid: String(app), ticket, identity: ticketIdentity(serverId) });
  let answer;
  try {
    const reply = await fetchFn(`${base}/ISteamUserAuth/AuthenticateUserTicket/v1/?${query}`);
    if (!reply.ok) return { error: "steam" };
    answer = await reply.json();
  } catch {
    return { error: "steam" };
  }
  const params = answer?.response?.params;
  if (!params || params.result !== "OK" || !/^\d{17}$/.test(String(params.steamid ?? ""))) return { error: "ticket" };
  if (params.publisherbanned) return { error: "banned" };
  const steamid = String(params.steamid);
  // The demo is free: a valid ticket for it is enough. The full game: Steam
  // says whether this account owns it (family sharing counts, as in the game's
  // own check, NetOwnership: ownersteamid may be someone else).
  if (edition === "full") {
    // A borrowed (family shared) copy: the lender is the one who owns it.
    const owner = /^\d{17}$/.test(String(params.ownersteamid ?? "")) ? String(params.ownersteamid) : steamid;
    const own = new URLSearchParams({ key, steamid: owner, appid: String(FULL_APP) });
    try {
      const reply = await fetchFn(`${base}/ISteamUser/CheckAppOwnership/v3/?${own}`);
      if (!reply.ok) return { error: "steam" };
      const body = await reply.json();
      const owns = body?.appownership?.ownsapp === true || body?.appownership?.ownsapp === "true";
      if (!owns) return { error: "not_owned" };
    } catch {
      return { error: "steam" };
    }
  }
  return { steamid, app, edition };
}
