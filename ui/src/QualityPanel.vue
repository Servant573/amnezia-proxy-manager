<script setup lang="ts">
import { computed, ref, watch } from 'vue'
import { Activity, Play } from '@lucide/vue'
import { rate, time } from './live'
import type { Measurement, Point, Snapshot } from './live'
import type { Scenario } from './demo'

const props = defineProps<{ snapshot: Snapshot | null; demo: boolean; scenario: Scenario; offline: boolean }>()
const emit = defineEmits<{ refresh: [] }>()
const channels = { echo: 'RTT', df: 'DF', dnsMs: 'DNS', httpsMs: 'HTTPS', rxBps: 'RX', txBps: 'TX' }
const channel = ref<keyof typeof channels>('echo')
const selection = ref(0)
const focus = ref<number>()
const measuring = ref(false)
const message = ref('')
const monitor = computed(() => props.snapshot?.monitor)
const busy = computed(() => measuring.value || monitor.value?.busy)
const history = computed(() => props.demo ? [example(props.scenario)] : props.snapshot?.vpn.history ?? [])
const record = computed(() => history.value.find(item => item.start === selection.value) ?? history.value[0])
const quality = computed(() => record.value?.quality)
const points = computed(() => quality.value?.samples ?? [])
const peak = computed(() => Math.max(1, ...points.value.map(p => numeric(p) ?? 0)))
const point = computed(() => points.value[focus.value ?? points.value.length - 1])
const loss = computed(() => {
  const q = quality.value
  return q?.sent ? (100 * q.lost / q.sent).toLocaleString('ru', { maximumFractionDigits: 1 }) + '%' : '—'
})
const mtuLabel = { confirmed: 'Размер подтверждён', 'no-reply': 'Крупные пакеты без ответа',
  'too-large': 'Пакет слишком велик', unknown: 'Размер не подтверждён' }
watch(record, () => {
  if (!history.value.some(item => item.start === selection.value)) selection.value = 0
  if (focus.value != null && focus.value >= points.value.length) focus.value = undefined
})

function example(scenario: Scenario): Measurement {
  const start = Date.UTC(2026, 11, 20, 18, 41, 26) / 1000
  const samples = Array.from({ length: 30 }, (_, i): Point => {
    const fail = scenario === 'intermittent' && i >= 15 && i < 20
    const delay = 42 + (i * 13) % 17 + (i === 14 ? 23 : 0)
    return { at: start + 3*i, echo: fail ? 'timeout' : delay, df: fail ? 'timeout' : delay + 2,
      dnsMs: fail ? null : delay + 5, httpsMs: fail ? null : delay * 3,
      rxBps: fail ? 0 : 83000 * (i % 7 + 4), txBps: fail ? 0 : 21000 * (i % 4 + 1) }
  })
  const rtts = samples.map(p => p.echo).filter((n): n is number => typeof n === 'number')
  return { start, end: start + 90, currentSession: true, checks: {}, quality: {
    rttMs: rtts.reduce((a,b) => a+b, 0) / rtts.length, lost: samples.length - rtts.length,
    sent: samples.length, mtu: 1376, mtuStatus: 'confirmed', samples } }
}

function numeric(p: Point) {
  const n = p[channel.value]
  return typeof n === 'number' ? n : null
}
function ms(n: number | null) {
  return n == null ? '—' : n.toLocaleString('ru', { maximumFractionDigits: 2 }) + ' мс'
}
function label(p: Point) {
  const n = numeric(p)
  if (channel.value === 'txBps' || channel.value === 'rxBps') return rate(n)
  if (n != null) return ms(n)
  if (channel.value !== 'echo' && channel.value !== 'df') return 'Сбой запроса'
  const result = p[channel.value]
  return result === 'timeout' ? 'Нет ответа' : result === 'too-large' ? 'Слишком велик' : 'Нет данных'
}
function failed(p: Point) {
  if (channel.value === 'echo' || channel.value === 'df') return typeof p[channel.value] === 'string'
  return (channel.value === 'dnsMs' || channel.value === 'httpsMs') && numeric(p) == null
}
async function measure() {
  if (props.demo || busy.value) return
  measuring.value = true
  message.value = ''
  try {
    const response = await fetch('/api/diagnostics', {method:'POST', headers:{'Content-Type':'application/json'},
      body:'{}', signal: AbortSignal.timeout(45000)})
    const data = await response.json()
    if (!response.ok) message.value = data.message || 'Ошибка замера'
    else { selection.value = 0; focus.value = undefined }
  } catch {
    message.value = 'Ответ панели не получен. Проверьте историю замеров.'
  } finally {
    measuring.value = false
    emit('refresh')
  }
}
</script>

<template>
  <section class="quality" aria-label="Качество исходящего VPN">
    <header>
      <div>
        <h2><Activity :size="19" /> Качество VPN</h2>
        <p>Шлюз → VPN-выход → контрольные адреса · без участка до клиента</p>
      </div>
      <div class="tools">
        <span v-if="demo">Демо</span>
        <span v-else-if="monitor?.automatic">Автозамер каждую минуту</span>
        <select v-if="history.length" v-model="selection" class="draft-button" aria-label="Окно замера" @change="focus = undefined">
          <option :value="0">Последний замер</option>
          <option v-for="item in history" :key="item.start" :value="item.start">{{ time(item.start) }}{{ !item.currentSession ? ' · прошлая сессия' : '' }}</option>
        </select>
        <button v-if="monitor?.enabled" class="draft-button primary" :disabled="busy || offline || !snapshot?.vpn.routeVerified" @click="measure">
          <Play :size="14" />{{ busy ? 'Идёт замер…' : 'Измерить · 12 с' }}
        </button>
      </div>
    </header>
    <p v-if="offline || message || monitor?.error" class="warning" role="status">{{ offline ? 'Связь с панелью потеряна. Данные не обновляются.' : message || monitor?.error }}</p>
    <template v-if="quality && points.length">
      <div class="summary">
        <div><span>Средний RTT</span><strong>{{ ms(quality.rttMs) }}</strong><small>ICMP · 1.1.1.1</small></div>
        <div><span>ICMP без ответа</span><strong :class="{warning:quality.lost}">{{ loss }}</strong>
          <small>{{ quality.sent ? quality.lost + ' из ' + quality.sent + ' пакетов' : 'ICMP недоступен' }}</small></div>
        <div><span>MTU в конце замера</span><strong>{{ quality.mtu ?? '—' }}</strong><small :class="{ warning: quality.mtuStatus !== 'confirmed' }">{{ mtuLabel[quality.mtuStatus] }} · DF</small></div>
        <div><span>Интервал</span><strong>{{ Math.round(record.end-record.start) }} с</strong><small>{{ record.currentSession ? 'Текущая сессия' : 'Прошлая сессия' }}</small></div>
      </div>
      <div class="chart">
        <div class="chart-top">
          <div class="series" role="group" aria-label="Метрика">
            <button v-for="(title,key) in channels" :key="key" :aria-pressed="channel===key" @click="channel=key">{{ title }}</button>
          </div>
          <span v-if="point">{{ time(point.at) }} · <b>{{ label(point) }}</b></span>
        </div>
        <div class="bars">
          <button v-for="(p,i) in points" :key="p.at" :class="{bad:failed(p), active:point===p, unknown:numeric(p)==null && !failed(p)}"
            :aria-label="time(p.at) + ' · ' + label(p)" @mouseenter="focus=i" @focus="focus=i" @click="focus=i">
            <i :style="{ height: numeric(p)==null ? '100%' : Math.max(3, 100*(numeric(p) ?? 0)/peak)+'%' }" />
          </button>
        </div>
        <div class="axis"><span>{{ time(record.start).slice(11) }}</span><span>{{ time(record.end).slice(11) }}</span></div>
        <p>{{ channel === 'df' ? 'DF — пакет размером с MTU интерфейса без фрагментации IPv4.' : channel === 'echo' ? 'RTT — время ответа на небольшой ICMP-пакет (84 байта).' : channel === 'txBps' || channel === 'rxBps' ? 'Средняя скорость интерфейса за каждый интервал.' : 'Время до успешного ответа сервиса.' }} Оранжевым отмечены сбои.</p>
      </div>
    </template>
    <p v-else class="empty">{{ snapshot?.vpn.history === null ? 'История недоступна.' : record ? 'В этом замере нет данных о качестве канала.' : 'Пока нет замеров.' }} Запустите <code>apm diagnose --watch 90</code> на шлюзе.</p>
    <footer>DNS и ICMP · 1.1.1.1 &nbsp; HTTPS · dns.google (8.8.8.8). Отсутствие ответа ICMP само по себе не доказывает обрыв VPN.</footer>
  </section>
</template>

<style scoped>
.quality { margin-top: 16px; border: 1px solid var(--border); background: var(--surface); border-radius: 12px; overflow: hidden; }
header, .chart-top, .axis, .tools, .series, h2, button { display:flex; align-items:center; gap: 10px; }
header, .chart-top, .axis { justify-content: space-between; flex-wrap: wrap; }
header, .chart, .empty, .quality > .warning { padding: 18px 22px; }
h2 { margin: 0; font-size: 19px; }
h2 svg, b { color:var(--accent); }
p, span, small, footer { font-size: 12px; color: var(--muted); margin: 0; }
header p { margin-top: 4px; }
.tools { flex-wrap:wrap; max-width:100%; min-width:0; }
.tools select { max-width:100%; min-width:0; font-size:13px; }
.summary { display:grid; grid-template-columns: repeat(4,1fr); gap:1px; background:var(--border); border-block: 1px solid var(--border); }
.summary div { background:#111e25; padding: 15px 22px; }
strong { display:block; font-size:clamp(18px,2vw,25px); margin-block:3px; font-variant-numeric:tabular-nums; }
.warning { color:var(--amber); }
.series { gap:3px; }
.series button { padding:6px 10px; font-size:12px; border:0; border-radius:5px; background:none; color:var(--muted); }
.series button[aria-pressed=true] { color:var(--accent); background:#223b35; }
.bars { display:flex; justify-content:space-around; gap:2px; margin:16px 0 6px; height:95px; background:repeating-linear-gradient(to top, var(--border) 0 1px, transparent 1px 33%); }
.bars button { position:relative; flex:1; min-width:0; max-width:65px; padding:0; border:0; background:none; align-items:flex-end; }
.bars i { width:100%; background:#468c7d; border-radius:3px 3px 0 0; }
.bars .active i { background:var(--accent); }
.bars .bad i { background:repeating-linear-gradient(135deg,#815036 0 4px,#ac6a43 4px 8px); border-top:2px solid var(--amber); }
.bars .unknown i { background:#2b3d45; }
.axis { margin-bottom:12px; }
footer { border-top:1px solid var(--border); padding:12px 22px; }
@media(max-width:700px) {
  .summary { grid-template-columns:repeat(2,minmax(0,1fr)); }
  header,.chart,.summary div,footer { padding:12px; }
  .series button { padding-inline:5px; }
  .bars { gap:1px; }
}
</style>
