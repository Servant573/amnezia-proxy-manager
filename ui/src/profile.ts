async function inflate(bytes: Uint8Array<ArrayBuffer>) {
  const reader = new Blob([bytes]).stream().pipeThrough(new DecompressionStream('deflate')).getReader()
  const decoder = new TextDecoder()
  let length = 0
  let result = ''
  try {
    while (true) {
      const { done, value } = await reader.read()
      if (done) return result + decoder.decode()
      length += value.byteLength
      if (length > 512 * 1024) throw new Error('Профиль слишком большой')
      result += decoder.decode(value, { stream: true })
    }
  } finally {
    await reader.cancel().catch(() => undefined)
  }
}

type ProfileContainer = { container?: string; awg?: { last_config?: string; port?: string | number } }

export async function readProfile(value: string) {
  const link = value.trim()
  if (!link.startsWith('vpn://') || link.length > 128 * 1024) {
    throw new Error('Введите ссылку vpn://')
  }
  const raw = Uint8Array.from(atob(link.slice(6).replaceAll('-', '+').replaceAll('_', '/')), char => char.charCodeAt(0))
  let json = new TextDecoder().decode(raw)
  if (!json.trimStart().startsWith('{')) {
    try {
      json = await inflate(raw.slice(4))
    } catch {
      json = await inflate(raw)
    }
  }

  const config: { containers?: ProfileContainer[]; defaultContainer?: string; hostName?: string } | null = JSON.parse(json)
  const containers = Array.isArray(config?.containers) ? config.containers : []
  const awgContainers = containers.filter(container => container?.awg && typeof container.awg === 'object' && !Array.isArray(container.awg))
  const container = awgContainers.find(item => item.container === config?.defaultContainer) ?? awgContainers[0]
  if (!container) throw new Error('В ссылке нет профиля AmneziaWG')

  let client
  try {
    client = JSON.parse(container.awg?.last_config ?? '{}')
  } catch {
    client = {}
  }

  const native: Record<string, string> = {}
  if (typeof client?.config === 'string') {
    let section = ''
    for (const rawLine of client.config.split('\n')) {
      const line = rawLine.trim()
      if (line.startsWith('[') && line.endsWith(']')) section = line
      if (section !== '[Interface]' && section !== '[Peer]') continue
      const field = /^(MTU|Endpoint)\s*=\s*(.*)$/.exec(line)
      if (field) native[field[1]] = field[2]
    }
  }
  const host = String(client?.hostName ?? '').trim() || String(config?.hostName ?? '').trim()
  const port = String(client?.port ?? '').trim() || String(container.awg?.port ?? '').trim()
  const mtu = String(client?.mtu ?? '').trim() || native.MTU || ''
  return {
    endpoint: host && port ? host + ':' + port : native.Endpoint ?? '',
    mtu: /^[1-9]\d{2,3}$/.test(mtu) && Number(mtu) >= 576 && Number(mtu) <= 9000 ? Number(mtu) : null,
  }
}
