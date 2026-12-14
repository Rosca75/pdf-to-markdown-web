import type { Me } from "../api";
import { setAttr, setHidden, setText } from "./dom";
import type { Refs } from "./shell";

/** Signed-in user badge: the display name and a Sign out link, or "Anonymous". */
export function renderUser(r: Refs, me: Me): void {
  setText(r.userName, me.user ? me.user.name : "Anonymous");
  setAttr(r.userName, "title", me.user ? me.user.upn || me.user.name : null);
  const url = me.signOutUrl;
  setHidden(r.signOut, !url);
  if (url) setAttr(r.signOut, "href", url);
  setHidden(r.user, false);
}
