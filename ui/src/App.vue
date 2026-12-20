<script setup lang="ts">
import { computed, onMounted, onUnmounted, ref, watch } from 'vue'
import { Activity, ChevronDown, Clock3, Focus, Minus, Network, Plus } from '@lucide/vue'
import { MarkerType, setupVueFlow, VueFlow } from '@xyflow/vue'
import type { Edge, Node } from '@xyflow/vue'
import QualityPanel from './QualityPanel.vue'
import DevicesPanel from './DevicesPanel.vue'
import DraftTopology from './DraftTopology.vue'
import TopologyNode from './TopologyNode.vue'
import { topology } from './demo'
import type { GatewayNode, NodeId, Scenario, Section } from './demo'
import { liveTopology, time, linkRates } from './live'
import type { Snapshot } from './live'

type FlowNode = Node<GatewayNode, 'gateway-node'>

const demoMode = import.meta.env.DEV || new URLSearchParams(location.search).has('demo')
const mode = ref<'live' | 'draft' | 'devices'>('live')
const scenario = ref<Scenario>('intermittent')
const snapshot = ref<Snapshot | null>(null)
const unavailable = ref(false)
const details = computed(() => demoMode ? topology(scenario.value) : liveTopology(snapshot.value))
const activeNode = ref<NodeId>('vpn')
const section = ref<Section>('checks')
const compactQuery = window.matchMedia('(max-width: 700px)')
const vertical = ref(compactQuery.matches)
const { fitView, zoomIn, zoomOut } = setupVueFlow<FlowNode, Edge>()
function edgeClass(id: NodeId) {
  return details.value.find(node => node.id === id)?.tone === 'warn' ? 'edge-warn' : ''
}
const vpn = computed(() => details.value.find(node => node.id === 'vpn'))
const headline = computed(() => {
  if (demoMode) return scenario.value === 'intermittent' ? 'Перебои исходящего VPN' : 'Связь стабильна'
  if (unavailable.value) return 'API APM недоступен'
  if (!snapshot.value) return 'Ожидание данных APM'
  if (snapshot.value.phase === 'unconfigured') return 'Режим шлюза не настроен'
  if (snapshot.value.phase !== 'ready') return snapshot.value.phase === 'starting' ? 'Запуск шлюза' : 'Шлюз остановлен'
  return vpn.value?.status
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
  return details.value.map(data => {
    const [x, y] = positions[data.id]
    return {
      id: data.id, type: 'gateway-node', data, position: { x, y },
      ariaLabel: data.title, selected: data.id === activeNode.value, deletable: false,
    }
  })
}

const nodes = ref(initialNodes())
const edges = computed<Edge[]>(() => [
  { id: 'client-gateway', source: 'client', target: 'gateway', class: edgeClass('client') || edgeClass('gateway') },
  { id: 'gateway-direct', source: 'gateway', target: 'direct', class: edgeClass('direct') },
  { id: 'gateway-vpn', source: 'gateway', target: 'vpn', class: vpn.value?.tone === 'warn' ? 'edge-warn' : vpn.value?.tone === 'ok' ? 'edge-vpn' : '' },
  { id: 'gateway-block', source: 'gateway', target: 'block', class: 'edge-block' },
])
const edgeDefaults = { type: 'smoothstep', selectable: false, deletable: false, markerEnd: { type: MarkerType.ArrowClosed } } as const
const selected = computed(() => nodes.value.find(node => node.id === activeNode.value)?.data)

watch(() => nodes.value.find(node => node.selected)?.data.id, id => {
  if (id) activeNode.value = id
})

watch(details, value => {
  const updated = new Map(value.map(node => [node.id, node]))
  nodes.value = nodes.value.map(node => ({ ...node, data: updated.get(node.data.id) ?? node.data }))
})

function fitTopology() {
  void fitView({ padding: 0.1, maxZoom: 1 })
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
        <p v-if="mode === 'devices'">Клиентские профили AmneziaWG на первом VPS</p>
        <p v-else>{{ mode === 'live' ? 'Устройство → VPS 1 → VPS 2' : 'План узлов и связей хранится в браузере.' }}</p>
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

    <DraftTopology v-if="mode === 'draft'" />
    <DevicesPanel v-else-if="mode === 'devices'" :demo="demoMode" />
    <div v-else class="workspace">
      <section class="canvas" aria-label="Схема маршрутов">
        <div class="canvas-heading">
          <span>Маршруты</span>
          <span class="health-chip" :data-tone="unavailable ? 'warn' : vpn?.tone" aria-live="polite">
            <Activity :size="15" aria-hidden="true" />
            {{ headline }}
          </span>
        </div>
        <!-- @vue-generic {FlowNode, Edge} -->
        <VueFlow
          v-model:nodes="nodes" :edges="edges" :default-edge-options="edgeDefaults"
          :min-zoom="0.35" :max-zoom="2" :nodes-connectable="false"
          :delete-key-code="null" :fit-view="true" :fit-view-options="{ padding: 0.1, maxZoom: 1 }"
          :zoom-on-scroll="false" :pan-on-scroll="false" :prevent-scrolling="false"
          @node-click="activeNode = $event.node.data.id"
        >
          <template #node-gateway-node="props">
            <TopologyNode
              :data="props.data" :selected="props.id === activeNode" :vertical="vertical"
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
