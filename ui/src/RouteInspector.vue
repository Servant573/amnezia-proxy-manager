<script setup lang="ts">
import { computed, onUnmounted, ref, watch } from 'vue'
import { Route } from '@lucide/vue'
import type { NodeId } from './demo'

type Decision = {
  address: string
  policyId: string
  tcp: string
  udp: string
  isp: number | null
  reason: string
  prefix: string | null
}

const props = defineProps<{ policyId?: string | null }>()
const emit = defineEmits<{ highlight: [node: NodeId | null] }>()
const address = ref('')
const protocol = ref<'tcp' | 'udp'>('tcp')
const decision = ref<Decision>()
const error = ref('')
const busy = ref(false)
let request: AbortController | undefined

const target = computed<NodeId | null>(() => {
  const result = decision.value
  if (!result) return null
  if (result.isp && protocol.value === 'tcp') return `isp-${result.isp}`
  return result[protocol.value].toLowerCase() as NodeId
})
watch(target, node => emit('highlight', node))
watch([address, () => props.policyId], () => {
  request?.abort()
  decision.value = undefined
  error.value = ''
  busy.value = false
})
onUnmounted(() => request?.abort())

async function inspect() {
  if (!props.policyId || busy.value) return
  const controller = new AbortController()
  request = controller
  busy.value = true
  decision.value = undefined
  error.value = ''
  try {
    const response = await fetch('/api/gateway/explain', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ address: address.value.trim() }),
      signal: AbortSignal.any([controller.signal, AbortSignal.timeout(12000)]),
    })
    const data = await response.json()
    if (controller.signal.aborted) return
    if (!response.ok) error.value = data.message || 'Ошибка проверки маршрута.'
    else if (data.policyId !== props.policyId) error.value = 'Правила изменились. Обновите снимок и повторите проверку.'
    else decision.value = data
  } catch {
    if (!controller.signal.aborted) error.value = 'Сервис проверки маршрутов недоступен.'
  } finally {
    if (!controller.signal.aborted) busy.value = false
  }
}
</script>

<template>
  <form class="route-inspector draft-form" @submit.prevent="inspect">
    <strong><Route :size="17" aria-hidden="true" /> Инспектор маршрутов</strong>
    <input v-model="address" aria-label="IPv4 назначения" placeholder="IPv4 назначения" required maxlength="15" autocomplete="off">
    <select v-model="protocol" aria-label="Протокол маршрута">
      <option value="tcp">TCP</option>
      <option value="udp">UDP</option>
    </select>
    <button class="draft-button primary" :disabled="!policyId || busy">{{ busy ? 'Проверяем…' : 'Проверить маршрут' }}</button>
    <output aria-live="polite">
      <template v-if="decision">
        <b>{{ decision.address }} → {{ decision[protocol] }}</b> · {{ decision.isp && protocol === 'tcp' ? 'только TCP' : decision.reason }}
        <template v-if="decision.prefix"> · {{ decision.prefix }}</template>
      </template>
      <span v-else-if="error" data-tone="warn">{{ error }}</span>
      <template v-else>{{ policyId ? 'По правилам шлюза, без отправки пакетов' : 'Нет подтверждённых правил шлюза' }}</template>
    </output>
  </form>
</template>
