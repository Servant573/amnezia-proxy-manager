import type { DraftLink, GatewaySettings, TopologyDraft } from './draft'

type IspRoute = { link: DraftLink; title: string }

export function inspectGateway(draft: TopologyDraft, settings: GatewaySettings) {
  const problems: string[] = []
  const nodes = new Map(draft.nodes.map(node => [node.id, node]))
  const connected = new Set<string>()
  const isp: IspRoute[] = []
  const tunnels: DraftLink[] = []
  for (const link of draft.links) {
    const source = nodes.get(link.source)
    const target = nodes.get(link.target)
    if (source) connected.add(source.id)
    if (target) connected.add(target.id)
    if (source?.kind === 'gateway' && (target?.kind === 'vps' || target?.kind === 'external-vpn') && link.protocol === 'AmneziaWG') {
      tunnels.push(link)
    } else if (source?.kind === 'gateway' && target?.kind === 'isp-proxy'
        && (link.protocol === 'HTTP' || link.protocol === 'SOCKS5')) {
      isp.push({ link, title: target.title })
      if (!link.host || !link.port || !link.ispCidrs?.trim()) {
        problems.push('Укажите адрес прокси, порт и список IPv4/CIDR на связи с «' + target.title + '».')
      }
    } else if (source?.kind !== 'client' || target?.kind !== 'gateway' || link.protocol !== 'AmneziaWG') {
      problems.push('Связь «' + (source?.title ?? link.source) + ' → ' + (target?.title ?? link.target)
        + '» (' + link.protocol + ') нельзя включить в конфиг шлюза.')
    }
  }
  const detached = draft.nodes.filter(node => node.kind !== 'gateway' && !connected.has(node.id))
  if (detached.length) problems.push('Подключите или удалите узлы без связей — ' + detached.map(node => node.title).join(', ') + '.')
  if (tunnels.length > 1) problems.push('Конфиг APM поддерживает один исходящий VPN-туннель. Выберите одну связь.')

  const usesTunnel = Boolean(settings.match === 'tunnel' || settings.fallback === 'tunnel'
    || settings.forceCidrs.trim() || settings.forceUrls.trim())
  if (usesTunnel && !tunnels.length) problems.push('Для выбранной политики добавьте исходящую связь AmneziaWG от шлюза.')
  if (!usesTunnel && tunnels.length) problems.push('Укажите действие VPN или назначения для принудительного VPN, чтобы задействовать исходящую связь.')
  if (settings.match !== settings.fallback && !settings.cidrs.trim() && !settings.urls.trim()) {
    problems.push('Для разных действий укажите назначения обычного списка или URL его источника.')
  }
  if (isp.length > 32) problems.push('Шлюз поддерживает до 32 ISP-прокси.')
  return { isp, problems, usesTunnel, tunnel: tunnels.length === 1 ? tunnels[0] : undefined }
}

export function renderGatewayConfig(settings: GatewaySettings, usesTunnel: boolean, link: DraftLink | undefined, profile: string,
    isp: IspRoute[], credentials?: { user: string; password: string }[]) {
  const rows = [
    '# APM · конфиг входного шлюза',
    'GATEWAY_ON=on',
    'PROXY_ON=off',
    'VPN_ON=' + (usesTunnel ? 'on' : 'off'),
    'GATEWAY_INGRESS_IF="' + settings.ingress.trim() + '"',
    'GATEWAY_WAN_IF="' + settings.wan.trim() + '"',
    '',
    'GATEWAY_MATCH_ACTION=' + settings.match,
    'GATEWAY_DEFAULT_ACTION=' + settings.fallback,
  ]
  const lists = {
    GATEWAY_CIDRS: settings.cidrs, GATEWAY_CIDR_URLS: settings.urls,
    GATEWAY_FORCE_TUNNEL_CIDRS: settings.forceCidrs, GATEWAY_FORCE_TUNNEL_CIDR_URLS: settings.forceUrls,
  }
  for (const [key, value] of Object.entries(lists)) {
    const normalized = value.trim().replace(/\s+/g, ' ')
    if (normalized) rows.push(key + '="' + normalized + '"')
  }
  if (isp.length) {
    const routes = isp.map(({ link, title }, i) => ({
      name: title,
      protocol: link.protocol, host: link.host, port: link.port,
      cidrs: link.ispCidrs?.trim().replace(/\s+/g, ' '),
      ...(link.ispAuth ? credentials?.[i] ?? { user: '••••', password: '••••' } : {}),
    }))
    rows.push('GATEWAY_ISP_ROUTES=' + JSON.stringify(routes))
  }
  if (usesTunnel) {
    rows.push('', 'WG_INTERFACE="' + settings.tunnel.trim() + '"')
    if (link?.mtu != null) rows.push('WG_MTU=' + link.mtu)
    if (link?.zapret2Queue != null) rows.push('GATEWAY_ZAPRET2_QUEUE=' + link.zapret2Queue)
    rows.push('VPN_LINK="' + profile + '"')
  }
  return rows.join('\n') + '\n'
}

export function endpointMatches(link: DraftLink, endpoint: string) {
  const separator = endpoint.lastIndexOf(':')
  const host = endpoint.slice(0, separator).replace(/^\[|\]$/g, '').replace(/\.$/, '').toLowerCase()
  return (!link.host || link.host.replace(/\.$/, '').toLowerCase() === host)
    && (link.port === null || link.port === Number(endpoint.slice(separator + 1)))
}
