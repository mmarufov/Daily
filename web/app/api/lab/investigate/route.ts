/**
 * Start one real investigation. Owner only, enforced here.
 *
 * This is the only route in the application that can spend money at a
 * provider, and it exists so that spending happens on the deployment holding
 * the credential rather than on whichever machine an operator happens to be
 * sitting at. `AI_GATEWAY_API_KEY` is a Vercel sensitive variable: it can be
 * set and never read back, which is the correct shape for a key and the
 * reason the paid loop lives here.
 *
 * The response is a run id. Progress and the finished evidence are read from
 * the public `GET /api/lab/run/[runId]`, so the owner who starts a run and a
 * visitor who watches it are looking at the same state through the same code.
 */

import { start } from 'workflow/api'
import { z } from 'zod'

import { readiness, RequestEvaluationInput, resolveInvestigationBudget } from '@/lib/lab/investigator'
import { investigationWorkflow } from '@/lib/lab/orchestration'
import { authoriseOwner } from '@/lib/lab/owner'
import { specHash } from '@/lib/lab/spec'

export const runtime = 'nodejs'

const InvestigationRequest = z.strictObject({
  candidate_id: RequestEvaluationInput.shape.candidate_id.default('agent-001'),
  suspend_seconds: z.number().int().min(0).max(300).default(0),
})

export async function POST(request: Request): Promise<Response> {
  const auth = authoriseOwner(request)
  if (!auth.ok) return Response.json({ error: auth.reason }, { status: auth.status })

  // Checked before a run exists, so a deployment without a gateway key does
  // not leave a trail of workflow runs whose only content is their own
  // refusal. `investigate()` checks it again where it matters; this is the
  // early, legible one.
  const ready = readiness()
  if (!ready.ready) {
    return Response.json({ error: ready.reason, needs: ready.needs }, { status: 503 })
  }

  const config = resolveInvestigationBudget(process.env)
  if (!config.ok) {
    return Response.json({ error: 'invalid-budget', needs: config.needs }, { status: 503 })
  }

  let body: unknown
  try {
    const text = await request.text()
    body = text.trim() === '' ? {} : JSON.parse(text)
  } catch {
    return Response.json({ error: 'The request body must be JSON.' }, { status: 400 })
  }
  const parsed = InvestigationRequest.safeParse(body)
  if (!parsed.success) {
    return Response.json({ error: 'Invalid investigation request.', issues: parsed.error.issues }, { status: 400 })
  }
  const { candidate_id: id, suspend_seconds: suspend } = parsed.data

  // The suite is not passed in: every workflow argument is journalled, and
  // `observed.json` alone is 1.8 MB. The steps load it from the staged copy
  // beside them.
  const run = await start(investigationWorkflow, [
    {
      run_id: `${id}__${Date.now().toString(36)}`,
      candidate_id: id,
      spec_hash: specHash(),
      suspend_seconds: suspend,
    },
  ])

  return Response.json(
    { run_id: run.runId, candidate_id: id, suspend_seconds: suspend, gateway: ready.gateway },
    { status: 202 },
  )
}
