import { afterEach, describe, expect, it, vi } from 'vitest'

import { parseManifest } from '@/lib/artifact'
import { loadArtifact, loadIndex } from '@/lib/data'
import { loadLabIndex, loadLabRun } from '@/lib/lab/data'

afterEach(() => {
  vi.unstubAllEnvs()
  vi.unstubAllGlobals()
})

describe('evidence loading', () => {
  it('rejects duplicate and invalid manifest entries', async () => {
    vi.stubEnv('ARTIFACTS_BLOB_BASE_URL', '')
    const { manifest } = await loadIndex()
    const first = manifest!.entries[0]!
    for (const entries of [[first, first], [{ ...first, file: '../invalid.json' }], [{ ...first, sha256: '' }]]) {
      expect(parseManifest({ ...manifest, entries }).ok).toBe(false)
    }
  })

  it('checks byte count, digest and run identity against the selected manifest', async () => {
    vi.stubEnv('ARTIFACTS_BLOB_BASE_URL', '')
    const { entries } = await loadIndex()
    const first = entries[0]!
    expect((await loadArtifact(first)).ok).toBe(true)
    for (const patch of [{ bytes: first.bytes + 1 }, { sha256: '0'.repeat(64) }, { run_id: 'different' }]) {
      expect((await loadArtifact({ ...first, ...patch })).ok).toBe(false)
    }
  })

  it('falls back to a matching bundled copy when the remote artifact is valid but stale', async () => {
    vi.stubEnv('ARTIFACTS_BLOB_BASE_URL', '')
    const { entries } = await loadIndex()
    const first = entries[0]!
    const original = await loadArtifact(first)
    if (!original.ok) throw new Error('missing fixture')
    vi.stubEnv('ARTIFACTS_BLOB_BASE_URL', 'https://example.org/artifacts')
    vi.stubGlobal('fetch', vi.fn(async () => Response.json({ ...original.artifact, run_id: 'different' })))
    expect(await loadArtifact(first)).toMatchObject({ ok: true, source: 'bundled', artifact: { run_id: first.run_id } })
  })

  it('validates the Lab run against its own manifest entry', async () => {
    const { manifest } = await loadLabIndex()
    const first = manifest!.entries[0]!
    expect((await loadLabRun(first))?.run_id).toBe(first.run_id)
    expect(await loadLabRun({ ...first, sha256: '0'.repeat(64) })).toBeNull()
    expect(await loadLabRun({ ...first, run_id: 'other' })).toBeNull()
  })
})
