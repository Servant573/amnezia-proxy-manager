<script setup lang="ts">
import { computed, nextTick, ref, watch } from 'vue'
import { Focus, Minus, Plus } from '@lucide/vue'
import { MarkerType, setupVueFlow, VueFlow } from '@xyflow/vue'
import type { Connection, Edge, EdgeChangeset, Node, NodeChangeset } from '@xyflow/vue'
import DraftLinkSettings from './DraftLinkSettings.vue'
import GatewayConfigPreview from './GatewayConfigPreview.vue'
import TopologyNode from './TopologyNode.vue'
import { defaultGatewaySettings, draftStorageKey, newDraft, nodeKinds, protocolsFor } from './draft'
import type { DraftKind, DraftLink, DraftNode, GatewaySettings, LinkSettings, TopologyDraft } from './draft'

type NodeData = Omit<DraftNode, 'position'>
type DraftFlowNode = Node<NodeData, 'draft-node'>

const storageNotice = ref('')
let draft = newDraft()
try {
  const saved = localStorage.getItem(draftStorageKey)
  if (saved) {
    const stored: TopologyDraft = JSON.parse(saved)
    if (!Array.isArray(stored.nodes) || !Array.isArray(stored.links)) throw new Error('Invalid topology draft')
    draft = stored
  }
} catch {
  storageNotice.value = 'Не удалось прочитать черновик из браузера.'
}

function flowNode({ position, ...data }: DraftNode): DraftFlowNode {
  return { id: data.id, type: 'draft-node', data, position, ariaLabel: data.title, deletable: false }
}

const nodes = ref(draft.nodes.map(flowNode))
const links = ref(draft.links)
const gatewaySettings = ref({ ...defaultGatewaySettings, ...draft.gateway })
const previewOpen = ref(false)
const topology = computed<TopologyDraft>(() => ({
  nodes: nodes.value.map(node => ({ ...node.data, position: node.position })),
  links: links.value,
}))
const activeId = ref('gateway')
const selectedNode = computed(() => nodes.value.find(node => node.id === activeId.value))
const selectedLink = computed(() => links.value.find(link => link.id === activeId.value))
const nodeTitle = ref('')
watch(selectedNode, (node, previous) => {
  if (node?.id !== previous?.id) nodeTitle.value = node?.data.title ?? ''
}, { immediate: true })
watch(() => nodes.value.find(node => node.selected)?.id, id => {
  if (id) activeId.value = id
})

const { fitView, zoomIn, zoomOut } = setupVueFlow<DraftFlowNode, Edge>()
const fitOptions = { padding: 0.12, maxZoom: 1 }
const edgeDefaults = { type: 'smoothstep', deletable: false, markerEnd: { type: MarkerType.ArrowClosed } } as const
const edges = computed<Edge[]>(() => links.value.map(link => ({
  id: link.id, source: link.source, target: link.target, label: link.protocol,
  ariaLabel: title(link.source) + ' → ' + title(link.target) + ' · ' + link.protocol,
  selected: link.id === activeId.value,
  class: link.id === activeId.value ? 'draft-edge edge-active' : 'draft-edge',
})))
const outgoing = computed(() => selectedNode.value
  ? nodes.value.filter(target => canConnect({ source: activeId.value, target: target.id }))
  : [])
const relatedLinks = computed(() => links.value.filter(link => link.source === activeId.value || link.target === activeId.value))

function persist() {
  try {
    localStorage.setItem(draftStorageKey, JSON.stringify({ ...topology.value, gateway: gatewaySettings.value }))
    storageNotice.value = ''
  } catch {
    storageNotice.value = 'Браузер не смог сохранить черновик.'
  }
}

function saveGatewaySettings(settings: GatewaySettings) {
  gatewaySettings.value = settings
  persist()
}

function label(kind: NodeData['kind']) {
  return kind === 'gateway' ? 'Шлюз' : nodeKinds[kind]
}

function title(id: string) {
  return nodes.value.find(node => node.id === id)?.data.title ?? id
}

function addNode(event: Event) {
  const select = event.target as HTMLSelectElement
  const kind = select.value as DraftKind
  if (!kind) return
  select.value = ''

  let slot = kind === 'client' ? 0 : 1
  let position = { x: 0, y: 0 }
  do {
    position = kind === 'client'
      ? { x: -254, y: slot * 144 }
      : { x: slot % 3 * 254, y: Math.floor(slot / 3) * 144 }
    slot++
  } while (nodes.value.some(node => Math.abs(node.position.x - position.x) < 198 && Math.abs(node.position.y - position.y) < 114))

  const id = crypto.randomUUID()
  let name: string = nodeKinds[kind]
  if (kind === 'isp-proxy') {
    let n = 1
    while (nodes.value.some(node => node.data.title === name + ' ' + n)) n++
    name += ' ' + n
  }
  nodes.value = [...nodes.value, flowNode({ id, kind, title: name, position })]
  activeId.value = id
  persist()
  void nextTick(() => fitView(fitOptions))
}

function renameNode(node: DraftFlowNode) {
  const value = nodeTitle.value.trim()
  if (!value) {
    nodeTitle.value = node.data.title
    return
  }
  nodeTitle.value = value
  nodes.value = nodes.value.map(item => item.id === node.id ? {
    ...item, ariaLabel: value, data: { ...item.data, title: value },
  } : item)
  persist()
}

function removeNode(id: string) {
  links.value = links.value.filter(link => link.source !== id && link.target !== id)
  nodes.value = nodes.value.filter(node => node.id !== id)
  activeId.value = 'gateway'
  persist()
}

function availableProtocols(source: string, target: string) {
  const from = nodes.value.find(node => node.id === source)
  const to = nodes.value.find(node => node.id === target)
  return from && to ? protocolsFor(from.data, to.data) : []
}

function canConnect({ source, target, id }: Pick<Connection, 'source' | 'target'> & { id?: string }) {
  return availableProtocols(source, target).length > 0
    && !links.value.some(link => link.id !== id && link.source === source && link.target === target)
}

function selectEdge(changes: EdgeChangeset) {
  const selection = changes.getByType('select').find(change => change.selected)
  if (selection) activeId.value = selection.id
}

function saveNodePositions(changes: NodeChangeset<DraftFlowNode>) {
  if (changes.getByType('position').some(change => change.position && !change.dragging)) void nextTick(persist)
}

function connect({ source, target }: Pick<Connection, 'source' | 'target'>) {
  if (!canConnect({ source, target })) return
  const id = crypto.randomUUID()
  const [protocol] = availableProtocols(source, target)
  links.value.push({ id, source, target, protocol, host: '', port: null, mtu: null, profileMtu: null })
  activeId.value = id
  persist()
}

function connectTo(event: Event) {
  const select = event.target as HTMLSelectElement
  connect({ source: activeId.value, target: select.value })
  select.value = ''
}

function saveLink(id: string, settings: LinkSettings) {
  links.value = links.value.map(link => link.id === id ? { ...link, ...settings } : link)
  persist()
}

function removeLink(link: DraftLink) {
  links.value = links.value.filter(item => item.id !== link.id)
  activeId.value = link.source
  persist()
}
</script>

<template>
  <div class="workspace">
    <section class="canvas draft-canvas" aria-label="Черновик топологии">
      <div class="canvas-heading draft-toolbar">
        <label>
          <span>Добавить узел</span>
          <select @change="addNode">
            <option value="" selected disabled>Тип узла</option>
            <option v-for="(name, kind) in nodeKinds" :key="kind" :value="kind">{{ name }}</option>
          </select>
        </label>
        <button type="button" class="draft-button" @click="previewOpen = true">Конфиг APM</button>
      </div>
      <!-- @vue-generic {DraftFlowNode, Edge} -->
      <VueFlow
        v-model:nodes="nodes" :edges="edges" :default-edge-options="edgeDefaults"
        :is-valid-connection="canConnect" :min-zoom="0.35" :max-zoom="2"
        :delete-key-code="null" :fit-view="true" :fit-view-options="fitOptions"
        :zoom-on-scroll="false" :pan-on-scroll="false" :prevent-scrolling="false"
        @connect="connect" @node-click="activeId = $event.node.id"
        @nodes-change="saveNodePositions" @edges-change="selectEdge"
      >
        <template #node-draft-node="{ id, data }">
          <TopologyNode :data="{ id: data.kind, title: data.title, role: label(data.kind) }" :selected="id === activeId" connectable />
        </template>
      </VueFlow>
      <div class="canvas-controls" aria-label="Масштаб схемы">
        <button type="button" aria-label="Уменьшить" @click="zoomOut()"><Minus :size="17" aria-hidden="true" /></button>
        <button type="button" aria-label="Увеличить" @click="zoomIn()"><Plus :size="17" aria-hidden="true" /></button>
        <button type="button" aria-label="Вписать схему" @click="fitView(fitOptions)"><Focus :size="17" aria-hidden="true" /></button>
      </div>
    </section>

    <aside class="inspector draft-inspector" aria-label="Настройки черновика">
      <header class="inspector-heading">
        <p>{{ selectedLink ? 'Связь' : selectedNode ? label(selectedNode.data.kind) : 'Черновик' }}</p>
        <h2 v-if="selectedLink">{{ title(selectedLink.source) }} → {{ title(selectedLink.target) }}</h2>
        <h2 v-else-if="selectedNode">{{ selectedNode.data.title }}</h2>
      </header>
      <DraftLinkSettings
        v-if="selectedLink" :key="selectedLink.id" :link="selectedLink"
        :protocols="availableProtocols(selectedLink.source, selectedLink.target)"
        :isp="selectedLink.source === 'gateway' && nodes.some(n => n.id === selectedLink?.target && n.data.kind === 'isp-proxy')"
        @save="saveLink(selectedLink.id, $event)" @remove="removeLink(selectedLink)"
      />
      <template v-else-if="selectedNode">
        <form class="draft-form" @submit.prevent="renameNode(selectedNode)">
          <label>
            Название узла
            <input v-model="nodeTitle" type="text" required maxlength="60">
          </label>
          <div class="draft-actions">
            <button type="submit" class="draft-button primary" :disabled="nodeTitle.trim() === selectedNode.data.title">Сохранить название</button>
            <button
              v-if="selectedNode.data.kind !== 'gateway'" type="button" class="draft-button danger"
              @click="removeNode(selectedNode.id)"
            >Удалить узел</button>
          </div>
        </form>
        <div class="draft-form draft-connections">
          <label v-if="outgoing.length">
            Соединить с узлом
            <select @change="connectTo">
              <option value="" selected disabled>Узел назначения</option>
              <option v-for="target in outgoing" :key="target.id" :value="target.id">{{ target.data.title }}</option>
            </select>
          </label>
          <ul v-if="relatedLinks.length" aria-label="Связи узла">
            <li v-for="link in relatedLinks" :key="link.id">
              <button type="button" class="draft-button" @click="activeId = link.id">
                {{ title(link.source) }} → {{ title(link.target) }} · {{ link.protocol }}
              </button>
            </li>
          </ul>
        </div>
      </template>
      <p v-if="storageNotice" class="storage-notice" role="status">{{ storageNotice }}</p>
    </aside>
  </div>
  <GatewayConfigPreview
    v-if="previewOpen" :topology="topology" :gateway="gatewaySettings"
    @settings="saveGatewaySettings" @close="previewOpen = false"
  />
</template>
