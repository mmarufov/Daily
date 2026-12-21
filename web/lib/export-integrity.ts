import { createHash } from 'node:crypto'

interface FileEntry {
  readonly file: string
  readonly bytes: number
  readonly sha256: string
  readonly run_id: string
}

/** Verify the original bytes before parsing, including when falling back to a bundled export. */
export function readVerifiedRun(bytes: Buffer, entry: FileEntry): unknown {
  if (bytes.length !== entry.bytes || createHash('sha256').update(bytes).digest('hex') !== entry.sha256) {
    throw new Error(`The contents of ${entry.file} differ from the manifest.`)
  }
  const document: unknown = JSON.parse(bytes.toString('utf8'))
  if ((document as { run_id?: unknown } | null)?.run_id !== entry.run_id) {
    throw new Error(`The run id in ${entry.file} differs from the manifest.`)
  }
  return document
}
