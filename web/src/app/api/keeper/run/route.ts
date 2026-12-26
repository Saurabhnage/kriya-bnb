import { decodeRevert, runKeeper } from "@/lib/server/loop";
import { isService, requireOwner } from "@/lib/server/auth";
import { fail, limited, parseUser } from "@/lib/server/http";
import type { Address } from "viem";

export const dynamic = "force-dynamic";
export const maxDuration = 300;

// Local fallback for the Chainlink CRE workflow: same loop, executed with protocol keys.
// A wallet owner may run it for their own mandate; only the scheduler (KEEPER_SECRET) may run it for everyone.
// Streams one JSON LoopStep per line (NDJSON) as each step completes, then {"done":true}.
export async function POST(request: Request) {
  let user: Address | undefined;
  try {
    const body = await request.json().catch(() => ({}));
    const service = isService(request);
    user = service && body.user === undefined ? undefined : parseUser(body.user);
    if (!service) requireOwner(request, user!);
  } catch (err) {
    return fail(err);
  }
  const blocked = await limited("keeper-run", 6, 60);
  if (blocked) return blocked;
  const encoder = new TextEncoder();
  const stream = new ReadableStream<Uint8Array>({
    async start(controller) {
      const write = (value: unknown) => controller.enqueue(encoder.encode(JSON.stringify(value) + "\n"));
      try {
        const steps = await runKeeper(user, write);
        write({ done: true, steps: steps.length });
      } catch (err) {
        write({ step: "ERROR", status: "error", detail: decodeRevert(err) });
      } finally {
        controller.close();
      }
    },
  });
  return new Response(stream, { headers: { "content-type": "application/x-ndjson", "cache-control": "no-store" } });
}
