import { guardrailTest } from "@/lib/server/loop";
import { requireDemoMode, requireOwner } from "@/lib/server/auth";
import { fail, json, parseUser, limited } from "@/lib/server/http";

export const dynamic = "force-dynamic";

export async function POST(request: Request) {
  try {
    requireDemoMode();
    const user = parseUser((await request.json().catch(() => ({}))).user);
    requireOwner(request, user);
    const blocked = await limited("guardrail", 3, 60);
    if (blocked) return blocked;
    return json(await guardrailTest(user));
  } catch (err) {
    return fail(err);
  }
}
