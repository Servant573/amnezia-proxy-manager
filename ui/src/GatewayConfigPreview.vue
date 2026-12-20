<script setup lang="ts">
import { computed, nextTick, onMounted, onUnmounted, ref, watch } from 'vue'
import { X } from '@lucide/vue'
import RouteChanges, { type RoutePreview } from './RouteChanges.vue'
import DestinationLists from './DestinationLists.vue'
import GatewayApplyControls from './GatewayApplyControls.vue'
import { gatewayActions } from './draft'
import type { GatewaySettings, TopologyDraft } from './draft'
import { endpointMatches, inspectGateway, renderGatewayConfig } from './gateway-config'
import { readProfile } from './profile'

const props = defineProps<{ topology: TopologyDraft; gateway: GatewaySettings }>()
const emit = defineEmits<{ close: []; settings: [value: GatewaySettings] }>()
const dialog = ref<HTMLDialogElement | null>(null)
const settings = ref({ ...props.gateway, lists: props.gateway.lists ?? [] })
const vpnLink = ref('')
const ingressDefaults = ref('')
const initiallyForced = Boolean(settings.value.forceCidrs || settings.value.forceUrls)
// The modal locks graph editing. Resizing the canvas only changes node geometry.
const topology = props.topology
const review = computed(() => inspectGateway(topology, settings.value))
const credentials = ref(review.value.isp.map(() => ({ user: '', password: '' })))
const status = ref<'idle' | 'checking' | 'valid' | 'invalid'>('idle')
const message = ref('')
const routes = ref<RoutePreview>()
const previewError = ref('')
const resultArea = ref<HTMLElement>()
const checked = ref<{ config: string; ticket: string } | null>(null)
const demoMode = import.meta.env.DEV || new URLSearchParams(location.search).has('demo')
let request: AbortController | undefined

function config(profile: string, previewOnly = false) {
  return renderGatewayConfig(review.value.settings, review.value.usesTunnel, review.value.tunnel, profile,
    review.value.isp, previewOnly ? undefined : credentials.value) + ingressDefaults.value
}

const preview = computed(() => config(vpnLink.value ? '••••••••' : '<профиль AmneziaWG>', true))

watch(settings, value => emit('settings', { ...value }), { deep: true })
watch([settings, vpnLink, credentials], () => {
  request?.abort()
  status.value = 'idle'
  message.value = ''
  routes.value = undefined
  previewError.value = ''
  checked.value = null
  ingressDefaults.value = ''
}, { deep: true })

onMounted(() => dialog.value?.showModal())
onUnmounted(() => request?.abort())

async function validate() {
  if (review.value.problems.length || status.value === 'checking') return
  const check = new AbortController()
  request = check
  status.value = 'checking'
  message.value = ''
  routes.value = undefined
  previewError.value = ''
  checked.value = null
  ingressDefaults.value = ''
  const profileLink = review.value.usesTunnel ? vpnLink.value.trim() : ''
  const tunnel = review.value.tunnel
  if (tunnel && profileLink) {
    let profile
    try {
      profile = await readProfile(profileLink)
    } catch {
      if (check.signal.aborted) return
      status.value = 'invalid'
      message.value = 'Не удалось прочитать профиль AmneziaWG.'
      return
    }
    if (check.signal.aborted) return
    if (profile.endpoint && !endpointMatches(tunnel, profile.endpoint)) {
      status.value = 'invalid'
      message.value = 'Адрес или порт связи отличается от VPN_LINK (' + profile.endpoint + '). Сверьте настройки связи и профиль.'
      return
    }
  }
  try {
    const draftConfig = config(profileLink)
    const response = await fetch('/api/config/validate', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ config: draftConfig }),
      signal: AbortSignal.any([check.signal, AbortSignal.timeout(25_000)]),
    })
    if (!response.ok) throw new Error('Config validation unavailable')
    const result: { valid: boolean; message: string; ticket?: string; ingressDefaults?: string; routes?: RoutePreview; previewError?: string } = await response.json()
    if (check.signal.aborted) return
    status.value = result.valid ? 'valid' : 'invalid'
    message.value = result.message
    ingressDefaults.value = result.ingressDefaults ?? ''
    routes.value = result.routes
    previewError.value = result.previewError ?? ''
    if (result.valid && result.ticket && result.routes) {
      checked.value = { config: draftConfig + ingressDefaults.value, ticket: result.ticket }
    }
    await nextTick()
    resultArea.value?.scrollIntoView({ block: 'nearest' })
  } catch {
    if (check.signal.aborted) return
    status.value = 'invalid'
    message.value = 'Сервис проверки недоступен. Откройте собранную панель через ui/serve.py.'
  }
}

function download() {
  if (status.value !== 'valid') return
  const file = new Blob([config(review.value.usesTunnel ? vpnLink.value.trim() : '')], { type: 'text/plain;charset=utf-8' })
  const url = URL.createObjectURL(file)
  const anchor = document.createElement('a')
  anchor.href = url
  anchor.download = 'apm-gateway.conf'
  anchor.click()
  setTimeout(() => URL.revokeObjectURL(url), 1000)
}
</script>

<template>
  <dialog ref="dialog" class="config-dialog" aria-labelledby="config-heading" @close="emit('close')">
    <header class="config-heading">
      <h2 id="config-heading">Конфиг APM</h2>
      <button type="button" class="draft-button close-config" aria-label="Закрыть конфиг" @click="dialog?.close()">
        <X :size="19" aria-hidden="true" />
      </button>
    </header>
    <div class="config-columns">
      <form id="gateway-config-form" class="draft-form config-form" @submit.prevent="validate">
        <fieldset>
          <legend>Интерфейсы шлюза</legend>
          <label>
            Входящий VPN
            <input v-model.trim="settings.ingress" required maxlength="15" autocomplete="off">
          </label>
          <label>
            Публичный интерфейс (WAN)
            <input v-model.trim="settings.wan" required maxlength="15" autocomplete="off">
          </label>
          <label v-if="review.usesTunnel">
            Исходящий VPN
            <input v-model.trim="settings.tunnel" required maxlength="15" autocomplete="off">
          </label>
        </fieldset>
        <DestinationLists v-model="settings.lists" :isp="review.isp" />
        <fieldset v-for="({ link, title }, i) in review.isp" :key="link.id">
          <legend>ISP #{{ i + 1 }} · {{ title }}</legend>
          <p class="draft-note">{{ link.protocol }} · {{ link.host }}:{{ link.port }}</p>
          <p class="draft-note">{{ link.ispCidrs }}</p>
          <template v-if="link.ispAuth">
            <label>Логин ISP #{{ i + 1 }}<input v-model="credentials[i].user" autocomplete="off" required maxlength="255"></label>
            <label>Пароль ISP #{{ i + 1 }}<input v-model="credentials[i].password" type="password" autocomplete="off" required maxlength="255"></label>
            <p class="draft-note">Скачанный и применённый конфиг содержат логин и пароль открытым текстом.</p>
          </template>
        </fieldset>
        <p v-if="review.isp.length" class="draft-note">Списки разных ISP не должны пересекаться. Для ISP блокируются UDP и другие протоколы кроме TCP.</p>
        <fieldset>
          <legend>Правила маршрутизации</legend>
          <label>
            Для списка назначений
            <select v-if="review.settings.match !== settings.match && !settings.cidrs.trim() && !settings.urls.trim()" disabled>
              <option>DIRECT · именованный список</option>
            </select>
            <select v-else v-model="settings.match">
              <option v-for="(label, action) in gatewayActions" :key="action" :value="action">{{ label }}</option>
            </select>
          </label>
          <label>
            Для остальных назначений
            <select v-model="settings.fallback">
              <option v-for="(label, action) in gatewayActions" :key="action" :value="action">{{ label }}</option>
            </select>
          </label>
          <label>
            Назначения (IPv4 или CIDR)
            <textarea v-model="settings.cidrs" rows="2" placeholder="203.0.113.0/24" maxlength="16384" />
          </label>
          <label>
            HTTPS-источники списка
            <textarea v-model="settings.urls" rows="2" placeholder="https://example.org/routes.txt" maxlength="4096" />
          </label>
          <details class="config-forced" :open="initiallyForced">
            <summary>Принудительный VPN</summary>
            <label>
              Назначения принудительного VPN
              <textarea v-model="settings.forceCidrs" rows="2" maxlength="16384" />
            </label>
            <label>
              HTTPS-источники принудительного VPN
              <textarea v-model="settings.forceUrls" rows="2" maxlength="4096" />
            </label>
          </details>
        </fieldset>
        <label v-if="review.usesTunnel">
          VPN_LINK для исходящей связи
          <input v-model.trim="vpnLink" type="password" placeholder="vpn://…" required maxlength="131072" autocomplete="off">
        </label>
      </form>

      <section class="config-output" aria-label="Предпросмотр конфигурации">
        <pre tabindex="0">{{ preview }}</pre>
        <ul v-if="review.problems.length" class="config-problems" aria-label="Замечания к схеме">
          <li v-for="(problem, index) in review.problems" :key="index">{{ problem }}</li>
        </ul>
        <p v-if="status === 'checking'" class="config-status" role="status">APM проверяет конфиг…</p>
        <p v-else-if="message" class="config-status" :data-tone="status === 'valid' ? 'ok' : 'warn'" role="status">{{ message }}</p>
        <div ref="resultArea">
          <p v-if="previewError" role="alert" data-tone="warn">{{ previewError }}</p>
          <RouteChanges v-if="routes" :preview="routes" />
          <GatewayApplyControls v-if="!demoMode" :checked="checked" />
        </div>
      </section>
    </div>
    <footer class="config-footer">
      <button
        type="submit" form="gateway-config-form" class="draft-button primary"
        :disabled="status === 'checking' || review.problems.length > 0"
      >Проверить конфиг</button>
      <button v-if="status === 'valid'" type="button" class="draft-button" @click="download">Скачать конфиг</button>
    </footer>
  </dialog>
</template>
