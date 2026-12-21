/**
 * Read one durable run. Public, because inspection is public.
 *
 * Starting a run is bounded by counters; watching one costs nothing and is
 * not. This route is the half anybody may use as often as they like, and the
 * one the `/lab` runner polls.
 *
 * What is returned is the workflow's own state, not a copy kept somewhere
 * else. There is no second store to drift from the journal, which is the
 * point of moving durability to the platform in the first place.
 */

import { getRun } from 'workflow/api'

import { isProgressEvent, PROGRESS_NAMESPACE, type ProgressEvent } from '@/lib/lab/live'

export const runtime = 'nodejs'
export const dynamic = 'force-dynamic'

const NO_STORE = { 'Cache-Control': 'no-store' }

/** A status after which nothing about the run will change. */
function finished(status: string): boolean {
  return status === 'completed' || status === 'failed' || status === 'cancelled'
}

async function within<T>(promise: Promise<T>, ms: number): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined
  try {
    const timeout = new Promise<never>((_, reject) => {
      timer = setTimeout(() => reject(new Error('timed out')), ms)
    })
    return await Promise.race([promise, timeout])
  } finally {
    clearTimeout(timer)
  }
}

/** Bound the whole snapshot, even when the tail lookup or a chunk stalls. */
async function readProgress(run: ReturnType<typeof getRun>): Promise<ProgressEvent[] | null> {
  let reader: ReadableStreamDefaultReader<unknown> | undefined
  try {
    const stream = run.getReadable<unknown>({ namespace: PROGRESS_NAMESPACE })
    const active = stream.getReader()
    reader = active
    const snapshot = async () => {
      const tail = await stream.getTailIndex()
      const events: ProgressEvent[] = []
      for (let i = 0; i <= Math.min(tail, 63); i += 1) {
        const { value, done } = await active.read()
        if (done) break
        if (isProgressEvent(value)) events.push({ at: value.at, stage: value.stage.slice(0, 200) })
      }
      return events
    }
    return await within(snapshot(), 2_000)
  } catch {
    return null
  } finally {
    void reader?.cancel().catch(() => {})
  }
}

export async function GET(
  _request: Request,
  context: { params: Promise<{ runId: string }> },
): Promise<Response> {
  const { runId } = await context.params
  if (!/^[A-Za-z0-9_-]{1,128}$/.test(runId)) {
    return Response.json({ error: 'malformed run id' }, { status: 400, headers: NO_STORE })
  }

  const missing = () => Response.json({ error: 'no such run' }, { status: 404, headers: NO_STORE })
  try {
    const run = getRun(runId)
    if (!await within(Promise.resolve(run.exists), 3_000)) return missing()
    const status = await within(Promise.resolve(run.status), 3_000)
    // A pending workflow blocks on returnValue until completion.
    const [outcome, progress] = await Promise.all([
      status === 'completed' ? within(run.returnValue, 5_000) : null,
      readProgress(run),
    ])
    return Response.json(
      { run_id: runId, status, finished: finished(status), outcome, progress },
      { headers: NO_STORE },
    )
  } catch (error) {
    const status = (error as { status?: unknown } | null)?.status
    if (status === 400 || status === 404) return missing()
    return Response.json({ error: 'the run store could not be reached' }, { status: 503, headers: NO_STORE })
  }
}
