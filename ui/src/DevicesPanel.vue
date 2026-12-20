<script setup lang="ts">
import { computed, onMounted, onUnmounted, ref } from 'vue'
import { Check, Copy, MonitorSmartphone, Pause, Pencil, Play, Plus, RefreshCw, Trash2, X } from '@lucide/vue'

type Device = {
  name: string
  addresses: string[]
  paused: boolean
  handshake: number | null
  rx: number | null
  tx: number | null
}
type Inventory = { interface: string; devices: Device[]; revision: string }
const props = defineProps<{ demo: boolean }>()
const actions = {
  create: 'Добавить устройство', adopt: 'Взять под управление', rename: 'Переименовать',
  pause: 'Приостановить доступ', resume: 'Возобновить доступ', revoke: 'Отозвать доступ',
}
type Action = keyof typeof actions
const inventory = ref<Inventory>()
const disabled = ref(false)
const loading = ref(false)
const busy = ref(false)
const error = ref('')
const notice = ref('')
const modal = ref<HTMLDialogElement>()
const action = ref<Action>('create')
const selected = ref<Device>()
const name = ref('')
const revision = ref('')
const profile = ref<{link: string; qr: string[]}>()
const copied = ref(false)
const linkInput = ref<HTMLTextAreaElement>()
const needsName = computed(() => ['create', 'adopt', 'rename'].includes(action.value))
const qrPath = computed(() => profile.value?.qr.map((row, y) => Array.from(row, (bit, x) =>
  bit === '1' ? 'M' + x + ' ' + y + 'h1v1h-1z' : '').join('')).join(''))
const address = (device: Device) => device.addresses.find(ip => !ip.includes('/'))
let timer: number
let sequence = 0

function bytes(size: number | null) {
  if (size === null) return '—'
  const unit = Math.min(4, Math.floor(Math.log(Math.max(1, size)) / Math.log(1024)))
  return (size / 1024 ** unit).toLocaleString('ru', { maximumFractionDigits: 1 }) + ' ' + ['Б','КиБ','МиБ','ГиБ','ТиБ'][unit]
}

async function request(payload?: object) {
  const response = await fetch('/api/devices', payload ? {
    method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(payload),
  } : { signal: AbortSignal.timeout(32000) })
  if (!response.headers.get('Content-Type')?.includes('application/json')) throw Error('Нет доступа к панели. Обновите страницу.')
  const result = await response.json()
  if (!response.ok) throw Error(result.message || 'Ошибка управления устройствами.')
  return result
}

async function load() {
  if (props.demo || loading.value || modal.value?.open) return
  const current = ++sequence
  loading.value = true
  try {
    const data = await request()
    if (sequence !== current) return
    disabled.value = data.enabled === false
    inventory.value = disabled.value ? undefined : data
    error.value = ''
  } catch (e) {
    if (sequence === current) error.value = (e as Error).message
  } finally {
    if (sequence === current) loading.value = false
  }
}

function open(operation: Action, device?: Device) {
  if (!inventory.value || props.demo) return
  sequence++
  loading.value = false
  revision.value = inventory.value.revision
  action.value = operation
  selected.value = device
  name.value = operation === 'rename' ? device!.name : ''
  notice.value = error.value = ''
  modal.value?.showModal()
}

function close() {
  if (busy.value) return
  modal.value?.close()
  profile.value = undefined
  copied.value = false
  error.value = ''
  void load()
}

async function submit() {
  if (busy.value || props.demo) return
  if (profile.value) return close()
  busy.value = true
  error.value = ''
  try {
    const device = selected.value
    const result = await request({ action: action.value, revision: revision.value,
      target: device ? device.name || address(device) : '', name: name.value.trim() })
    if (result.link) profile.value = result
    else notice.value = result.message
  } catch (e) {
    error.value = (e as Error).message
    return
  } finally {
    busy.value = false
  }
  if (!profile.value) close()
}

async function copy() {
  try {
    await navigator.clipboard.writeText(profile.value!.link)
    copied.value = true
  } catch {
    linkInput.value?.select()
    error.value = 'Скопируйте выделенную ссылку вручную.'
  }
}

onMounted(() => {
  if (props.demo) {
    inventory.value = { interface: 'awg-in', revision: '', devices: [
      { name: 'ThinkBook', addresses: ['10.77.34.2', 'fd60:4150:4d01::2'], paused: false, handshake: Date.now()/1000-35, rx: 120546780, tx: 803421069 },
      { name: 'Планшет', addresses: ['10.77.34.3'], paused: true, handshake: null, rx: null, tx: null },
      { name: '', addresses: ['10.77.34.4'], paused: false, handshake: 0, rx: 0, tx: 0 },
    ] }
    return
  }
  void load()
  timer = window.setInterval(() => { if (!disabled.value) void load() }, 10000)
})
onUnmounted(() => { sequence++; window.clearInterval(timer) })
</script>

<template>
  <section class="devices" aria-label="Устройства шлюза">
    <div v-if="disabled" class="empty">
      <h2>Управление устройствами выключено</h2>
      <p>Запустите панель с параметром <code>--apply-token-file</code> и войдите с паролем APM.</p>
    </div>
    <template v-else>
      <div class="toolbar">
        <MonitorSmartphone :size="21" />
        <strong>{{ inventory?.interface ?? 'AmneziaWG' }}</strong>
        <span v-if="inventory">{{ inventory.devices.length }} всего · {{ inventory.devices.filter(d => d.paused).length }} на паузе</span>
        <div class="buttons" v-if="!demo">
          <button type="button" class="draft-button" aria-label="Обновить список" :disabled="loading" @click="load"><RefreshCw :size="16" /></button>
          <button type="button" class="draft-button primary" :disabled="!inventory || !!error" @click="open('create')"><Plus :size="17" />Добавить устройство</button>
        </div>
        <span v-else>Демо · только просмотр</span>
      </div>
      <p v-if="notice" role="status">{{ notice }}</p>
      <p v-if="error && !modal?.open" role="alert">{{ error }}</p>
      <div v-if="!inventory && loading" class="empty">Получаем список устройств…</div>
      <div v-else-if="inventory && !inventory.devices.length" class="empty">Устройств пока нет. Добавьте первое, чтобы получить ссылку и QR-код.</div>
      <template v-else-if="inventory">
        <div class="row heading"><span>Устройство</span><span>Последнее рукопожатие</span><span>RX шлюза</span><span>TX шлюза</span><span>Действия</span></div>
        <article class="row" v-for="(device,index) in inventory.devices" :key="index">
          <div class="identity">
            <strong>{{ device.name || 'Ручной профиль' }}</strong>
            <span v-if="device.paused" class="badge">Пауза</span>
            <code v-for="ip in device.addresses" :key="ip">{{ ip }}</code>
          </div>
          <div class="seen"><small>Рукопожатие</small>{{ device.paused ? '—' : device.handshake ? new Date(device.handshake * 1000).toLocaleString('ru') : 'Никогда' }}</div>
          <div><small>RX шлюза</small>{{ bytes(device.rx) }}</div>
          <div><small>TX шлюза</small>{{ bytes(device.tx) }}</div>
          <div class="buttons">
            <template v-if="device.name">
              <button type="button" class="draft-button" :disabled="demo || !!error" @click="open(device.paused ? 'resume' : 'pause',device)">
                <Play v-if="device.paused" :size="15" /><Pause v-else :size="15" />{{ device.paused ? 'Возобновить' : 'Пауза' }}
              </button>
              <button type="button" class="draft-button" :disabled="demo || !!error" :aria-label="'Переименовать ' + device.name" title="Переименовать" @click="open('rename',device)"><Pencil :size="15" /></button>
              <button type="button" class="draft-button danger" :disabled="demo || !!error" :aria-label="'Отозвать доступ · ' + device.name" title="Отозвать доступ" @click="open('revoke',device)"><Trash2 :size="15" /></button>
            </template>
            <button type="button" v-else class="draft-button" :disabled="demo || !!error || !address(device)" @click="open('adopt',device)">Взять под управление</button>
          </div>
        </article>
        <footer>Время указано для вашего часового пояса. RX — получено от устройства, TX — отправлено ему. При возобновлении счётчики обнуляются.</footer>
      </template>
    </template>
    <dialog ref="modal" aria-labelledby="device-title" @cancel.prevent="close">
      <form class="draft-form" @submit.prevent="submit">
        <div class="title">
          <h2 id="device-title">{{ profile ? name : actions[action] }}</h2>
          <button class="draft-button" type="button" :disabled="busy" aria-label="Закрыть" @click="close"><X :size="16" /></button>
        </div>
        <template v-if="profile">
          <p>Сканируйте QR-код в AmneziaVPN или скопируйте ссылку. Она содержит приватный ключ и доступна только сейчас.</p>
          <svg :viewBox="'0 0 ' + profile.qr.length + ' ' + profile.qr.length" shape-rendering="crispEdges" aria-label="QR-код профиля" role="img"><path :d="qrPath" /></svg>
          <textarea ref="linkInput" readonly rows="2" aria-label="Ссылка VPN" :value="profile.link" @focus="linkInput?.select()"></textarea>
          <button class="draft-button primary" type="button" @click="copy"><Check v-if="copied" :size="16" /><Copy v-else :size="16" />{{ copied ? 'Скопировано' : 'Копировать ссылку' }}</button>
        </template>
        <template v-else>
          <p v-if="selected">{{ selected.name || 'Ручной профиль' }} · {{ selected.addresses.join(', ') }}</p>
          <p v-if="action === 'adopt'">Профиль сохранит адреса и ключи. Повторный импорт не потребуется.</p>
          <p v-if="action === 'pause'">Связь прервётся. Адреса и ключи сохранятся до возобновления доступа.</p>
          <p v-if="action === 'resume'">Устройство снова сможет подключиться с прежним профилем.</p>
          <p v-if="action === 'revoke'" class="warning">Профиль будет удалён. Для повторного подключения потребуется новая ссылка.</p>
          <label v-if="needsName">Имя устройства<input v-model="name" autofocus required maxlength="48" placeholder="Например, ThinkBook" /></label>
        </template>
        <p v-if="error" role="alert">{{ error }}</p>
        <button type="submit" class="draft-button" :class="action === 'revoke' ? 'danger' : 'primary'" :disabled="busy || (needsName && !name.trim())">
          {{ busy ? 'Сохранение…' : profile ? 'Готово' : actions[action] }}
        </button>
      </form>
    </dialog>
  </section>
</template>

<style scoped>
.devices, dialog { color: inherit; background: var(--surface); border: 1px solid var(--border); border-radius: 14px; }
.toolbar, .buttons, .title, button { display: flex; align-items: center; gap: 8px; }
.toolbar { padding: 18px 22px; gap: 13px; flex-wrap: wrap; }
.toolbar > svg, [role=status] { color: var(--accent); }
.toolbar strong { font-size: 17px; }
.toolbar span, footer, small, code, .heading, .empty p, form p { color: var(--muted); }
.buttons { justify-content: flex-end; margin-left: auto; }
button { justify-content: center; }
.row { display: grid; grid-template-columns: minmax(0, 1.4fr) minmax(165px,1fr) repeat(2, minmax(88px,.62fr)) 230px; gap: 14px; align-items: center; padding: 17px 22px; border-top: 1px solid var(--border); font-variant-numeric: tabular-nums; }
.heading { background: #101c22; font-size: 12px; padding-block: 10px; }
.heading span:last-child { text-align: right; }
.identity { overflow-wrap: anywhere; }
.identity strong { font-size: 15px; }
.badge { padding: 2px 7px; color: var(--amber); background: #3c332a; border-radius: 6px; font-size: 12px; margin-left: 8px; }
code { display: block; font-size: 13px; }
.empty { padding: 36px 22px; text-align: center; }
.empty code { display: inline; color: var(--accent); }
footer { padding: 15px 22px; font-size: 12px; border-top: 1px solid var(--border); }
small { display: none; }
.devices > p { margin: 0; padding: 0 22px 14px; }
[role=alert], .warning { color: #ffb49f; }
dialog { width: min(460px, 94vw); padding: 0; box-shadow: 0 20px 70px #0007; }
dialog::backdrop { background: #060d12bb; }
form.draft-form { padding: 20px; gap: 16px; }
.title { justify-content: space-between; }
h2, form p { margin: 0; overflow-wrap: anywhere; }
h2 { font-size: 20px; min-width: 0; }
form svg[role=img] { width: min(100%, 48vh); background: white; justify-self: center; }
form textarea, form input { width: 100%; min-width: 0; }
form textarea { word-break: break-all; }
@media (max-width: 970px) {
  .row { grid-template-columns: repeat(2,minmax(0,1fr)); padding: 16px; }
  .heading { display: none; }
  .buttons, .identity, .seen { grid-column: 1/-1; }
  .buttons { margin-left: 0; justify-content: flex-start; }
  .toolbar { padding: 16px; }
  small { display: block; }
}
@media (max-width: 540px) {
  .toolbar .buttons { width: 100%; }
  .toolbar .primary { flex: 1; }
  .devices button { font-size: 13px; }
}
</style>
