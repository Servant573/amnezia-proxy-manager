<script setup lang="ts">
import { Handle, Position } from '@xyflow/vue'
import { Ban, Globe, MonitorSmartphone, Route, Server, Shield, Waypoints } from '@lucide/vue'
import type { GatewayNode, NodeId, Tone } from './demo'
import type { DraftKind } from './draft'

defineProps<{
  data: { id: NodeId | DraftKind; title: string; role: string; location?: string; status?: string; tone?: Tone; zapret?: GatewayNode['zapret'] }
  selected: boolean
  vertical?: boolean
  connectable?: boolean
}>()

const icons = {
  client: MonitorSmartphone, gateway: Route, direct: Globe, vpn: Shield, block: Ban,
  vps: Server, 'external-vpn': Shield, proxy: Waypoints, 'isp-proxy': Waypoints,
}
const compactTitles = { direct: 'Напрямую', block: 'Блок' }
</script>

<template>
  <div class="topology-node" :class="{ 'node-selected': selected }" :data-id="data.id">
    <Handle
      v-if="data.id !== 'client'"
      type="target" :position="vertical ? Position.Top : Position.Left" :connectable="connectable"
    />
    <div class="node-role">
      <span class="node-icon"><component :is="icons[data.id]" :size="16" aria-hidden="true" /></span>
      <span>{{ data.role }}</span>
      <span v-if="data.zapret" class="zapret-badge" :data-tone="data.zapret.tone">zapret2 · {{ data.zapret.text }}</span>
    </div>
    <strong>{{ vertical && (data.id === 'direct' || data.id === 'block') ? compactTitles[data.id] : data.title }}</strong>
    <span v-if="data.location" class="node-location">{{ data.location }}</span>
    <span v-if="data.status" class="node-status" :data-tone="data.tone"><i aria-hidden="true" />{{ data.status }}</span>
    <Handle
      v-if="data.id === 'client' || data.id === 'gateway' || data.id === 'vps'"
      type="source" :position="vertical ? Position.Bottom : Position.Right" :connectable="connectable"
    />
  </div>
</template>
