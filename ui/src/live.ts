import type { DetailRow, GatewayNode } from './demo'

type Link = {
  rxPackets: number | null; txPackets: number | null
  rxErrors: number | null; txErrors: number | null
  rxDropped: number | null; txDropped: number | null
  index: number; rxBps?: number; txBps?: number; up: boolean; mtu: number; rx: number | null; tx: number | null }
type Connection = { interface: string | null; link: Link | null }
type Probe = { ok: number; total: number; incidents: { start: number; recovered: number | null }[] }
type Echo = number | 'timeout' | 'too-large' | null
export type Point = {
  at: number; echo: Echo; df: Echo; dnsMs: number | null; httpsMs: number | null
  rxBps: number | null; txBps: number | null
}
export type Quality = {
  rttMs: number | null; sent: number; lost: number; mtu: number | null
  mtuStatus: 'confirmed' | 'too-large' | 'no-reply' | 'unknown'
  samples: Point[]
}
export type Measurement = { quality?: Quality | null; start: number; end: number; currentSession: boolean; checks: Partial<Record<'DNS' | 'HTTPS', Probe>> }
type Action = 'direct' | 'tunnel' | 'block'

export type Snapshot = {
  version: 1
  observedAt: number
  phase: 'unconfigured' | 'stopped' | 'starting' | 'ready'
  monitor?: { enabled: boolean; automatic: boolean; busy: boolean; error: string | null
    events: { at: number; message: string; warning: boolean }[] }
  policy: { verified: boolean; match: Action | null; default: Action | null }
  ingress: Connection
  wan: Connection
  vpn: Connection & {
    routeVerified: boolean
    handshake: number | null
    history: Measurement[] | null
    zapret2?: { queue: number; ready: boolean; listener: boolean; rules: boolean }
  }
}

const unknown = 'Нет данных'
const labels = { direct: 'DIRECT', tunnel: 'VPN', block: 'BLOCK' }

export function time(stamp?: number | null) {
  return stamp == null ? unknown : new Date(stamp * 1000).toISOString().slice(0, 19).replace('T', ' ') + ' UTC'
}

function linkStatus(link?: Link | null) {
  if (!link) return unknown
  return link.up ? 'Интерфейс поднят' : 'Интерфейс выключен'
}

export function rate(bytes?: number | null) {
  if (bytes == null) return '—'
  const bits = bytes * 8
  if (bits >= 1e6) return (bits / 1e6).toLocaleString('ru', { maximumFractionDigits: 2 }) + ' Мбит/с'
  return (bits / 1000).toLocaleString('ru', { maximumFractionDigits: 2 }) + ' кбит/с'
}

export function linkRates(next: Snapshot, previous: Snapshot | null) {
  if (!previous) return
  const seconds = next.observedAt - previous.observedAt
  if (seconds <= 0 || seconds > 30) return
  for (const id of ['ingress', 'wan', 'vpn'] as const) {
    const link = next[id].link
    const old = previous[id].link
    if (!link?.up || !old?.up || link.index == null || link.index !== old.index || next[id].interface !== previous[id].interface) continue
    for (const key of ['rx', 'tx'] as const) {
      const now = link[key], before = old[key]
      if (now !== null && before !== null && now >= before) link[key === 'rx' ? 'rxBps' : 'txBps'] = (now - before) / seconds
    }
  }
}

function counters(link?: Link | null): DetailRow[] {
  const pair = (rx?: number | null, tx?: number | null) =>
    [rx, tx].map(value => value?.toLocaleString('ru') ?? '—').join(' / ')
  return [
    ['Пакеты RX / TX', pair(link?.rxPackets, link?.txPackets)],
    ['Ошибки RX / TX', pair(link?.rxErrors, link?.txErrors)],
    ['Отброшено RX / TX', pair(link?.rxDropped, link?.txDropped)],
    ['Скорость RX', rate(link?.rxBps)], ['Скорость TX', rate(link?.txBps)],
    ['RX интерфейса', link?.rx == null ? unknown : `${link.rx.toLocaleString('ru-RU')} Б`],
    ['TX интерфейса', link?.tx == null ? unknown : `${link.tx.toLocaleString('ru-RU')} Б`],
  ]
}

export function liveTopology(snapshot: Snapshot | null): GatewayNode[] {
  const policy = snapshot?.policy
  const ingress = snapshot?.ingress
  const wan = snapshot?.wan
  const vpn = snapshot?.vpn
  const current = vpn?.history?.find(record => record.currentSession)
  const last = current ?? vpn?.history?.[0]
  const fresh = current && snapshot && snapshot.observedAt - current.end <= 180 && snapshot.observedAt >= current.end
  const quality = fresh ? current?.quality : null
  const packetWarning = quality && (quality.lost > 0 || ['too-large', 'no-reply'].includes(quality.mtuStatus))
  const probeFails = fresh && Object.values(current?.checks ?? {}).some(probe => probe.ok < probe.total)
  const policyStatus = snapshot?.phase === 'stopped' ? 'Шлюз остановлен'
    : snapshot?.phase === 'starting' ? 'Запуск шлюза'
    : policy?.verified ? 'Правила подтверждены'
    : snapshot?.phase === 'ready' ? 'Правила не подтверждены' : unknown
  const z = vpn?.zapret2
  const zapret: GatewayNode['zapret'] = !vpn?.interface ? undefined
    : !z ? { text: 'Выкл', tone: 'neutral' }
    : snapshot?.phase !== 'ready' ? { text: 'Ожидание', tone: 'neutral' }
    : z.ready ? { text: 'Вкл', tone: 'ok' } : { text: 'Сбой', tone: 'warn' }
  const zapretChecks: DetailRow[] = []
  if (vpn?.interface) {
    zapretChecks.push(['zapret2', !z ? 'Не настроен' : `NFQUEUE ${z.queue}`, zapret?.tone])
    if (z && snapshot?.phase === 'ready') {
      zapretChecks.push(['Обработчик очереди', z.listener ? 'Подключён' : 'Не подтверждён', z.listener ? 'ok' : 'warn'],
        ['Правила входа и выхода', z.rules ? 'Подтверждены' : 'Не подтверждены', z.rules ? 'ok' : 'warn'])
    }
  }
  const zapretWarning = snapshot?.phase === 'ready' && vpn?.zapret2?.ready === false
  const vpnStatus = snapshot?.phase === 'ready' && vpn?.interface && !vpn.routeVerified ? 'Маршрут не подтверждён'
    : zapretWarning ? 'Профиль zapret2 недоступен'
    : probeFails ? 'Сбои в последнем замере'
    : packetWarning ? 'Проверьте ICMP и MTU'
    : vpn?.routeVerified ? 'Маршрут подтверждён' : unknown
  const vpnWarning = zapretWarning || packetWarning || probeFails || Boolean(snapshot?.phase === 'ready' && vpn?.interface && !vpn.routeVerified)
  const probes: DetailRow[] = (['DNS', 'HTTPS'] as const).map(protocol => {
    const stats = last?.checks[protocol]
    return [protocol, stats ? `${stats.ok} из ${stats.total} ответили` : 'Нет замеров',
      stats && stats.ok < stats.total ? 'warn' : 'neutral']
  })
  const transitions = (snapshot?.monitor?.events ?? []).map(item => ({
    stamp: item.at, row: [time(item.at), item.message, item.warning ? 'warn' : 'neutral'] as DetailRow,
  }))
  const events = (vpn?.history ?? []).flatMap(record => Object.entries(record.checks).flatMap(([protocol, stats]) =>
    stats.incidents.flatMap(({ start, recovered }) => {
      const suffix = record.currentSession ? '' : ' · прошлая сессия'
      const observed = [{ stamp: start, row: [time(start), `${protocol} · нет ответа${suffix}`, 'warn'] as DetailRow }]
      if (recovered != null) {
        observed.push({ stamp: recovered, row: [time(recovered), `${protocol} · ответ получен${suffix}`, 'ok'] })
      }
      return observed
    }),
  )).concat(transitions).sort((a, b) => b.stamp - a.stamp).slice(0, 20).map(event => event.row)
  const emptyEvents: DetailRow[] = [['Журнал', unknown]]
  return [
    {
      id: 'client', title: 'Клиентский вход', role: 'Вход', location: ingress?.interface ?? 'VPS 1',
      status: linkStatus(ingress?.link), tone: ingress?.link?.up === false ? 'warn' : 'neutral',
      details: {
        checks: [['Интерфейс', linkStatus(ingress?.link)], ['Состояние клиента', unknown]],
        settings: [['Интерфейс', ingress?.interface ?? unknown], ['MTU', String(ingress?.link?.mtu ?? unknown)]],
        events: emptyEvents, metrics: counters(ingress?.link),
      },
    },
    {
      id: 'gateway', title: 'APM-шлюз', role: 'Политика', location: 'VPS 1',
      status: policyStatus, tone: policy?.verified ? 'ok' : snapshot?.phase === 'ready' ? 'warn' : 'neutral',
      details: {
        checks: [['Политика шлюза', policyStatus]],
        settings: [['Из списка', policy?.match ? labels[policy.match] : unknown],
          ['По умолчанию', policy?.default ? labels[policy.default] : unknown]],
        events: transitions.length ? transitions.map(item => item.row) : emptyEvents, metrics: [['Счётчики правил', unknown]],
      },
    },
    {
      id: 'direct', title: 'Прямой выход', role: 'DIRECT', location: wan?.interface ?? 'VPS 1',
      status: linkStatus(wan?.link), tone: wan?.link?.up === false ? 'warn' : 'neutral',
      details: {
        checks: [['Интерфейс', linkStatus(wan?.link)], ['Замер доступности', unknown]],
        settings: [['WAN', wan?.interface ?? unknown], ['MTU', String(wan?.link?.mtu ?? unknown)]], events: emptyEvents, metrics: counters(wan?.link),
      },
    },
    {
      id: 'vpn', title: 'Туннель VPN', role: 'VPN', location: 'VPS 1 → VPS 2',
      zapret, status: vpnStatus, tone: vpnWarning ? 'warn' : vpn?.routeVerified ? 'ok' : 'neutral',
      details: {
        checks: [
          ...zapretChecks, ['Интерфейс', linkStatus(vpn?.link)],
          ['Маршрут VPN', vpn?.routeVerified ? 'Подтверждён' : 'Не подтверждён'],
          ['Последний handshake', time(vpn?.handshake)], ...probes,
          ['Окончание замера', time(last?.end)],
          ['Сессия замера', last ? (last.currentSession ? 'Текущая' : 'Прошлая') : unknown],
        ],
        settings: [['Протокол', 'AmneziaWG · UDP'], ['Интерфейс', vpn?.interface ?? unknown], ['MTU', vpn?.link ? String(vpn.link.mtu) : unknown],
          ['zapret2', z ? `NFQUEUE ${z.queue} · UDP между VPS` : 'Не настроен'],
          ['DNS и ICMP', '1.1.1.1'], ['HTTPS', 'dns.google · 8.8.8.8'],
          ['Автозамер', snapshot?.monitor?.automatic ? '12 с каждую минуту' : 'Выключен']],
        events: events.length ? events : [['Журнал', vpn?.history === null ? 'История недоступна'
          : vpn?.history?.length ? 'Сбоев в сохранённых замерах нет' : 'Нет сохранённых замеров']],
        metrics: [...counters(vpn?.link), ['Средний RTT', last?.quality?.rttMs != null ? last.quality.rttMs + ' мс' : unknown],
          ['ICMP без ответа', last?.quality?.sent ? last.quality.lost + ' из ' + last.quality.sent : unknown],
          ['Длительность замера', last ? `${Math.round(last.end - last.start)} с` : unknown]],
      },
    },
    {
      id: 'block', title: 'Блокировка', role: 'BLOCK', location: 'VPS 1 · политика',
      status: 'Действие политики', tone: 'neutral',
      details: {
        checks: [['Политика шлюза', policyStatus]], settings: [['Действие', 'BLOCK']],
        events: transitions.length ? transitions.map(item => item.row) : emptyEvents, metrics: [['Счётчики правил', unknown]],
      },
    },
  ]
}
