import { afterEach, describe, expect, it, vi } from 'vitest'

import { POST } from '@/app/api/lab/investigate/route'
import { GET } from '@/app/api/lab/run/[runId]/route'

const { getRun, start } = vi.hoisted(() => ({ getRun: vi.fn(), start: vi.fn() }))
vi.mock('workflow/api', () => ({ getRun, start }))
vi.mock('@/lib/lab/orchestration', () => ({ investigationWorkflow: vi.fn() }))

afterEach(() => {
  vi.resetAllMocks()
  vi.unstubAllEnvs()
  vi.useRealTimers()
})

function investigate(body: string) {
  vi.stubEnv('LAB_OWNER_TOKEN', 'owner')
  vi.stubEnv('AI_GATEWAY_API_KEY', 'fixture')
  vi.stubEnv('LAB_MAX_USD', '0.25')
  return POST(new Request('https://example.org/api/lab/investigate', {
    method: 'POST',
    headers: { authorization: 'Bearer owner' },
    body,
  }))
}

describe('owner investigation', () => {
  it.each(['{', '[]', 'null', '{"candidate_id":"wrong"}', '{"suspend_seconds":"60"}'])(
    'refuses invalid input before starting paid work (%s)',
    async (body) => {
      const response = await investigate(body)
      expect(response.status).toBe(400)
      expect(start).not.toHaveBeenCalled()
    },
  )

  it('applies defaults to an empty request', async () => {
    start.mockResolvedValue({ runId: 'wrun_1' })
    const response = await investigate('')
    expect(response.status).toBe(202)
    expect(await response.json()).toMatchObject({ candidate_id: 'agent-001', suspend_seconds: 0 })
  })

  it('refuses invalid budget overrides before enqueueing', async () => {
    vi.stubEnv('LAB_BUDGET', 'invalid')
    const response = await investigate('{}')
    expect(response.status).toBe(503)
    expect(start).not.toHaveBeenCalled()
  })
})

function poll() {
  return GET(new Request('https://example.org/api/lab/run/wrun_1'), { params: Promise.resolve({ runId: 'wrun_1' }) })
}

describe('workflow status', () => {
  it('keeps a failed store read retryable even if the existence check succeeded', async () => {
    getRun.mockReturnValue({ exists: true, get status() { throw new Error('private failure') } })
    const response = await poll()
    expect(response.status).toBe(503)
    expect(response.headers.get('Cache-Control')).toBe('no-store')
    expect(await response.text()).not.toContain('private')
  })

  it('keeps completed results retryable on a transient read error', async () => {
    getRun.mockReturnValue({
      exists: true, status: 'completed',
      get returnValue() { return Promise.reject(new Error('store unavailable')) },
    })
    expect((await poll()).status).toBe(503)
  })

  it('cancels a stalled progress stream and keeps status available', async () => {
    vi.useFakeTimers()
    const cancel = vi.fn()
    const stream = Object.assign(new ReadableStream({ cancel }), { getTailIndex: () => new Promise(() => {}) })
    getRun.mockReturnValue({ exists: true, status: 'running', getReadable: () => stream })
    const response = poll()
    await vi.advanceTimersByTimeAsync(2_100)
    expect(await (await response).json()).toMatchObject({ status: 'running', finished: false, progress: null })
    expect(cancel).toHaveBeenCalledOnce()
    expect(vi.getTimerCount()).toBe(0)
  })

  it('shows the available progress while a workflow is pending', async () => {
    const event = { stage: 'Scope checked', at: '2026-10-01T10:00:00Z' }
    const stream = Object.assign(new ReadableStream({ start(controller) { controller.enqueue(event) } }), {
      getTailIndex: async () => 0,
    })
    const outcome = vi.fn()
    getRun.mockReturnValue({ exists: true, status: 'pending', getReadable: () => stream, get returnValue() { return outcome() } })
    expect(await (await poll()).json()).toMatchObject({ progress: [event], finished: false })
    expect(outcome).not.toHaveBeenCalled()
  })
})
