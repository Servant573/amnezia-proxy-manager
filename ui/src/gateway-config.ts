import type { DraftLink, GatewaySettings, TopologyDraft } from './draft'

type IspRoute = { link: DraftLink; title: string }

type Policy = GatewaySettings & { blocked: string; blockUrls: string }

function compileLists(settings: GatewaySettings, isp: IspRoute[], problems: string[]): Policy {
  const policy = { ...settings, blocked: '', blockUrls: '' }
  const names = new Set<string>()
  const ranges: { start: number; end: number; name: string; target: string }[] = []
  for (const list of settings.lists ?? []) {
    const name = list.name.trim()
    const key = name.toLowerCase()
    if (!name || names.has(key)) problems.push('Укажите уникальное имя каждого списка.')
    names.add(key)
    const cidrs = list.cidrs.replace(/[,\s]+/g, ' ').trim()
    const urls = list.urls.trim()
    if (!cidrs && !urls) problems.push('«' + name + '» — добавьте адреса или источник.')
    for (const item of cidrs.split(' ').filter(Boolean)) {
      const [address, bits = '32'] = item.split('/')
      const octets = address.split('.')
      const size = 2 ** (32 - Number(bits))
      const start = octets.reduce((value, part) => value * 256 + Number(part), 0)
      if (!/^(?:\d{1,3}\.){3}\d{1,3}(?:\/(?:[0-9]|[12]\d|3[0-2]))?$/.test(item)
          || octets.some(part => Number(part) > 255 || String(Number(part)) !== part) || start % size !== 0) {
        problems.push('«' + name + '» — проверьте IPv4 или адрес сети CIDR «' + item + '».')
        break
      }
      ranges.push({ start, end: start + size - 1, name, target: list.target })
    }
    if (list.target === 'block') {
      policy.blocked += ' ' + cidrs
      policy.blockUrls += ' ' + urls
    } else if (list.target === 'tunnel') {
      policy.forceCidrs += ' ' + cidrs
      policy.forceUrls += ' ' + urls
    } else if (list.target === 'direct') {
      if ((settings.cidrs.trim() || settings.urls.trim()) && settings.match !== 'direct') {
        problems.push('Для DIRECT выберите DIRECT и для обычного списка или перенесите его адреса в именованные списки.')
      }
      policy.match = 'direct'
      policy.cidrs += ' ' + cidrs
      policy.urls += ' ' + urls
    } else {
      const route = isp.find(entry => entry.link.id === list.target)
      if (!route) problems.push('«' + name + '» — выберите доступный выход вместо удалённого ISP.')
      else route.link.ispCidrs = ((route.link.ispCidrs ?? '') + ' ' + cidrs).trim()
      if (urls) problems.push('«' + name + '» — для ISP используйте IPv4 или CIDR без HTTPS-источников.')
    }
  }
  ranges.sort((a, b) => a.start - b.start)
  let previous: typeof ranges[number] | undefined
  for (const range of ranges) {
    if (previous && range.start <= previous.end && previous.target !== range.target) {
      problems.push('Списки «' + previous.name + '» и «' + range.name + '» пересекаются и назначены разным выходам.')
      break
    }
    if (!previous || range.end > previous.end) previous = range
  }
  return policy
}

export function inspectGateway(draft: TopologyDraft, draftSettings: GatewaySettings) {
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
      isp.push({ link: { ...link }, title: target.title })
    } else if (source?.kind !== 'client' || target?.kind !== 'gateway' || link.protocol !== 'AmneziaWG') {
      problems.push('Связь «' + (source?.title ?? link.source) + ' → ' + (target?.title ?? link.target)
        + '» (' + link.protocol + ') нельзя включить в конфиг шлюза.')
    }
  }
  const detached = draft.nodes.filter(node => node.kind !== 'gateway' && !connected.has(node.id))
  if (detached.length) problems.push('Подключите или удалите узлы без связей — ' + detached.map(node => node.title).join(', ') + '.')
  if (tunnels.length > 1) problems.push('Конфиг APM поддерживает один исходящий VPN-туннель. Выберите одну связь.')

  const settings = compileLists(draftSettings, isp, problems)
  for (const { link, title } of isp) {
    if (!link.host || !link.port || !link.ispCidrs?.trim()) {
      problems.push('Укажите адрес и порт «' + title + '», добавьте IPv4/CIDR на связи или назначьте список.')
    }
  }
  const usesTunnel = Boolean(settings.match === 'tunnel' || settings.fallback === 'tunnel'
    || settings.forceCidrs.trim() || settings.forceUrls.trim())
  if (usesTunnel && !tunnels.length) problems.push('Для выбранной политики добавьте исходящую связь AmneziaWG от шлюза.')
  if (!usesTunnel && tunnels.length) problems.push('Укажите действие VPN или назначения для принудительного VPN, чтобы задействовать исходящую связь.')
  if (settings.match !== settings.fallback && !settings.cidrs.trim() && !settings.urls.trim()) {
    problems.push('Для разных действий укажите назначения обычного списка или URL его источника.')
  }
  if (isp.length > 32) problems.push('Шлюз поддерживает до 32 ISP-прокси.')
  return { settings, isp, problems, usesTunnel, tunnel: tunnels.length === 1 ? tunnels[0] : undefined }
}

export function renderGatewayConfig(settings: Policy, usesTunnel: boolean, link: DraftLink | undefined, profile: string,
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
  for (const list of settings.lists ?? []) {
    const index = isp.findIndex(entry => entry.link.id === list.target)
    const target = index >= 0 ? 'ISP #' + (index + 1) : list.target === 'tunnel' ? 'VPN' : list.target.toUpperCase()
    rows.push('# ' + list.name.replace(/\s+/g, ' ').trim() + ' → ' + target)
  }
  const lists = {
    GATEWAY_BLOCK_CIDRS: settings.blocked, GATEWAY_BLOCK_CIDR_URLS: settings.blockUrls,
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
