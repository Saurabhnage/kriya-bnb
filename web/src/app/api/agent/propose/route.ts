import { propose } from "@/lib/server/agent";
import { decisionInput, journalProposal } from "@/lib/server/loop";
import { isService, requireOwner } from "@/lib/server/auth";
import { fail, json, parseUser, limited } from "@/lib/server/http";

export const dynamic = "force-dynamic";
export const maxDuration = 120;

// Called by the Chainlink CRE workflow (and the dashboard) to obtain a validated proposal.
// CRE authenticates with KEEPER_SECRET; only it may pass `risks` or `source`. A wallet owner may ask for their own mandate.
// Body: { user, risks?: { [strategyAddress]: verifiedRisk }, source?: "cre", journal?: false }
export async function POST(request: Request) {
  try {
    const body = await request.json().catch(() => ({}));
    const user = parseUser(body.user);
    const service = isService(request);
    if (!service) requireOwner(request, user);
    const blocked = await limited("propose", 20, 60);
    if (blocked) return blocked;
    const input = await decisionInput(user, service ? body.risks : undefined);
    const p = await propose(input);
    // Requests from the CRE workflow open a CRE run, so the pipeline view can attribute it.
    const ctx = service && body.source === "cre" ? { runId: `cre-${Date.now()}`, source: "CRE" as const } : {};
    if (body.journal !== false && Date.now() - p.createdAt < 5_000) await journalProposal(user, p, input.strategies, ctx);
    return json({
      user,
      strategies: p.allocation.map((a) => a.strategy),
      bps: p.allocation.map((a) => a.bps),
      rationale: p.rationale,
      engine: p.engine,
      model: p.model ?? null,
      trigger: p.trigger,
      validation: p.validation,
      analysis: p.analysis,
      llmRejected: p.llmRejected ?? null,
      baseline: p.baseline,
      market: p.market ?? null,
      memory: p.memory ?? null,
    });
  } catch (err) {
    return fail(err, 400);
  }
}
