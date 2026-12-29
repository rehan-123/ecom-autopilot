import React, { useCallback, useEffect, useState } from 'react'
import { Link, useParams } from 'react-router-dom'
import { inr, pct } from '../api'
import { authGet, authPost, getToken, login, logout } from '../laptopApi'
import { Card, DataTable, Empty, ErrorState, Loading, Page, Tag } from '../components'

// Screens for the refurbished laptop business. Like every other screen, they
// render what the backend decided: allowed status moves, prices, gate results
// and refusals all come from the API. Nothing here computes a business answer.

const STATUSES = [
  'SOURCED', 'QUOTED', 'APPROVED', 'PURCHASED', 'RECEIVED', 'INSPECTION', 'REPAIR',
  'SANITIZATION', 'QUALITY_CONTROL', 'READY_FOR_SALE', 'LISTED', 'RESERVED', 'SOLD',
  'DISPATCHED', 'RETURNED', 'REJECTED',
]
const COST_KINDS = ['REPAIR', 'PART', 'LOGISTICS', 'PACKAGING', 'OTHER']
const OBS_KINDS = ['LISTED_PRICE', 'SOLD_PRICE', 'DEALER_QUOTE', 'OWN_SALE']
const ACTIVITY_KINDS = ['NOTE', 'STAGE_CHANGED', 'CONTACT_UPDATED', 'OUTREACH_DRAFTED', 'OUTREACH_APPROVED', 'REPLY_RECEIVED', 'QUOTE_RECEIVED', 'FOLLOW_UP_SCHEDULED']
const STAGES = ['NEW', 'CONTACTED', 'RESPONDED', 'QUALIFIED', 'QUOTED', 'WON', 'LOST', 'DO_NOT_CONTACT']

function useAuthApi(path) {
  const [state, setState] = useState({ data: null, error: null, loading: true })
  const load = useCallback(() => {
    let cancelled = false
    setState((s) => ({ ...s, loading: true }))
    authGet(path)
      .then((data) => !cancelled && setState({ data, error: null, loading: false }))
      .catch((error) => !cancelled && setState({ data: null, error, loading: false }))
    return () => { cancelled = true }
  }, [path])
  useEffect(() => load(), [load])
  return { ...state, reload: load }
}

function Field({ label, children }) {
  return <label className="field"><span>{label}</span>{children}</label>
}

function Notice({ result, error }) {
  if (error) return <div className="state error">{error.detail ?? error.message}</div>
  if (result) return <div className="state ok">{result}</div>
  return null
}

function LaptopBanner() {
  return (
    <div className="banner">
      <strong>HUMAN APPROVAL</strong> — nothing here pays a seller, charges a buyer or
      publishes anything. Approving an acquisition records your decision only.
    </div>
  )
}

export function RequireLogin({ children }) {
  const [authed, setAuthed] = useState(Boolean(getToken()))
  const [form, setForm] = useState({ username: '', password: '' })
  const [error, setError] = useState(null)
  if (authed) {
    return (
      <>
        <div style={{ textAlign: 'right' }}>
          <button className="ghost" onClick={() => { logout(); setAuthed(false) }}>Log out</button>
        </div>
        {children}
      </>
    )
  }
  const submit = async (event) => {
    event.preventDefault()
    setError(null)
    try {
      await login(form.username, form.password)
      setAuthed(true)
    } catch (err) {
      setError(err)
    }
  }
  return (
    <Page title="Laptop business" subtitle="Log in to continue">
      <form className="form" onSubmit={submit} style={{ maxWidth: 360 }}>
        <Field label="Username"><input aria-label="Username" value={form.username} onChange={(e) => setForm({ ...form, username: e.target.value })} /></Field>
        <Field label="Password"><input aria-label="Password" type="password" value={form.password} onChange={(e) => setForm({ ...form, password: e.target.value })} /></Field>
        <button type="submit">Log in</button>
        <Notice error={error} />
      </form>
    </Page>
  )
}

// ---------------------------------------------------------------- stock

export function Laptops() {
  const [status, setStatus] = useState('')
  const summary = useAuthApi('/api/laptops/summary')
  const units = useAuthApi(`/api/laptops/units${status ? `?status=${status}` : ''}`)
  const [form, setForm] = useState({ serial: '', manufacturer: '', model: '' })
  const [msg, setMsg] = useState({})

  const add = async (event) => {
    event.preventDefault()
    try {
      const created = await authPost('/api/laptops/units', form)
      setMsg({ result: `Registered ${created.serial} as SOURCED.` })
      setForm({ serial: '', manufacturer: '', model: '' })
      units.reload(); summary.reload()
    } catch (error) { setMsg({ error }) }
  }

  const s = summary.data
  return (
    <Page title="Laptop stock" subtitle="Every laptop by serial number, from sourcing to dispatch">
      <LaptopBanner />
      {summary.error && <ErrorState error={summary.error} onRetry={summary.reload} />}
      {s && (
        <>
          {!s.pricing_policy_loaded && (
            <div className="state error">Pricing policy not filled in: the engine will not price or approve acquisitions until data/laptops/pricing_policy.yaml is complete.</div>
          )}
          <div className="cards">
            <Card label="Laptops" value={s.units_total} />
            <Card label="Capital in stock" value={inr(s.capital_in_stock)} note="purchase price + recorded costs" />
            <Card label="Price observations" value={s.price_observations} />
            <Card label="Leads" value={s.leads_total} />
          </div>
        </>
      )}
      <div className="grid2">
        <div>
          <h2>Laptops</h2>
          <Field label="Status">
            <select aria-label="Filter by status" value={status} onChange={(e) => setStatus(e.target.value)}>
              <option value="">All</option>
              {STATUSES.map((x) => <option key={x}>{x}</option>)}
            </select>
          </Field>
          {units.loading && <Loading />}
          {units.error && <ErrorState error={units.error} onRetry={units.reload} />}
          {units.data && (
            <DataTable
              empty="No laptops yet. Register the first one on the right."
              rows={units.data.units}
              columns={[
                { key: 'serial', label: 'Serial', render: (u) => <Link to={`/laptops/${u.id}`}>{u.serial}</Link> },
                { key: 'model', label: 'Model', render: (u) => `${u.manufacturer} ${u.model}` },
                { key: 'status', label: 'Status', render: (u) => <Tag value={u.status} /> },
                { key: 'grade', label: 'Grade', render: (u) => u.inspection?.overall_grade ?? '—' },
                { key: 'capital_invested', label: 'Capital', align: 'right', render: (u) => inr(u.capital_invested) },
              ]}
            />
          )}
        </div>
        <form className="form" onSubmit={add}>
          <h2>Register a laptop</h2>
          <Field label="Serial number"><input aria-label="Serial number" value={form.serial} onChange={(e) => setForm({ ...form, serial: e.target.value })} required /></Field>
          <Field label="Manufacturer"><input aria-label="Manufacturer" value={form.manufacturer} onChange={(e) => setForm({ ...form, manufacturer: e.target.value })} required /></Field>
          <Field label="Model"><input aria-label="Model" value={form.model} onChange={(e) => setForm({ ...form, model: e.target.value })} required /></Field>
          <button type="submit">Register</button>
          <Notice {...msg} />
        </form>
      </div>
    </Page>
  )
}

// ---------------------------------------------------------------- one laptop

function SpecFields({ spec, onChange }) {
  const set = (k) => (e) => onChange({ ...spec, [k]: e.target.value })
  return (
    <>
      <Field label="Manufacturer"><input aria-label="Spec manufacturer" value={spec.manufacturer} onChange={set('manufacturer')} required /></Field>
      <Field label="Model family"><input aria-label="Model family" value={spec.model_family} onChange={set('model_family')} required /></Field>
      <Field label="CPU generation"><input aria-label="CPU generation" type="number" value={spec.cpu_generation} onChange={set('cpu_generation')} /></Field>
      <Field label="RAM (GB)"><input aria-label="RAM" type="number" value={spec.ram_gb} onChange={set('ram_gb')} required /></Field>
      <Field label="Storage (GB)"><input aria-label="Storage" type="number" value={spec.storage_gb} onChange={set('storage_gb')} required /></Field>
      <Field label="Grade">
        <select aria-label="Grade" value={spec.grade} onChange={set('grade')}>
          <option value="">Any</option><option>A</option><option>B</option><option>C</option>
        </select>
      </Field>
    </>
  )
}

function specBody(spec) {
  return {
    manufacturer: spec.manufacturer,
    model_family: spec.model_family,
    cpu_generation: spec.cpu_generation === '' ? null : Number(spec.cpu_generation),
    ram_gb: Number(spec.ram_gb),
    storage_gb: Number(spec.storage_gb),
    grade: spec.grade || null,
  }
}

export function QuoteResult({ quote }) {
  if (!quote) return null
  return (
    <div className="quote">
      <div className="cards">
        <Card label="Recommendation" value={<Tag value={quote.recommendation} />} note={`confidence ${quote.confidence}`} />
        <Card label="Maximum buy price" value={inr(quote.max_buy_price)} note={`open at ${inr(quote.recommended_buy_price)}`} />
        <Card label="Expected selling price" value={inr(quote.expected_selling_price)} note={quote.components?.expected_selling_price_basis} />
        <Card label="Contribution at max" value={inr(quote.expected_contribution_at_max)} note={pct(quote.contribution_margin_pct)} />
      </div>
      <p className="muted">Risk {quote.risk_score}/100 · {quote.comparable_ids.length} comparable(s) · policy {quote.policy_version}</p>
      {quote.risk_reasons.length > 0 && <ul>{quote.risk_reasons.map((r) => <li key={r}>{r}</li>)}</ul>}
    </div>
  )
}

function AcquisitionForm({ unit, onDone }) {
  const [spec, setSpec] = useState({ manufacturer: unit.manufacturer, model_family: unit.model, cpu_generation: '', ram_gb: '', storage_gb: '', grade: '' })
  const [form, setForm] = useState({ agreed_price: '', ownership_doc_ref: '', evidence: '', available_cash: '', override: '', serial_verified: false, locks_checked: false, locks_clear: false })
  const [outcome, setOutcome] = useState(null)
  const [error, setError] = useState(null)
  const tick = (k) => (e) => setForm({ ...form, [k]: e.target.checked })
  const submit = async (event) => {
    event.preventDefault()
    setError(null)
    try {
      const result = await authPost(`/api/laptops/units/${unit.id}/acquisition/approve`, {
        spec: specBody(spec),
        agreed_price: form.agreed_price,
        ownership_doc_ref: form.ownership_doc_ref,
        serial_verified: form.serial_verified,
        locks_checked: form.locks_checked,
        locks_clear: form.locks_clear,
        evidence_refs: form.evidence.split('\n').map((x) => x.trim()).filter(Boolean),
        available_cash: form.available_cash,
        price_override_reason: form.override || null,
      })
      setOutcome(result)
      if (result.approved) onDone()
    } catch (err) { setError(err) }
  }
  return (
    <form className="form" onSubmit={submit}>
      <h2>Approve acquisition</h2>
      <p className="muted">Every check must pass. A refusal is recorded in the audit ledger too.</p>
      <SpecFields spec={spec} onChange={setSpec} />
      <Field label="Agreed price (₹)"><input aria-label="Agreed price" value={form.agreed_price} onChange={(e) => setForm({ ...form, agreed_price: e.target.value })} required /></Field>
      <Field label="Ownership document ref"><input aria-label="Ownership document" value={form.ownership_doc_ref} onChange={(e) => setForm({ ...form, ownership_doc_ref: e.target.value })} required /></Field>
      <Field label="Evidence (one per line)"><textarea aria-label="Evidence" value={form.evidence} onChange={(e) => setForm({ ...form, evidence: e.target.value })} /></Field>
      <Field label="Available cash (₹)"><input aria-label="Available cash" value={form.available_cash} onChange={(e) => setForm({ ...form, available_cash: e.target.value })} required /></Field>
      <label className="check"><input type="checkbox" checked={form.serial_verified} onChange={tick('serial_verified')} /> Serial on the label matches BIOS and the papers</label>
      <label className="check"><input type="checkbox" checked={form.locks_checked} onChange={tick('locks_checked')} /> BIOS, MDM/Autopilot and Absolute locks checked</label>
      <label className="check"><input type="checkbox" checked={form.locks_clear} onChange={tick('locks_clear')} /> No lock found</label>
      <Field label="Price override reason (only if above the maximum)"><input aria-label="Override reason" value={form.override} onChange={(e) => setForm({ ...form, override: e.target.value })} /></Field>
      <button type="submit">Run the checks</button>
      <Notice error={error} />
      {outcome && (
        <div className={`state ${outcome.approved ? 'ok' : 'error'}`}>
          {outcome.approved ? 'Approved and recorded.' : 'Refused:'}
          {!outcome.approved && <ul>{outcome.failed.map((f) => <li key={f}>{f}</li>)}</ul>}
        </div>
      )}
      {outcome && <QuoteResult quote={outcome.quote} />}
    </form>
  )
}

export function LaptopUnit() {
  const { id } = useParams()
  const unit = useAuthApi(`/api/laptops/units/${id}`)
  const [move, setMove] = useState({ to_status: '', reason: '' })
  const [cost, setCost] = useState({ kind: 'PART', amount: '', note: '' })
  const [msg, setMsg] = useState({})

  const act = async (fn, ok) => {
    try { await fn(); setMsg({ result: ok }); unit.reload() } catch (error) { setMsg({ error }) }
  }
  const upload = (event) => {
    const file = event.target.files?.[0]
    if (!file) return
    const reader = new FileReader()
    reader.onload = () => act(() => authPost(`/api/laptops/units/${id}/inspections`, { report_json: String(reader.result) }), 'LaptopCheck report imported.')
    reader.readAsText(file)
  }

  if (unit.loading && !unit.data) return <Loading />
  if (unit.error) return <ErrorState error={unit.error} onRetry={unit.reload} />
  const u = unit.data
  const ins = u.inspection
  return (
    <Page title={`${u.manufacturer} ${u.model}`} subtitle={`Serial ${u.serial}`} actions={<Link to="/laptops">All laptops</Link>}>
      <LaptopBanner />
      <div className="cards">
        <Card label="Status" value={<Tag value={u.status} />} />
        <Card label="Grade" value={ins?.overall_grade ?? '—'} note={ins ? `battery ${ins.battery_health_pct ?? '—'}%` : 'no inspection yet'} />
        <Card label="Capital invested" value={inr(u.capital_invested)} />
        <Card label="Bought for" value={inr(u.acquisition?.agreed_price)} note={u.acquisition ? `max was ${inr(u.acquisition.max_price)}` : 'not approved yet'} />
      </div>
      <Notice {...msg} />
      <div className="grid2">
        <div>
          <form className="form" onSubmit={(e) => { e.preventDefault(); act(() => authPost(`/api/laptops/units/${id}/transitions`, move), `Moved to ${move.to_status}.`) }}>
            <h2>Change status</h2>
            {u.allowed_next.length === 0 ? <Empty>No further moves from {u.status}.</Empty> : (
              <>
                <Field label="Move to">
                  <select aria-label="Move to" value={move.to_status} onChange={(e) => setMove({ ...move, to_status: e.target.value })} required>
                    <option value="">Choose…</option>
                    {u.allowed_next.map((x) => <option key={x}>{x}</option>)}
                  </select>
                </Field>
                <Field label="Reason"><input aria-label="Reason" value={move.reason} onChange={(e) => setMove({ ...move, reason: e.target.value })} required /></Field>
                <button type="submit">Change status</button>
              </>
            )}
          </form>
          <h2>Inspection</h2>
          {ins ? (
            <>
              <p>{ins.cpu} · {ins.ram_gb} GB · {ins.storage} · <Tag value={ins.check_status} /> {ins.simulated && <Tag value="SIMULATED" />}</p>
              {ins.blockers.length > 0 && <><strong>Blockers</strong><ul>{ins.blockers.map((b) => <li key={b}>{b}</li>)}</ul></>}
              {ins.repairs.length > 0 && <><strong>Repairs</strong><ul>{ins.repairs.map((b) => <li key={b}>{b}</li>)}</ul></>}
            </>
          ) : <Empty>No LaptopCheck report imported.</Empty>}
          <Field label="Upload LaptopCheck JSON"><input aria-label="LaptopCheck file" type="file" accept=".json,application/json" onChange={upload} /></Field>
          <h2>History</h2>
          <DataTable rows={u.history} columns={[
            { key: 'to', label: 'Status', render: (h) => <Tag value={h.to} /> },
            { key: 'reason', label: 'Reason' },
            { key: 'actor', label: 'By' },
            { key: 'at', label: 'When', render: (h) => h.at.slice(0, 16).replace('T', ' ') },
          ]} />
        </div>
        <div>
          {u.status === 'QUOTED' && <AcquisitionForm unit={u} onDone={unit.reload} />}
          <form className="form" onSubmit={(e) => { e.preventDefault(); act(() => authPost(`/api/laptops/units/${id}/costs`, cost), 'Cost recorded.') }}>
            <h2>Record a cost</h2>
            <Field label="Kind"><select aria-label="Cost kind" value={cost.kind} onChange={(e) => setCost({ ...cost, kind: e.target.value })}>{COST_KINDS.map((k) => <option key={k}>{k}</option>)}</select></Field>
            <Field label="Amount (₹)"><input aria-label="Cost amount" value={cost.amount} onChange={(e) => setCost({ ...cost, amount: e.target.value })} required /></Field>
            <Field label="What for"><input aria-label="Cost note" value={cost.note} onChange={(e) => setCost({ ...cost, note: e.target.value })} required /></Field>
            <button type="submit">Record cost</button>
          </form>
          <DataTable rows={u.costs} empty="No costs recorded." columns={[
            { key: 'kind', label: 'Kind' }, { key: 'note', label: 'For' },
            { key: 'amount', label: 'Amount', align: 'right', render: (c) => inr(c.amount) },
          ]} />
        </div>
      </div>
    </Page>
  )
}

// ---------------------------------------------------------------- prices

const EMPTY_SPEC = { manufacturer: '', model_family: '', cpu_generation: '', ram_gb: '', storage_gb: '', grade: '' }

export function LaptopPrices() {
  const list = useAuthApi('/api/laptops/price-observations')
  const [spec, setSpec] = useState(EMPTY_SPEC)
  const [quote, setQuote] = useState(null)
  const [obs, setObs] = useState({ ...EMPTY_SPEC, price: '', kind: 'LISTED_PRICE', source_ref: '', observed_at: '' })
  const [csvText, setCsvText] = useState('')
  const [msg, setMsg] = useState({})

  const runQuote = async (event) => {
    event.preventDefault()
    try { setQuote(await authPost('/api/laptops/pricing/quote', specBody(spec))); setMsg({}) } catch (error) { setMsg({ error }) }
  }
  const addObs = async (event) => {
    event.preventDefault()
    try {
      await authPost('/api/laptops/price-observations', { ...specBody(obs), price: obs.price, kind: obs.kind, source_ref: obs.source_ref, observed_at: `${obs.observed_at}T12:00:00+05:30` })
      setMsg({ result: 'Price recorded.' }); list.reload()
    } catch (error) { setMsg({ error }) }
  }
  const importCsv = async () => {
    try {
      const r = await authPost('/api/laptops/price-observations/import', { csv_text: csvText })
      setMsg({ result: `${r.created} recorded${r.errors.length ? `; ${r.errors.length} rejected: ${r.errors.join(' | ')}` : ''}` }); list.reload()
    } catch (error) { setMsg({ error }) }
  }

  return (
    <Page title="Laptop prices" subtitle="Observed prices with their source, and the maximum you should pay">
      <Notice {...msg} />
      <div className="grid2">
        <form className="form" onSubmit={runQuote}>
          <h2>What should I pay?</h2>
          <SpecFields spec={spec} onChange={setSpec} />
          <button type="submit">Get maximum buy price</button>
          <QuoteResult quote={quote} />
        </form>
        <form className="form" onSubmit={addObs}>
          <h2>Record a price you saw</h2>
          <SpecFields spec={obs} onChange={(next) => setObs({ ...obs, ...next })} />
          <Field label="Price (₹)"><input aria-label="Observed price" value={obs.price} onChange={(e) => setObs({ ...obs, price: e.target.value })} required /></Field>
          <Field label="Kind"><select aria-label="Observation kind" value={obs.kind} onChange={(e) => setObs({ ...obs, kind: e.target.value })}>{OBS_KINDS.map((k) => <option key={k}>{k}</option>)}</select></Field>
          <Field label="Source (link, or dealer + date)"><input aria-label="Source" value={obs.source_ref} onChange={(e) => setObs({ ...obs, source_ref: e.target.value })} required /></Field>
          <Field label="Date seen"><input aria-label="Date seen" type="date" value={obs.observed_at} onChange={(e) => setObs({ ...obs, observed_at: e.target.value })} required /></Field>
          <button type="submit">Record price</button>
          <h2>Import a CSV</h2>
          <textarea aria-label="Price CSV" rows={5} value={csvText} onChange={(e) => setCsvText(e.target.value)} placeholder="manufacturer,model_family,cpu_generation,ram_gb,storage_gb,grade,price,kind,source_ref,observed_at" />
          <button type="button" className="ghost" onClick={importCsv}>Import</button>
        </form>
      </div>
      <h2>Observations</h2>
      {list.error && <ErrorState error={list.error} onRetry={list.reload} />}
      {list.data && (
        <DataTable rows={list.data.observations} empty="No prices recorded yet." columns={[
          { key: 'model_family', label: 'Model', render: (o) => `${o.manufacturer} ${o.model_family}` },
          { key: 'cpu_generation', label: 'Gen' },
          { key: 'spec', label: 'RAM / SSD', render: (o) => `${o.ram_gb} / ${o.storage_gb} GB` },
          { key: 'grade', label: 'Grade' },
          { key: 'kind', label: 'Kind', render: (o) => <Tag value={o.kind} /> },
          { key: 'price', label: 'Price', align: 'right', render: (o) => inr(o.price) },
          { key: 'observed_at', label: 'Seen', render: (o) => o.observed_at.slice(0, 10) },
        ]} />
      )}
    </Page>
  )
}

// ---------------------------------------------------------------- leads

export function Leads() {
  const [kind, setKind] = useState('')
  const leads = useAuthApi(`/api/laptops/leads${kind ? `?kind=${kind}` : ''}`)
  const [lead, setLead] = useState({ kind: 'SUPPLIER', company: '', source: '', website: '', city: '', contact_name: '', email: '', phone: '' })
  const [csv, setCsv] = useState({ kind: 'SUPPLIER', csv_text: '' })
  const [activity, setActivity] = useState({ lead_id: '', kind: 'NOTE', stage: '', note: '', subject: '', due_at: '' })
  const [msg, setMsg] = useState({})
  const run = async (fn, ok) => { try { const r = await fn(); setMsg({ result: typeof ok === 'function' ? ok(r) : ok }); leads.reload() } catch (error) { setMsg({ error }) } }

  const activityBody = () => {
    const body = {}
    if (activity.note) body[activity.kind === 'OUTREACH_DRAFTED' ? 'text' : 'note'] = activity.note
    if (activity.subject) body.subject = activity.subject
    return {
      kind: activity.kind,
      stage: activity.stage || null,
      body,
      due_at: activity.due_at ? `${activity.due_at}T10:00:00+05:30` : null,
    }
  }
  const blank = (v) => v || null

  return (
    <Page title="Leads" subtitle="Suppliers who sell you laptops and buyers who need them">
      <Notice {...msg} />
      <Field label="Show">
        <select aria-label="Lead kind filter" value={kind} onChange={(e) => setKind(e.target.value)}>
          <option value="">All</option><option>SUPPLIER</option><option>BUYER</option>
        </select>
      </Field>
      {leads.error && <ErrorState error={leads.error} onRetry={leads.reload} />}
      {leads.data && (
        <DataTable rows={leads.data.leads} empty="No leads yet." columns={[
          { key: 'company', label: 'Company' },
          { key: 'kind', label: 'Kind' },
          { key: 'stage', label: 'Stage', render: (l) => <Tag value={l.stage} /> },
          { key: 'city', label: 'City' },
          { key: 'contact', label: 'Contact', render: (l) => [l.contact_name, l.email, l.phone].filter(Boolean).join(' · ') || '—' },
          { key: 'next_follow_up', label: 'Follow up', render: (l) => l.next_follow_up?.slice(0, 10) ?? '—' },
          { key: 'select', label: '', render: (l) => <button className="ghost" type="button" onClick={() => setActivity({ ...activity, lead_id: l.id })}>Log</button> },
        ]} />
      )}
      <div className="grid2">
        <form className="form" onSubmit={(e) => { e.preventDefault(); run(() => authPost('/api/laptops/leads', { ...lead, website: blank(lead.website), city: blank(lead.city), contact_name: blank(lead.contact_name), email: blank(lead.email), phone: blank(lead.phone) }), 'Lead added.') }}>
          <h2>Add a lead</h2>
          <Field label="Kind"><select aria-label="Lead kind" value={lead.kind} onChange={(e) => setLead({ ...lead, kind: e.target.value })}><option>SUPPLIER</option><option>BUYER</option></select></Field>
          {['company', 'source', 'website', 'city', 'contact_name', 'email', 'phone'].map((k) => (
            <Field key={k} label={k.replace('_', ' ')}><input aria-label={`Lead ${k}`} value={lead[k]} onChange={(e) => setLead({ ...lead, [k]: e.target.value })} required={k === 'company' || k === 'source'} /></Field>
          ))}
          <button type="submit">Add lead</button>
          <h2>Import a CSV</h2>
          <Field label="Kind"><select aria-label="CSV lead kind" value={csv.kind} onChange={(e) => setCsv({ ...csv, kind: e.target.value })}><option>SUPPLIER</option><option>BUYER</option></select></Field>
          <textarea aria-label="Lead CSV" rows={5} value={csv.csv_text} onChange={(e) => setCsv({ ...csv, csv_text: e.target.value })} placeholder="company,website,city,category,contact_name,designation,email,phone,source" />
          <button type="button" className="ghost" onClick={() => run(() => authPost('/api/laptops/leads/import', csv), (r) => `${r.created} added, ${r.duplicates.length} duplicate(s), ${r.errors.length} error(s)`)}>Import</button>
        </form>
        <form className="form" onSubmit={(e) => { e.preventDefault(); run(() => authPost(`/api/laptops/leads/${activity.lead_id}/activities`, activityBody()), 'Activity recorded.') }}>
          <h2>Log activity</h2>
          <Field label="Lead">
            <select aria-label="Activity lead" value={activity.lead_id} onChange={(e) => setActivity({ ...activity, lead_id: e.target.value })} required>
              <option value="">Choose…</option>
              {leads.data?.leads.map((l) => <option key={l.id} value={l.id}>{l.company}</option>)}
            </select>
          </Field>
          <Field label="What happened"><select aria-label="Activity kind" value={activity.kind} onChange={(e) => setActivity({ ...activity, kind: e.target.value })}>{ACTIVITY_KINDS.map((k) => <option key={k}>{k}</option>)}</select></Field>
          <Field label="New stage"><select aria-label="Stage" value={activity.stage} onChange={(e) => setActivity({ ...activity, stage: e.target.value })}><option value="">(unchanged)</option>{STAGES.map((k) => <option key={k}>{k}</option>)}</select></Field>
          <Field label="Subject (outreach drafts)"><input aria-label="Subject" value={activity.subject} onChange={(e) => setActivity({ ...activity, subject: e.target.value })} /></Field>
          <Field label="Note or draft text"><textarea aria-label="Note" value={activity.note} onChange={(e) => setActivity({ ...activity, note: e.target.value })} /></Field>
          <Field label="Follow-up date"><input aria-label="Follow-up date" type="date" value={activity.due_at} onChange={(e) => setActivity({ ...activity, due_at: e.target.value })} /></Field>
          <button type="submit">Record</button>
        </form>
      </div>
    </Page>
  )
}
