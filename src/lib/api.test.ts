import { describe, expect, it } from 'vitest'
import { asPollDetail, asPollList } from './api'

const base = {
  slug: 'abc123',
  question: '议题',
  allow_multiple: false,
  ends_at: null,
  created_at: '2026-12-17T00:00:00Z',
  ended: false,
  total_voters: 0,
  voted_option_ids: [],
  options: [],
}

describe('allow_write_in', () => {
  it('defaults to allowed when the field is missing', () => {
    expect(asPollDetail(base).allow_write_in).toBe(true)
    expect(asPollList([{ ...base, option_count: 1 }])[0].allow_write_in).toBe(true)
  })

  it('keeps an explicit false', () => {
    expect(asPollDetail({ ...base, allow_write_in: false }).allow_write_in).toBe(false)
    expect(asPollList([{ ...base, allow_write_in: false }])[0].allow_write_in).toBe(false)
  })

  it('keeps an explicit true', () => {
    expect(asPollDetail({ ...base, allow_write_in: true }).allow_write_in).toBe(true)
  })
})
