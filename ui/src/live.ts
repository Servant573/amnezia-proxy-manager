import type { DetailRow, GatewayNode } from './demo'

type Link = { up: boolean; mtu: number; rx: number | null; tx: number | null }
type Connection = { interface: string | null; link: Link | null }
type Probe = { ok: number; total: number; incidents: { start: number; recovered: number | null }[] }
type Measurement = { start: number; end: number; currentSession: boolean; checks: Partial<Record<'DNS' | 'HTTPS', Probe>> }
type Action = 'direct' | 'tunnel' | 'block'

export type Snapshot = {
  version: 1
  observedAt: number
  phase: 'unconfigured' | 'stopped' | 'starting' | 'ready'
  policy: { verified: boolean; match: Action | null; default: Action | null }
  ingress: Connection
  wan: Connection
  vpn: Connection & {
    routeVerified: boolean
    handshake: number | null
    history: Measurement[] | null
    zapret2?: { queue: number; ready: boolean }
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

function counters(link?: Link | null): DetailRow[] {
  return [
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
  const probeFails = Object.values(current?.checks ?? {}).some(probe => probe.ok < probe.total)
  const policyStatus = snapshot?.phase === 'stopped' ? 'Шлюз остановлен'
    : snapshot?.phase === 'starting' ? 'Запуск шлюза'
    : policy?.verified ? 'Правила подтверждены'
    : snapshot?.phase === 'ready' ? 'Правила не подтверждены' : unknown
  const zapretWarning = snapshot?.phase === 'ready' && vpn?.zapret2?.ready === false
  const vpnStatus = snapshot?.phase === 'ready' && vpn?.interface && !vpn.routeVerified ? 'Маршрут не подтверждён'
    : zapretWarning ? 'Профиль zapret2 недоступен'
    : probeFails ? 'Сбои в последнем замере'
    : vpn?.routeVerified ? 'Маршрут подтверждён' : unknown
  const vpnWarning = zapretWarning || probeFails || Boolean(snapshot?.phase === 'ready' && vpn?.interface && !vpn.routeVerified)
  const probes: DetailRow[] = (['DNS', 'HTTPS'] as const).map(protocol => {
    const stats = last?.checks[protocol]
    return [protocol, stats ? `${stats.ok} из ${stats.total} ответили` : 'Нет замеров',
      stats && stats.ok < stats.total ? 'warn' : 'neutral']
  })
  const events = (vpn?.history ?? []).flatMap(record => Object.entries(record.checks).flatMap(([protocol, stats]) =>
    stats.incidents.flatMap(({ start, recovered }) => {
      const suffix = record.currentSession ? '' : ' · прошлая сессия'
      const observed = [{ stamp: start, row: [time(start), `${protocol} · нет ответа${suffix}`, 'warn'] as DetailRow }]
      if (recovered != null) {
        observed.push({ stamp: recovered, row: [time(recovered), `${protocol} · ответ получен${suffix}`, 'ok'] })
      }
      return observed
    }),
  )).sort((a, b) => b.stamp - a.stamp).slice(0, 20).map(event => event.row)
  const emptyEvents: DetailRow[] = [['Журнал', unknown]]
  return [
    {
      id: 'client', title: 'Клиентский вход', role: 'Вход', location: ingress?.interface ?? 'VPS 1',
      status: linkStatus(ingress?.link), tone: 'neutral',
      details: {
        checks: [['Интерфейс', linkStatus(ingress?.link)], ['Состояние клиента', unknown]],
        settings: [['Интерфейс', ingress?.interface ?? unknown]],
        events: emptyEvents, metrics: counters(ingress?.link),
      },
    },
    {
      id: 'gateway', title: 'APM-шлюз', role: 'Политика', location: 'VPS 1',
      status: policyStatus, tone: policy?.verified ? 'ok' : 'neutral',
      details: {
        checks: [['Политика шлюза', policyStatus]],
        settings: [['Из списка', policy?.match ? labels[policy.match] : unknown],
          ['По умолчанию', policy?.default ? labels[policy.default] : unknown]],
        events: emptyEvents, metrics: [['Счётчики правил', unknown]],
      },
    },
    {
      id: 'direct', title: 'Прямой выход', role: 'DIRECT', location: wan?.interface ?? 'VPS 1',
      status: linkStatus(wan?.link), tone: 'neutral',
      details: {
        checks: [['Интерфейс', linkStatus(wan?.link)], ['Замер доступности', unknown]],
        settings: [['WAN', wan?.interface ?? unknown]], events: emptyEvents, metrics: counters(wan?.link),
      },
    },
    {
      id: 'vpn', title: 'Туннель VPN', role: 'VPN', location: 'VPS 1 → VPS 2',
      status: vpnStatus, tone: vpnWarning ? 'warn' : vpn?.routeVerified ? 'ok' : 'neutral',
      details: {
        checks: [
          ['Последний handshake', time(vpn?.handshake)], ...probes,
          ...(vpn?.zapret2 ? [['zapret2', vpn.zapret2.ready ? 'Очередь подключена' : 'Очередь или правила недоступны',
            vpn.zapret2.ready ? 'ok' : 'warn'] as DetailRow] : []),
          ['Окончание замера', time(last?.end)],
          ['Сессия замера', last ? (last.currentSession ? 'Текущая' : 'Прошлая') : unknown],
        ],
      settings: [['Интерфейс', vpn?.interface ?? unknown], ['MTU', vpn?.link ? String(vpn.link.mtu) : unknown],
        ...(vpn?.zapret2 ? [['NFQUEUE zapret2', String(vpn.zapret2.queue)] as DetailRow] : [])],
        events: events.length ? events : [['Журнал', vpn?.history === null ? 'История недоступна'
          : vpn?.history?.length ? 'Сбоев в сохранённых замерах нет' : 'Нет сохранённых замеров']],
        metrics: [...counters(vpn?.link), ['Длительность замера', last ? `${Math.round(last.end - last.start)} с` : unknown]],
      },
    },
    {
      id: 'block', title: 'Блокировка', role: 'BLOCK', location: 'VPS 1 · политика',
      status: 'Действие политики', tone: 'neutral',
      details: {
        checks: [['Политика шлюза', policyStatus]], settings: [['Действие', 'BLOCK']],
        events: emptyEvents, metrics: [['Счётчики правил', unknown]],
      },
    },
  ]
}
