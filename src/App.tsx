import { useCallback, useEffect, useState } from 'react'
import type { FormEvent } from 'react'
import { isSupabaseConfigured, supabase } from './lib/supabase'

type Profile = { participant_id: string; display_name: string; is_organizer: boolean }
type Task = { id: string; title: string; description: string; category: string; duration_minutes: number | null; planning: string; budget: string; constraints: string | null }
type DayRow = { calendar_date: string; task_id: string; opened_at: string; original_title: string | null; original_description: string | null; task?: Task }
type OpenResult = { calendar_date: string; opened_at: string; original_title: string; original_description: string; task: Task }

const days = Array.from({ length: 24 }, (_, i) => i + 1)
const symbols = ['✦','❄','✧','❋','✦','❅','✧','❋']
const names = ['Лена', 'Маша', 'Полина']
function zurichDate() {
  const parts = new Intl.DateTimeFormat('en-CA', { timeZone: 'Europe/Zurich', year: 'numeric', month: '2-digit', day: '2-digit' }).formatToParts(new Date())
  const get = (type: string) => parts.find(p => p.type === type)?.value ?? ''
  return `${get('year')}-${get('month')}-${get('day')}`
}
function dateForDay(n: number) { return `2026-12-${String(n).padStart(2, '0')}` }
function categoryName(category: string) {
  return ({ small: 'Маленькое задание', call: 'Время вместе · созвон', quest: 'Мини-квест', meeting: 'Личная встреча' } as Record<string, string>)[category] ?? 'Наш сюрприз'
}
function planningName(value: string) {
  return ({ spontaneous: 'Можно спонтанно', plan_ahead: 'Лучше договориться заранее', coordinate_all: 'Нужно согласовать время всех троих' } as Record<string, string>)[value] ?? value
}
function budgetName(value: string) {
  return ({ free: 'Бесплатно', under_500: 'До 500 ₽', over_500: 'Более 500 ₽', unknown: 'Бюджет не указан' } as Record<string, string>)[value] ?? value
}

export default function App() {
  const [profile, setProfile] = useState<Profile | null>(null)
  const [token, setToken] = useState('')
  const [loading, setLoading] = useState(true)
  const [signingIn, setSigningIn] = useState(false)
  const [error, setError] = useState('')
  const [daysOpened, setDaysOpened] = useState<Record<string, DayRow>>({})
  const [selected, setSelected] = useState<OpenResult | DayRow | null>(null)
  const [opening, setOpening] = useState(false)
  const [notice, setNotice] = useState('')

  const loadCalendar = useCallback(async () => {
    if (!supabase) return
    const { data, error: daysError } = await supabase.from('calendar_days').select('calendar_date,task_id,opened_at,original_title,original_description').order('calendar_date')
    if (daysError) { setError('Не удалось загрузить календарь: ' + daysError.message); return }
    const rows = (data ?? []) as DayRow[]
    const ids = rows.map(row => row.task_id)
    let tasksById: Record<string, Task> = {}
    if (ids.length) {
      const { data: tasks, error: tasksError } = await supabase.from('tasks').select('id,title,description,category,duration_minutes,planning,budget,constraints').in('id', ids)
      if (tasksError) { setError('Не удалось загрузить задания: ' + tasksError.message); return }
      tasksById = Object.fromEntries((tasks ?? []).map((task: Task) => [task.id, task]))
    }
    setDaysOpened(Object.fromEntries(rows.map(row => [row.calendar_date, { ...row, task: tasksById[row.task_id] }])))
  }, [])

  const loadProfile = useCallback(async () => {
    if (!supabase) return null
    const { data, error: profileError } = await supabase.rpc('get_my_participant')
    if (profileError) throw profileError
    const row = Array.isArray(data) ? data[0] : data
    return (row ?? null) as Profile | null
  }, [])

  useEffect(() => {
    let active = true
    async function init() {
      if (!supabase) { setLoading(false); return }
      try {
        const { data: { session } } = await supabase.auth.getSession()
        if (session) {
          const current = await loadProfile()
          if (active && current) { setProfile(current); await loadCalendar() }
        }
      } catch (e) {
        if (active) setError(e instanceof Error ? e.message : 'Не удалось проверить вход')
      } finally { if (active) setLoading(false) }
    }
    void init()
    return () => { active = false }
  }, [loadCalendar, loadProfile])

  async function signIn(e: FormEvent) {
    e.preventDefault()
    if (!supabase || !token.trim()) return
    setSigningIn(true); setError('')
    try {
      const { data: sessionData, error: sessionError } = await supabase.auth.getSession()
      if (!sessionData.session) {
        const { error: authError } = await supabase.auth.signInAnonymously()
        if (authError) throw authError
      } else if (sessionError) throw sessionError
      const { error: claimError } = await supabase.rpc('claim_participant_invite', { p_token: token.trim() })
      if (claimError) throw claimError
      const current = await loadProfile()
      if (!current) throw new Error('Приглашение принято, но профиль не найден. Обновите страницу.')
      setProfile(current); setToken(''); await loadCalendar()
    } catch (e) {
      setError(e instanceof Error ? e.message : 'Не удалось войти. Проверьте код приглашения.')
    } finally { setSigningIn(false) }
  }

  async function openDay(n: number) {
    if (!supabase || !profile) return
    const date = dateForDay(n)
    const existing = daysOpened[date]
    if (existing) { setSelected(existing); return }
    const today = zurichDate()
    if (date > today) { setNotice('Это окошко пока закрыто. Возвращайтесь в нужный день ✨'); return }
    if (date < today) { setNotice('Этот день уже прошёл — пропущенные окошки не накапливаются.'); return }
    setOpening(true); setError(''); setNotice('')
    try {
      const { data, error: openError } = await supabase.rpc('open_advent_day')
      if (openError) throw openError
      const result = data as OpenResult
      setSelected(result)
      await loadCalendar()
    } catch (e) {
      setError(e instanceof Error ? e.message : 'Не удалось открыть задание')
    } finally { setOpening(false) }
  }

  const today = zurichDate()
  return <main className="shell">
    <header className="top"><a className="brand" href="./">✳ <span>наша маленькая зима</span></a><span className="year">ДЕКАБРЬ · 2026</span></header>
    <section className="hero"><p className="eyebrow">✦ ТРИ ПОДРУГИ · ОДИН АДВЕНТ ✦</p><h1>24 повода<br/><em>быть ближе</em></h1><p className="intro">Маленькие сюрпризы, общие истории и немного рождественского волшебства — каждый день до праздника.</p><div className="friends">{names.map((name, i) => <span key={name}>{i > 0 && <i>✦</i>}{name}</span>)}</div></section>
    {!isSupabaseConfigured && <section className="login-card"><h2>Подключение ещё не настроено</h2><p>Не удалось получить настройки Supabase. Проверьте секреты GitHub Actions и повторите сборку.</p></section>}
    {isSupabaseConfigured && !profile && <section className="login-card"><p className="eyebrow small">ВАШ ЛИЧНЫЙ КЛЮЧИК</p><h2>Войдите в наш адвент</h2><p>Введите персональный код-приглашение, который получила именно ты. После входа календарь будет помнить твой профиль на этом устройстве.</p><form onSubmit={signIn}><input value={token} onChange={e => setToken(e.target.value)} placeholder="Код приглашения" autoComplete="off" required/><button className="action" disabled={signingIn || loading}>{signingIn ? 'Открываем дверь…' : 'Войти в календарь'}</button></form>{loading && <p className="login-hint">Проверяем сохранённый вход…</p>}</section>}
    {profile && <section className="welcome-line"><span>Ты вошла как <b>{profile.display_name}</b></span><button onClick={async () => { await supabase?.auth.signOut(); setProfile(null); setDaysOpened({}); setSelected(null) }}>Выйти</button></section>}
    {profile && <section className="calendar-wrap"><div className="calendar-title"><div><p className="eyebrow small">ОТКРЫВАЙТЕ ПО ОДНОМУ</p><h2>Ваш декабрьский календарь</h2></div><span className="total">24 <small>дня</small></span></div><div className="calendar">{days.map(n => {
      const date = dateForDay(n); const opened = daysOpened[date]; const isToday = date === today; const future = date > today
      return <button key={n} disabled={future || opening} className={`door tone-${(n-1)%8} ${isToday?'today':''} ${opened?'opened':''} ${future?'future':''}`} onClick={() => void openDay(n)} aria-label={`День ${n}`}><span className="num">{String(n).padStart(2,'0')}</span><span className="orn">{opened?'✧':symbols[(n-1)%8]}</span><span className="door-label">{opened?'открыто':isToday?'сегодня':future?'скоро':'закрыто'}</span></button>
    })}</div><div className="legend"><span>🟡 Сегодня</span><span>✧ Открытое задание</span><span>❄ Будущие дни закрыты</span></div></section>}
    {notice && <p className="notice">{notice}</p>}{error && <p className="error-message">{error}</p>}
    <footer><b>✳</b><p>С любовью, для вас троих</p><small>ЛЕНА · МАША · ПОЛИНА</small></footer>
    {selected && <div className="backdrop" onClick={() => setSelected(null)}><section className="modal task-modal" role="dialog" aria-modal="true" onClick={e => e.stopPropagation()}><button className="close" onClick={() => setSelected(null)}>×</button><b className="spark">✧</b><p className="eyebrow">ВАШЕ ОБЩЕЕ ЗАДАНИЕ</p><h2>{selected.task?.title ?? ('original_title' in selected ? selected.original_title : '')}</h2><p>{selected.task?.description ?? ('original_description' in selected ? selected.original_description : '')}</p>{selected.task && <div className="task-meta"><span>{categoryName(selected.task.category)}</span>{selected.task.duration_minutes && <span>Около {selected.task.duration_minutes} мин.</span>}<span>{planningName(selected.task.planning)}</span><span>{budgetName(selected.task.budget)}</span></div>}{selected.task?.constraints && <p className="task-note">{selected.task.constraints}</p>}<p className="shared-note">Это задание общее для вас троих. Каждая может выполнить его в удобное время.</p><button className="action" onClick={() => setSelected(null)}>Понятно</button></section></div>}
  </main>
}
