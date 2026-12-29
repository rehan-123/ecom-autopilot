// The laptop screens talk to login-protected routes. This adds the token to
// every request and forgets it on a 401, so an expired session sends the user
// back to the login form instead of showing half-loaded screens.
//
// The token lives in sessionStorage: it survives a page reload but not closing
// the tab, and it is never written anywhere longer-lived. Storage can be
// unavailable (private windows, locked-down browsers), so every access is
// guarded and falls back to memory.

import { ApiError } from './api'

const BASE = import.meta.env.VITE_API_BASE ?? ''
const KEY = 'laptops.token'
let memoryToken = null

export function getToken() {
  try {
    return window.sessionStorage.getItem(KEY) ?? memoryToken
  } catch {
    return memoryToken
  }
}

export function setToken(token) {
  memoryToken = token
  try {
    if (token) window.sessionStorage.setItem(KEY, token)
    else window.sessionStorage.removeItem(KEY)
  } catch {
    // Memory fallback already holds it.
  }
}

async function request(method, path, body) {
  const headers = { 'Content-Type': 'application/json' }
  const token = getToken()
  if (token) headers.Authorization = `Bearer ${token}`
  const response = await fetch(`${BASE}${path}`, {
    method,
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
  })
  if (!response.ok) {
    let detail = response.statusText
    try {
      const parsed = await response.json()
      detail = typeof parsed.detail === 'string' ? parsed.detail : JSON.stringify(parsed.detail ?? detail)
    } catch {
      // Body was not JSON.
    }
    if (response.status === 401) setToken(null)
    throw new ApiError(response.status, detail, path)
  }
  return response.json()
}

export const authGet = (path) => request('GET', path)
export const authPost = (path, body) => request('POST', path, body ?? {})

export async function login(username, password) {
  const result = await request('POST', '/api/auth/login', { username, password })
  setToken(result.token)
  return result
}

export function logout() {
  setToken(null)
}
