import { describe, expect, it, vi, beforeEach } from 'vitest'
import { fireEvent, render, screen, waitFor } from '@testing-library/react'
import { MemoryRouter } from 'react-router-dom'
import React from 'react'
import { LaptopPrices, Laptops, QuoteResult, RequireLogin } from '../pages/Laptops'
import { getToken, setToken } from '../laptopApi'

// The laptop screens render what the backend decided and send the login token
// with every call. These tests pin both: values are shown as the API sent them
// (money stays a decimal string), and a 401 drops the token.

function respond(payloads, calls = []) {
  global.fetch = vi.fn((url, init = {}) => {
    calls.push({ url: String(url), init })
    const match = Object.keys(payloads).find((k) => String(url).includes(k))
    if (!match) return Promise.resolve({ ok: false, status: 404, statusText: 'Not Found', json: () => Promise.resolve({ detail: 'nope' }) })
    const [status, body] = payloads[match]
    return Promise.resolve({ ok: status < 400, status, statusText: 'x', json: () => Promise.resolve(body) })
  })
  return calls
}

beforeEach(() => {
  vi.restoreAllMocks()
  setToken(null)
})

const SUMMARY = { units_total: 1, units_by_status: { SOURCED: 1 }, capital_in_stock: '15800.00', price_observations: 3, leads_total: 2, leads_by_stage: {}, pricing_policy_loaded: false }
const UNITS = { units: [{ id: 'u1', serial: 'PF1SIM01', manufacturer: 'LENOVO', model: 'ThinkPad T480', status: 'READY_FOR_SALE', capital_invested: '15800.00', inspection: { overall_grade: 'B' }, allowed_next: ['LISTED'] }] }

describe('login gate', () => {
  it('shows the login form without a token and stores the token on success', async () => {
    const calls = respond({ '/api/auth/login': [200, { token: 'tok-123', token_type: 'bearer' }] })
    render(<MemoryRouter><RequireLogin><p>inside</p></RequireLogin></MemoryRouter>)
    expect(screen.queryByText('inside')).toBeNull()
    fireEvent.change(screen.getByLabelText('Username'), { target: { value: 'rehan' } })
    fireEvent.change(screen.getByLabelText('Password'), { target: { value: 'owner-password-1' } })
    fireEvent.click(screen.getByText('Log in', { selector: 'button' }))
    await waitFor(() => expect(screen.getByText('inside')).toBeTruthy())
    expect(getToken()).toBe('tok-123')
    expect(JSON.parse(calls[0].init.body).username).toBe('rehan')
  })

  it('shows the error the backend gave for a wrong password', async () => {
    respond({ '/api/auth/login': [401, { detail: 'wrong username or password' }] })
    render(<MemoryRouter><RequireLogin><p>inside</p></RequireLogin></MemoryRouter>)
    fireEvent.click(screen.getByText('Log in', { selector: 'button' }))
    await waitFor(() => expect(screen.getByText('wrong username or password')).toBeTruthy())
    expect(screen.queryByText('inside')).toBeNull()
  })
})

describe('stock screen', () => {
  it('sends the token and renders capital exactly as sent', async () => {
    setToken('tok-abc')
    const calls = respond({ '/api/laptops/summary': [200, SUMMARY], '/api/laptops/units': [200, UNITS] })
    render(<MemoryRouter><Laptops /></MemoryRouter>)
    await waitFor(() => expect(screen.getByText('PF1SIM01')).toBeTruthy())
    expect(screen.getAllByText('₹15,800.00').length).toBeGreaterThan(0)
    expect(screen.getByText(/Pricing policy not filled in/)).toBeTruthy()
    expect(calls.every((c) => c.init.headers.Authorization === 'Bearer tok-abc')).toBe(true)
  })

  it('drops the token when the backend says 401', async () => {
    setToken('expired')
    respond({ '/api/laptops/summary': [401, { detail: 'token expired' }], '/api/laptops/units': [401, { detail: 'token expired' }] })
    render(<MemoryRouter><Laptops /></MemoryRouter>)
    await waitFor(() => expect(screen.getAllByText('token expired').length).toBeGreaterThan(0))
    expect(getToken()).toBeNull()
  })
})

describe('prices', () => {
  it('renders a quote with its reasons and never invents a price', () => {
    render(<QuoteResult quote={{ recommendation: 'INSUFFICIENT_DATA', confidence: 'NONE', max_buy_price: null, recommended_buy_price: null, expected_selling_price: null, expected_contribution_at_max: null, contribution_margin_pct: null, risk_score: 100, risk_reasons: ['no comparable price observations in the last 45 days'], comparable_ids: [], components: {}, policy_version: 'p1' }} />)
    expect(screen.getByText('INSUFFICIENT_DATA')).toBeTruthy()
    expect(screen.getAllByText('—').length).toBeGreaterThan(2)
    expect(screen.getByText(/no comparable price observations/)).toBeTruthy()
  })

  it('posts the spec with numbers and shows the maximum buy price', async () => {
    setToken('tok')
    const calls = respond({
      '/api/laptops/price-observations': [200, { observations: [] }],
      '/api/laptops/pricing/quote': [200, { recommendation: 'BUY_UP_TO_MAX', confidence: 'MEDIUM', max_buy_price: '15400.00', recommended_buy_price: '14100.00', expected_selling_price: '21000.00', expected_contribution_at_max: '3050.00', contribution_margin_pct: '14.52', risk_score: 15, risk_reasons: [], comparable_ids: ['a', 'b', 'c'], components: { expected_selling_price_basis: 'median of sold prices' }, policy_version: 'p1' }],
    })
    render(<MemoryRouter><LaptopPrices /></MemoryRouter>)
    const [mfr] = screen.getAllByLabelText('Spec manufacturer')
    fireEvent.change(mfr, { target: { value: 'LENOVO' } })
    fireEvent.change(screen.getAllByLabelText('Model family')[0], { target: { value: 'ThinkPad T480' } })
    fireEvent.change(screen.getAllByLabelText('RAM')[0], { target: { value: '16' } })
    fireEvent.change(screen.getAllByLabelText('Storage')[0], { target: { value: '256' } })
    fireEvent.click(screen.getByText('Get maximum buy price'))
    await waitFor(() => expect(screen.getByText('₹15,400.00')).toBeTruthy())
    const sent = JSON.parse(calls.find((c) => c.url.includes('/pricing/quote')).init.body)
    expect(sent.ram_gb).toBe(16)
    expect(sent.cpu_generation).toBeNull()
  })
})
