<script setup lang="ts">
import { computed, onMounted, onUnmounted, ref, watch } from 'vue'
import { Activity, ChevronDown, Clock3, Focus, Minus, Network, Plus } from '@lucide/vue'
import { MarkerType, setupVueFlow, VueFlow } from '@xyflow/vue'
import type { Edge, Node } from '@xyflow/vue'
import RouteInspector from './RouteInspector.vue'
import QualityPanel from './QualityPanel.vue'
import DevicesPanel from './DevicesPanel.vue'
import DraftTopology from './DraftTopology.vue'
import TopologyNode from './TopologyNode.vue'
import { topology } from './demo'
import type { GatewayNode, NodeId, Scenario, Section } from './demo'
import { demoIsps, liveTopology, time, linkRates } from './live'
import type { Snapshot } from './live'

type FlowNode = Node<GatewayNode, 'gateway-node'>

const demoMode = import.meta.env.DEV || new URLSearchParams(location.search).has('demo')
const mode = ref<'live' | 'draft' | 'devices'>('live')
const scenario = ref<Scenario>('intermittent')
const snapshot = ref<Snapshot | null>(null)
const unavailable = ref(false)
const details = computed(() => demoMode
  ? [...topology(scenario.value), ...demoIsps(scenario.value === 'intermittent')]
  : liveTopology(snapshot.value, unavailable.value))
const isps = computed(() => details.value.filter(node => node.ispNumber))
const pair = ref(0)
const visible = computed(() => details.value.filter(node =>
  !node.ispNumber || Math.floor((node.ispNumber - 1) / 2) === pair.value))
const checking = ref(false)
const ispMessage = ref('')
const activeNode = ref<NodeId>('vpn')
const section = ref<Section>('checks')
const compactQuery = window.matchMedia('(max-width: 700px)')
const vertical = ref(compactQuery.matches)
const fitOptions = computed(() => vertical.value && isps.value.length
  ? { padding: '28px' as const, maxZoom: 0.85 }
  : { padding: 0.1, maxZoom: 1 })
const { fitView, zoomIn, zoomOut } = setupVueFlow<FlowNode, Edge>()
function edgeClass(id: NodeId) {
  return details.value.find(node => node.id === id)?.tone === 'warn' ? 'edge-warn' : ''
}
const vpn = computed(() => details.value.find(node => node.id === 'vpn'))
const ispWarning = computed(() => snapshot.value?.isp === null || isps.value.some(node => node.tone === 'warn'))
const headline = computed(() => {
  if (demoMode) return scenario.value === 'intermittent' ? 'Перебои VPN и ISP' : 'Связь стабильна'
  if (unavailable.value) return 'API APM недоступен'
  if (!snapshot.value) return 'Ожидание данных APM'
  if (snapshot.value.phase === 'unconfigured') return 'Режим шлюза не настроен'
  if (snapshot.value.phase !== 'ready') return snapshot.value.phase === 'starting' ? 'Запуск шлюза' : 'Шлюз остановлен'
  if (snapshot.value.isp === null) return 'Нет статистики ISP'
  if (ispWarning.value) return 'Проверьте ISP'
  return snapshot.value.vpn.interface ? vpn.value?.status : details.value.find(node => node.id === 'gateway')?.status
})

const sections: { key: Section; label: string }[] = [
  { key: 'checks', label: 'Проверки' },
  { key: 'settings', label: 'Настройки' },
  { key: 'events', label: 'Журнал' },
  { key: 'metrics', label: 'Статистика' },
]

const desktopPositions: Record<NodeId, [number, number]> = {
  client: [0, 159], gateway: [220, 159], direct: [466, 0], vpn: [466, 159], block: [466, 318],
}
const mobilePositions: Record<NodeId, [number, number]> = {
  client: [84, 0], gateway: [84, 137], direct: [0, 281], vpn: [112, 281], block: [224, 281],
}

function initialNodes(): FlowNode[] {
  const positions = vertical.value ? mobilePositions : desktopPositions
  return visible.value.map(data => {
    const slot = ((data.ispNumber ?? 1) - 1) % 2
    const [x, y] = data.ispNumber ? (vertical.value ? [slot * 224, 453] : [slot * 220, 318]) : positions[data.id]
    return {
      id: data.id, type: 'gateway-node', data, position: { x, y },
      ariaLabel: data.title, selected: data.id === activeNode.value, deletable: false,
    }
  })
}

const nodes = ref(initialNodes())
const highlighted = ref<NodeId | null>(null)
function highlight(node: NodeId | null) {
  highlighted.value = node
  if (!node) return
  const target = details.value.find(item => item.id === node)
  if (!target) return
  if (target.ispNumber) pair.value = Math.floor((target.ispNumber - 1) / 2)
  activeNode.value = node
  section.value = 'checks'
}
watch(mode, () => highlight(null))
const edges = computed<Edge[]>(() => [
  { id: 'client-gateway', source: 'client', target: 'gateway', class: edgeClass('client') || edgeClass('gateway') },
  { id: 'gateway-direct', source: 'gateway', target: 'direct', class: edgeClass('direct') },
  { id: 'gateway-vpn', source: 'gateway', target: 'vpn', class: vpn.value?.tone === 'warn' ? 'edge-warn' : vpn.value?.tone === 'ok' ? 'edge-vpn' : '' },
  ...visible.value.filter(node => node.ispNumber).map((node, slot) => ({
    id: 'gateway-' + node.id, source: 'gateway', target: node.id, sourceHandle: vertical.value && slot === 1 ? 'isp-right' : 'isp',
    class: node.tone === 'warn' ? 'edge-warn' : node.tone === 'ok' ? 'edge-vpn' : '',
  })),
  { id: 'gateway-block', source: 'gateway', target: 'block', class: 'edge-block' },
].map(edge => {
  if (highlighted.value && (edge.target === 'gateway' || edge.target === highlighted.value)) {
    return { ...edge, class: 'edge-inspected', animated: true }
  }
  return edge
}))
const edgeDefaults = { type: 'smoothstep', selectable: false, deletable: false, markerEnd: { type: MarkerType.ArrowClosed } } as const
const selected = computed(() => nodes.value.find(node => node.id === activeNode.value)?.data)

watch(() => nodes.value.find(node => node.selected)?.data.id, id => {
  if (id) activeNode.value = id
})

watch(activeNode, () => { ispMessage.value = '' })
watch(() => isps.value.length, count => {
  if (pair.value * 2 >= count) pair.value = 0
})
watch(visible, value => {
  if (nodes.value.map(n => n.id).join() !== value.map(n => n.id).join()) {
    if (!value.some(node => node.id === activeNode.value)) activeNode.value = value.find(n => n.ispNumber)?.id ?? 'gateway'
    nodes.value = initialNodes()
    requestAnimationFrame(fitTopology)
    return
  }
  const updated = new Map(value.map(node => [node.id, node]))
  nodes.value = nodes.value.map(node => ({ ...node, data: updated.get(node.data.id) ?? node.data }))
})

function chooseIsp(event: Event) {
  const number = Number((event.target as HTMLSelectElement).value)
  pair.value = Math.floor((number - 1) / 2)
  activeNode.value = `isp-${number}`
  section.value = 'checks'
}

async function probeIsp(number: number) {
  checking.value = true
  ispMessage.value = ''
  try {
    const response = await fetch('/api/diagnostics', { method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ isp: number }), signal: AbortSignal.timeout(55000) })
    if (!response.ok) {
      const { message } = await response.json()
      if (selected.value?.ispNumber === number) ispMessage.value = message || 'Ошибка проверки ISP'
    }
  } catch {
    if (selected.value?.ispNumber === number) ispMessage.value = 'Панель не ответила. Проверьте журнал ISP.'
  } finally {
    checking.value = false
    void poll()
  }
}

function fitTopology() {
  void fitView(fitOptions.value)
}

function updateLayout(event: MediaQueryListEvent) {
  vertical.value = event.matches
  nodes.value = initialNodes()
  requestAnimationFrame(fitTopology)
}

let timer: number | undefined
let running = false
let pollId = 0

async function poll() {
  const id = ++pollId
  window.clearTimeout(timer)
  try {
    const response = await fetch('/api/gateway', { signal: AbortSignal.timeout(32_000) })
    if (!response.ok) throw new Error('Gateway API unavailable')
    const payload: Snapshot = await response.json()
    if (payload.version !== 1) throw new Error('Unsupported gateway snapshot')
    if (pollId !== id) return
    linkRates(payload, snapshot.value)
    snapshot.value = payload
    unavailable.value = false
  } catch {
    if (pollId === id) unavailable.value = true
  } finally {
    if (running && pollId === id) timer = window.setTimeout(poll, 8000)
  }
}

onMounted(() => {
  compactQuery.addEventListener('change', updateLayout)
  if (!demoMode) {
    running = true
    void poll()
  }
})
onUnmounted(() => {
  running = false
  window.clearTimeout(timer)
  compactQuery.removeEventListener('change', updateLayout)
})
</script>

<template>
  <header class="app-bar">
    <div class="brand"><span class="brand-icon"><Network :size="19" aria-hidden="true" /></span> APM</div>
    <span class="app-section">Шлюз AmneziaWG</span>
    <span class="demo-label"><i aria-hidden="true" />
      {{ demoMode ? 'Демо-данные' : snapshot ? 'Снимок ' + time(snapshot.observedAt) : 'Данные APM' }}
    </span>
  </header>

  <main>
    <div class="page-heading">
      <div>
        <h1>{{ mode === 'devices' ? 'Устройства' : 'Топология' }}</h1>
        <p v-if="mode === 'devices'">Клиентские профили AmneziaWG на шлюзе</p>
        <p v-else>{{ mode === 'live' ? (isps.length ? 'Маршруты шлюза и выходы ISP' : 'Устройство → Шлюз → VPN-выход') : 'План узлов и связей хранится в браузере.' }}</p>
      </div>
      <div class="page-actions">
        <label v-if="demoMode && mode === 'live'" class="scenario">
          <span>Сценарий</span>
          <span class="scenario-select">
            <select v-model="scenario">
              <option value="intermittent">Перебои VPN</option>
              <option value="healthy">Стабильная связь</option>
            </select>
            <ChevronDown :size="15" aria-hidden="true" />
          </span>
        </label>
        <div class="topology-modes" role="group" aria-label="Режим топологии">
          <button type="button" class="draft-button" :aria-pressed="mode === 'live'" @click="mode = 'live'">Наблюдение</button>
          <button type="button" class="draft-button" :aria-pressed="mode === 'draft'" @click="mode = 'draft'">Черновик</button>
          <button type="button" class="draft-button" :aria-pressed="mode === 'devices'" @click="mode = 'devices'">Устройства</button>
        </div>
      </div>
    </div>

    <RouteInspector v-if="mode === 'live' && !demoMode"
      :policy-id="!unavailable && snapshot?.policy.verified ? snapshot.policyId : null" @highlight="highlight" />
    <DraftTopology v-if="mode === 'draft'" />
    <DevicesPanel v-else-if="mode === 'devices'" :demo="demoMode" />
    <div v-else class="workspace">
      <section class="canvas" :class="{ 'has-isp': isps.length }" aria-label="Схема маршрутов">
        <div class="canvas-heading">
          <select v-if="isps.length > 2" class="draft-button isp-picker" aria-label="Выбрать ISP"
            :value="selected?.ispNumber ?? ''" @change="chooseIsp">
            <option value="" disabled>ISP · {{ isps.length }}</option>
            <option v-for="node in isps" :key="node.id" :value="node.ispNumber">#{{ node.ispNumber }} · {{ node.title }} · {{ node.status }}</option>
          </select>
          <span v-else>Маршруты</span>
          <span class="health-chip" :data-tone="unavailable || ispWarning ? 'warn' : snapshot && !snapshot.vpn.interface ? details.find(n => n.id === 'gateway')?.tone : vpn?.tone" aria-live="polite">
            <Activity :size="15" aria-hidden="true" />
            {{ headline }}
          </span>
        </div>
        <!-- @vue-generic {FlowNode, Edge} -->
        <VueFlow
          v-model:nodes="nodes" :edges="edges" :default-edge-options="edgeDefaults"
          :min-zoom="0.35" :max-zoom="2" :nodes-connectable="false"
          :delete-key-code="null" :fit-view="true" :fit-view-options="fitOptions"
          :zoom-on-scroll="false" :pan-on-scroll="false" :prevent-scrolling="false"
          @node-click="activeNode = $event.node.data.id"
        >
          <template #node-gateway-node="props">
            <TopologyNode
              :data="props.data" :selected="props.id === activeNode" :vertical="vertical" :has-isp="!!isps.length"
            />
          </template>
        </VueFlow>
        <div class="canvas-controls" aria-label="Масштаб схемы">
          <button type="button" aria-label="Уменьшить" @click="zoomOut()"><Minus :size="17" aria-hidden="true" /></button>
          <button type="button" aria-label="Увеличить" @click="zoomIn()"><Plus :size="17" aria-hidden="true" /></button>
          <button type="button" aria-label="Вписать схему" @click="fitTopology"><Focus :size="17" aria-hidden="true" /></button>
        </div>
      </section>

      <aside v-if="selected" class="inspector" aria-label="Детали узла">
        <header class="inspector-heading">
          <p>{{ selected.location }}</p>
          <h2>{{ selected.title }}</h2>
        </header>
        <div class="tabs" aria-label="Разделы узла">
          <button
            v-for="item in sections" :key="item.key" type="button"
            :aria-pressed="section === item.key" @click="section = item.key"
          >{{ item.label }}</button>
        </div>
        <div class="inspector-body" aria-live="polite">
          <div v-if="selected.ispNumber && section === 'checks' && !demoMode" class="isp-control">
            <button v-if="snapshot?.monitor?.enabled" class="draft-button primary" type="button"
              :disabled="checking || snapshot.monitor.ispBusy || unavailable || !snapshot.policy.verified"
              @click="probeIsp(selected.ispNumber)">{{ checking || snapshot.monitor.ispBusy ? 'Идёт проверка…' : 'Проверить внешний IP' }}</button>
            <small>{{ snapshot?.monitor?.automatic ? 'Автоматически каждую минуту' : 'Автопроверка выключена' }} · api.ipify.org</small>
            <small v-if="unavailable || ispMessage || snapshot?.monitor?.ispError" data-tone="warn">
              {{ unavailable ? 'Панель недоступна. Данные не обновляются.' : ispMessage || snapshot?.monitor?.ispError }}
            </small>
          </div>
          <dl>
            <div v-for="[label, value, tone] in selected.details[section]" :key="label + value" class="detail">
              <dt>{{ label }}</dt>
              <dd :data-tone="tone">{{ value }}</dd>
            </div>
          </dl>
          <div v-if="demoMode && activeNode === 'vpn' && section === 'checks' && scenario === 'intermittent'" class="incident">
            <Clock3 :size="17" aria-hidden="true" />
            <div><strong>Пауза 15 с</strong><span>18:42:11 — 18:42:26 UTC</span></div>
          </div>
        </div>
      </aside>
    </div>
    <QualityPanel v-if="mode === 'live' && (demoMode || snapshot?.vpn.interface)" :demo="demoMode" :scenario="scenario"
      :snapshot="snapshot" :offline="unavailable" @refresh="poll" />
  </main>
</template>
