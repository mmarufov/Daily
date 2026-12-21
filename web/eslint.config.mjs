import { defineConfig, globalIgnores } from 'eslint/config'
import nextVitals from 'eslint-config-next/core-web-vitals'
import nextTypescript from 'eslint-config-next/typescript'

export default defineConfig([
  ...nextVitals,
  ...nextTypescript,
  {
    files: ['scripts/**/*.cjs'],
    rules: { '@typescript-eslint/no-require-imports': 'off' },
  },
  {
    files: ['vendor/ascii-sharks/**/*.ts'],
    rules: { '@typescript-eslint/ban-ts-comment': ['error', { 'ts-nocheck': false }] },
  },
  globalIgnores(['**/.next/**', 'app/.well-known/workflow/**', '.vercel/**', 'next-env.d.ts', 'playwright-report/**', 'test-results/**']),
])
