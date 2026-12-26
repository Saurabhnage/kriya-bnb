import { finishLogin, HttpError, logoutCookies, sessionAddress, startLogin } from "@/lib/server/auth";
import { clientIp, fail, json, limited } from "@/lib/server/http";
import type { Hex } from "viem";

export const dynamic = "force-dynamic";

const withCookies = (data: unknown, cookies: string[]) => {
  const res = json(data);
  for (const c of cookies) res.headers.append("set-cookie", c);
  return res;
};

/** Who is logged in. With ?nonce=1, also starts a login. */
export async function GET(request: Request) {
  try {
    if (new URL(request.url).searchParams.has("nonce")) {
      const { nonce, cookies } = startLogin();
      return withCookies({ nonce }, cookies);
    }
    return json({ address: sessionAddress(request) });
  } catch (err) {
    return fail(err);
  }
}

/** Body: { message, signature } from the wallet. */
export async function POST(request: Request) {
  const blocked = await limited(`login:${clientIp(request)}`, 10, 60);
  if (blocked) return blocked;
  try {
    const body = await request.json().catch(() => ({}));
    if (typeof body.message !== "string" || typeof body.signature !== "string") throw new HttpError(400, "message and signature are required");
    const { address, cookies } = await finishLogin(request, body.message, body.signature as Hex);
    return withCookies({ address }, cookies);
  } catch (err) {
    return fail(err);
  }
}

export async function DELETE() {
  return withCookies({ address: null }, logoutCookies());
}
