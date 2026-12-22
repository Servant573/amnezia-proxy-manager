import assert from 'node:assert/strict'
import test from 'node:test'
import { defaultGatewaySettings, newDraft } from '../ui/src/draft.ts'
import { inspectGateway, renderGatewayConfig } from '../ui/src/gateway-config.ts'

function list(name, target, cidrs, urls = '') {
  return { name, target, cidrs, urls }
}

test('Merge per exit without changing draft links or copying credentials', () => {
  const draft = newDraft()
  draft.nodes.push({ id: 'exit', kind: 'isp-proxy', title: 'ISP' }, { id: 'vpn', kind: 'vps' })
  draft.links.push(
    { id: 'proxy1', source: 'gateway', target: 'exit', protocol: 'SOCKS5', host: 'proxy.test', port: 1080, ispAuth: true },
    { id: 'vpn1', source: 'gateway', target: 'vpn', protocol: 'AmneziaWG' },
  )
  const settings = { ...defaultGatewaySettings, lists: [
    list('Office', 'proxy1', '192.0.2.1'),
    list('Docs', 'proxy1', '192.0.2.2'),
    list('Local', 'direct', '203.0.113.0/24'),
    list('VPN', 'tunnel', '', 'https://example.org/routes'),
    list('Blocked', 'block', '198.51.100.1'),
  ] }
  const r = inspectGateway(draft, settings)
  assert.deepEqual(r.problems, [])
  assert.equal(r.usesTunnel, true)
  const config = renderGatewayConfig(r.settings, r.usesTunnel, r.tunnel, 'profile', r.isp)
  assert.match(config, /GATEWAY_BLOCK_CIDRS="198\.51\.100\.1"/)
  assert.match(config, /GATEWAY_MATCH_ACTION=direct/)
  assert.match(config, /GATEWAY_FORCE_TUNNEL_CIDR_URLS="https:\/\/example.org\/routes"/)
  assert.match(config, /"cidrs":"192.0.2.1 192.0.2.2"/)
  assert.equal(draft.links[0].ispCidrs, undefined)
  assert.equal(settings.match, 'block')
})

test('Reject conflicting prefixes, invalid input and lost links', () => {
  const problems = (...lists) => inspectGateway(newDraft(), { ...defaultGatewaySettings, lists }).problems.join(' ')
  const a = list('A', 'block', '192.0.2.0/24')
  assert.match(problems(a, list('B', 'direct', '192.0.2.5')), /пересекаются/)
  assert.equal(problems(a, list('B', 'block', '192.0.2.5')), '')
  assert.match(problems(a, list('a ', 'block', '192.0.2.5')), /уникальное/)
  assert.match(problems(list('C', 'missing', '192.0.2.5')), /удалённого/)
  assert.match(problems(list('D', 'block', '192.0.2.1\/24')), /CIDR/)
  assert.match(problems(list('E', 'block', ', ')), /добавьте/)
  assert.match(problems(list('F', 'tunnel', '192.0.2.5')), /AmneziaWG/)
})

test('Preserve legacy policy and reject silent changes to existing BLOCK routes', () => {
  const settings = { ...defaultGatewaySettings, cidrs: '192.0.2.2' }
  const original = inspectGateway(newDraft(), settings)
  assert.equal(original.settings.match, 'block')
  assert.deepEqual(original.problems, [])
  const changed = inspectGateway(newDraft(), { ...settings, lists: [list('A', 'direct', '192.0.2.3')] })
  assert.match(changed.problems.join(' '), /обычного списка/)
})

test('Emit the explicit CLI MTU mode, keep unset drafts inheritable', () => {
  for (const mtu of [null, 'profile', 'auto', 'adaptive', 1350]) {
    const config = renderGatewayConfig(inspectGateway(newDraft(), defaultGatewaySettings).settings, true, { mtu, profileMtu: 1280 }, 'profile', [])
    assert.deepEqual(config.split('\n').filter(row => row.startsWith('WG_MTU=')), mtu === null ? [] : ['WG_MTU=' + mtu])
  }
})
