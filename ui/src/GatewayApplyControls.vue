<script setup lang="ts">
import { computed, onMounted, onUnmounted, ref } from 'vue'

type TrialPhase = 'idle' | 'queued' | 'preflight' | 'applying' | 'awaiting' | 'rolling_back' | 'kept' | 'rolled_back' | 'rejected' | 'rollback_failed'
type TrialStatus = {
  enabled: boolean
  phase?: TrialPhase
  host?: string
  configPath?: string
  backupPath?: string
  id?: string
  deadline?: number
  serverTime?: number
  decision?: 'keep' | 'rollback'
  message?: string
}

const props = defineProps<{ checked: { config: string; ticket: string } | null }>()
const target = ref<TrialStatus | null>(null)
const sending = ref(false)
const error = ref('')
const linkLost = ref(false)
const pending = computed(() => ['queued', 'preflight', 'applying', 'awaiting', 'rolling_back'].includes(target.value?.phase ?? ''))
const remaining = computed(() => Math.max(0, Math.ceil((target.value?.deadline ?? 0) - (target.value?.serverTime ?? 0))))
const phases = {
  idle: '', queued: 'Пробный запуск в очереди.', preflight: 'APM проверяет действующий шлюз и черновик.',
  applying: 'Шлюз перезапускается с новым конфигом.',
  awaiting: 'Шлюз готов. Проверьте подключение с устройства и подтвердите конфиг.',
  rolling_back: 'Восстанавливается прежний конфиг.', kept: 'Новый конфиг подтверждён.',
  rolled_back: 'Прежний конфиг восстановлен.', rejected: 'Пробный запуск отменён.',
  rollback_failed: 'Откат требует проверки на VPS.',
}
let mounted = false
let timer: number | undefined

async function poll() {
  try {
    if (!sending.value) {
      const response = await fetch('/api/config/apply', { signal: AbortSignal.timeout(6000) })
      if (!response.ok) throw new Error('Apply status unavailable')
      const status: TrialStatus = await response.json()
      if (!sending.value) target.value = status
      linkLost.value = false
    }
  } catch {
    linkLost.value = true
  } finally {
    if (mounted && target.value?.enabled !== false) timer = window.setTimeout(poll, 1200)
  }
}

onMounted(() => {
  mounted = true
  void poll()
})
onUnmounted(() => {
  mounted = false
  window.clearTimeout(timer)
})

async function send(path: string, body: object) {
  sending.value = true
  error.value = ''
  try {
    const response = await fetch(path, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(30_000),
    })
    const payload: TrialStatus = await response.json()
    if (!response.ok) {
      error.value = payload.message || 'Операцию отклонил сервер панели.'
      return
    }
    target.value = payload
  } catch {
    error.value = 'Ответ от VPS не получен. Проверьте состояние пробного запуска.'
  } finally {
    sending.value = false
  }
}

function apply() {
  const checked = props.checked
  const server = target.value
  if (!checked || !server?.enabled || pending.value || linkLost.value) return
  if (window.confirm('Пробный запуск на ' + server.host + '\n' + server.configPath
    + '\n\nAPM перезапустится. Если вы не подтвердите новый конфиг после проверки связи, VPS вернёт прежний.')) {
    void send('/api/config/apply', checked)
  }
}

function decide(decision: 'keep' | 'rollback') {
  const id = target.value?.id
  if (id) void send('/api/config/decision', { id, decision })
}
</script>

<template>
  <section v-if="target?.enabled" class="config-apply" aria-label="Применение к VPS">
    <p class="config-target"><strong>{{ target.host }}</strong> · <code>{{ target.configPath }}</code></p>
    <p v-if="pending || target.message" role="status">
      {{ target.message || phases[target.phase ?? 'idle'] }}
      <template v-if="target.decision && pending && target.phase !== 'rolling_back'"> Решение принято сервером.</template>
    </p>
    <p v-if="target.phase === 'awaiting'">До автоматического отката {{ remaining }} с.</p>
    <p v-if="target.phase === 'rollback_failed'">Резервная копия находится на VPS в <code>{{ target.backupPath }}</code>.</p>
    <p v-if="linkLost || error" role="alert" data-tone="warn">{{ error || 'Связь с панелью VPS прервалась. Обновляю статус.' }}</p>
    <div class="draft-actions">
      <button
        v-if="!pending && target.phase !== 'rollback_failed'" type="button" class="draft-button primary"
        :disabled="!checked || sending || linkLost" @click="apply"
      >Применить к VPS</button>
      <button
        v-if="target.phase === 'awaiting' && !target.decision" type="button" class="draft-button primary"
        :disabled="sending || linkLost || remaining === 0" @click="decide('keep')"
      >Оставить конфиг</button>
      <button
        v-if="pending && target.phase !== 'rolling_back' && !target.decision" type="button" class="draft-button danger"
        :disabled="sending || linkLost" @click="decide('rollback')"
      >Откатить</button>
      <button
        v-if="target.phase === 'rollback_failed'" type="button" class="draft-button danger"
        :disabled="sending || linkLost" @click="decide('rollback')"
      >Повторить откат</button>
    </div>
  </section>
  <p v-else-if="target?.enabled === false" class="config-target">Пробное применение доступно в панели первого VPS с управлением шлюзом.</p>
</template>
