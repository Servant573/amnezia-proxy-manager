import type { XYPosition } from '@xyflow/vue'

export const nodeKinds = {
  client: 'Устройство',
  vps: 'Сервер',
  'external-vpn': 'Внешний VPN',
  proxy: 'Прокси',
  'isp-proxy': 'ISP-прокси',
} as const

export type DraftKind = keyof typeof nodeKinds
export type Protocol = 'AmneziaWG' | 'HTTP' | 'SOCKS5'

export type DraftNode = {
  id: string
  kind: DraftKind | 'gateway'
  title: string
  position: XYPosition
}

export type LinkSettings = {
  protocol: Protocol
  host: string
  port: number | null
  mtu: number | 'auto' | 'profile' | 'adaptive' | null
  profileMtu: number | null
  ispCidrs?: string
  ispAuth?: boolean
  zapret2Queue?: number | null
}

export type DraftLink = LinkSettings & {
  id: string
  source: string
  target: string
}

export const gatewayActions = { block: 'BLOCK', direct: 'DIRECT', tunnel: 'VPN' } as const
export type GatewayAction = keyof typeof gatewayActions

export type DestinationList = {
  id: string
  name: string
  target: string
  cidrs: string
  urls: string
}

export type GatewaySettings = {
  lists?: DestinationList[]
  ingress: string
  wan: string
  tunnel: string
  match: GatewayAction
  fallback: GatewayAction
  cidrs: string
  urls: string
  forceCidrs: string
  forceUrls: string
}

export const defaultGatewaySettings: GatewaySettings = {
  ingress: 'awg-in', wan: 'eth0', tunnel: 'awg-out', match: 'block', fallback: 'block',
  cidrs: '', urls: '', forceCidrs: '', forceUrls: '',
}

export type TopologyDraft = {
  nodes: DraftNode[]
  links: DraftLink[]
  gateway?: GatewaySettings
}

export const draftStorageKey = 'apm.topology-draft.v1'

export function newDraft(): TopologyDraft {
  return {
    nodes: [{ id: 'gateway', kind: 'gateway', title: 'APM-шлюз', position: { x: 0, y: 0 } }],
    links: [],
  }
}

type LinkEndpoint = Pick<DraftNode, 'id' | 'kind'>

export function protocolsFor(source: LinkEndpoint, target: LinkEndpoint): Protocol[] {
  if (source.id === target.id || target.kind === 'client') return []
  if (source.kind === 'client') return target.kind === 'gateway' || target.kind === 'vps' ? ['AmneziaWG'] : []
  if (source.kind !== 'gateway' && source.kind !== 'vps') return []
  return target.kind === 'proxy' || target.kind === 'isp-proxy' ? ['HTTP', 'SOCKS5'] : ['AmneziaWG']
}
